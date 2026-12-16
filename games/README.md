# EGFX Games (`emacs-gfx/egfx-games`)

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/game-ecosystem/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `games/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**EGFX Games** bundles the complete cross-platform 60 FPS native game ecosystem for stock **GNU Emacs 29.1+** built on [`egfx`](https://github.com/emacs-gfx/egfx), [`egfx-audio`](https://github.com/emacs-gfx/egfx-audio) (WAV, OGG/Vorbis, and procedural synthesis), and [`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu).

## Showcase

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-arcade.webp" alt="EGFX ARCADE — Unified 26-title GPU cover-wall launcher inside GNU Emacs" width="100%">
</p>

<table>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-live-coding.webp" alt="Live-coding hot-reload — Editing tuning.el beside a running 60 FPS egfx-game GPU buffer" width="100%">
      <br><sub><strong>Live-Coding Hot-Reload</strong> — Edit <code>tuning.el</code> beside a live 60 FPS GPU game and save with <code>C-x C-s</code></sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-controls-modal.webp" alt="Bilingual floating controls guide and live keybinding customizer child-frame modal" width="100%">
      <br><sub><strong>Controls &amp; Keybindings</strong> — Bilingual floating child-frame modal (<code>?</code>) and arrow-first keybinding editor (<code>K</code>)</sub>
    </td>
  </tr>
</table>

## Packages Included

| Layer | Package | Directory | Role |
| --- | --- | --- | --- |
| **L1 Foundation** | **`egfx-game`** | [`egfx-game/`](egfx-game) | 60 Hz 2D GPU game framework (Sprite Atlases, Tiled `.tmj` tilemaps, zero-GC fixed particle pools, built-in 5×7 pixel bitmap text `egfx-game-draw-text`, JSON saves, hot-reload, `M-x egfx-new-game`), shared `egfx-game-shell` (session registry, playtime tracking, decoupled Boss Key), `egfx-game-i18n` (`egfx-game-language`), modal guide & arrow-first rebinding (`K`), plus built-in *Starlight Meadow* and *Neon Survivors* |
| **L2 Runtime** | **`egfx-retro`** | [`egfx-retro/`](egfx-retro) | Native Libretro console host supporting 12 official cores (`mgba`, `snes9x`, `fceumm`, `tic80`, `wasm4`, `2048`, `nxengine`, `tyrquake`, `retro8`, `scummvm`, `gambatte`, `mrboom`) and 9 curated free/open-source games (multi-file `.zip`/`.tar.gz` & ROM-less 1-click installer), Core Options v2, keyboard callback, 30s dirty SRAM auto-save, CRT/LCD shaders (`V`), visual `.tiff` save-slot picker (`S`), 4-port Gamepad, and rewind |
| **L2 Runtime** | **`egfx-doom`** | [`egfx-doom/`](egfx-doom) | Native C 3D DOOM / *Freedoom* (Phase 1 & Phase 2) FPS host with Pointer Lock mouse turning, Gamepad, pure-C MUS/FM (OPL2-style) background music + 16-channel DMX digital SFX, `-file` PWAD loading (`egfx-doom-play-pwad`), and 1-click *Freedoom* WAD download |
| **L2 Runtime** | **`egfx-tyrian`** | [`egfx-tyrian/`](egfx-tyrian) | Zero-SDL native C **OpenTyrian** vertical shoot-'em-up host over `egfx_abi.h` v3 with crisp 320×200 VGA output, authentic AdLib OPL2 FM music & digital SFX over `egfx-audio`, keyboard + mouse + Gamepad, and 1-click freeware Tyrian 2.1 data installer |
| **L2 Runtime** | **`egfx-bevy`** | [`egfx-bevy/`](egfx-bevy) | Zero-copy Rust Bevy 0.15 ECS 3D host shipping playable 5+ stage arcade game *Prism Orbit* (`M-x egfx-bevy-play`) with camera-relative movement, combo crystals, crimson sentinels, and real-time Emacs ECS level editing (`c`/`h`/`s`/`i` in `*egfx-bevy-ecs*`) |
| **L3 Hub** | **`egfx-arcade`** | [`egfx-arcade/`](egfx-arcade) | **EGFX ARCADE** unified 26-title bilingual GPU cover-wall launcher with integrated 62 px GPU top bar, category filters, instant search, favorites, real playtime tracking, decoupled Boss Key, and built-in WebGL2/WASM runner (fixed-port `47890` COOP/COEP localhost server with 1-click offline archive installer over optional [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)) |

## Curated 26-Title Library

- **L1 Built-in GPU Games (`egfx-game`, 2)**: *Starlight Meadow*, *Neon Survivors*
- **L2 Native 3D FPS (`egfx-doom`, 2)**: *Freedoom: Phase 1*, *Freedoom: Phase 2*
- **L2 Native C Shoot-'Em-Up (`egfx-tyrian`, 1)**: *OpenTyrian* (4-episode vertical shmup with OPL2 FM synth)
- **L2 Native 3D ECS (`egfx-bevy`, 1)**: *Prism Orbit 3D*
- **L2 Retro Consoles (`egfx-retro`, 9)**: *Celeste Classic*, *Apotris*, *Cave Story*, *LibreQuake*, *Celeste Classic 2*, *Beneath a Steel Sky*, *Tobu Tobu Girl Deluxe*, *uCity*, *Mr. Boom*
- **L3 WebGL2 / HTML5 (`egfx-arcade-webgame`, 11)**: *Slow Roads*, *Townscaper* (official web demo), *PolyTrack*, *Sandspiel* (1-click offline), *Spelunky Classic HD* (1-click offline), *shapez* (official web demo), *TETR.IO*, *Lichess*, *A Dark Room* (1-click offline), *HexGL* (1-click offline), *2048* (1-click offline) — plus auto-discovered offline HTML5/Godot/WASM bundles and user-registered games

## Installation

### Option 1: egfx Package Archive (Recommended)

`package-install` resolves `egfx`, `egfx-audio`, `egfx-wgpu`, `egfx-game`, `egfx-retro`, `egfx-doom`, `egfx-tyrian`, and `egfx-arcade` automatically (also install `egfx-browser` for WebGL titles and `egfx-bevy` for *Prism Orbit*):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-all-native RET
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
(dolist (sub '("egfx-game" "egfx-retro" "egfx-doom" "egfx-tyrian" "egfx-bevy" "egfx-arcade"))
  (add-to-list 'load-path (expand-file-name sub "/path/to/egfx-games")))

(require 'egfx-arcade)
;; Launch the 26-title EGFX ARCADE cover wall:
;; M-x egfx-arcade
;; Or jump straight into a built-in showcase:
;; M-x egfx-game-starlight-play
;; M-x egfx-game-neon-play
;; M-x egfx-bevy-play
```

If you do not have a local C/Rust toolchain, run `M-x egfx-install-all-native` inside GUI Emacs to download SHA-256 verified prebuilt native modules with automatic multi-mirror fallback.

## Controls, Localization, Diagnostics & Local Data

- **Arrow-first defaults & live rebinding**: Local engines (`egfx-game`, `egfx-retro`, `egfx-doom`, `egfx-tyrian`) register arrow-key-first control schemas into `egfx-game-keys`. Press `K` anywhere in `EGFX ARCADE` or inside a running game to rebind keys live.
- **Emacs-safe focus & Boss Key**: Press `ESC` at any time to release raw game keyboard focus and return control to Emacs; press `?` to toggle the controls overlay; press `B` (`egfx-arcade-boss-key` / `egfx-game-shell-boss-key`) to pause and mute every active game session across all engines.
- **Bilingual UI**: Customize `egfx-game-language` (`'auto`, `'en`, `'zh-cn`) to switch hub labels, guides, keybinding dialogs, and HUD tooltips.
- **Diagnostics**: Run `M-x egfx-doctor`, `M-x egfx-audio-doctor`, `M-x egfx-wgpu-doctor`, `M-x egfx-retro-doctor`, `M-x egfx-doom-doctor`, and `M-x egfx-tyrian-doctor` inside GUI Emacs.
- **Local storage paths**:
  - Prebuilt native modules: `~/.cache/emacs-gfx/native/`
  - Keybindings & `egfx-game` saves: `~/.emacs.d/egfx-game/keybindings.json`
  - Arcade favorites & playtime (`:seconds`): `~/.emacs.d/egfx-arcade/library.json`
  - Libretro cores / ROMs / saves / system files: `~/.emacs.d/egfx-retro/{cores,roms,saves,system}/`
  - Freedoom WADs & saves: `~/.emacs.d/egfx-doom/{wads,saves}/`
  - Local offline HTML5/WASM bundles: `~/.emacs.d/egfx-webgame/games/`

## Documentation

- Full bilingual guide: [Game Ecosystem & EGFX ARCADE](https://emacs-gfx.github.io/game-ecosystem/) · [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/)
- Contributor guide: [Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md)
- [中文说明](README.zh-CN.md)

## Contributing

This repository is a read-only projection. Please feel free to open issues here, and submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
