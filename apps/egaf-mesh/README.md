# egaf-mesh

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egfx-mesh/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-mesh/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Minimalist 120 FPS multi-host persistent workspace sidebar (`M-x egaf-mesh-sidebar`) and full-window workbench (`M-x egaf-mesh`) for stock **GNU Emacs 29.1+**, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh).

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egaf-mesh workspace sidebar beside a 120 FPS GPU terminal, native Dired, and ace-window jump badges inside GNU Emacs" width="100%">
</p>

## Features

- **Host-Theme Default & Dockable Left/Right Sidebar**: Inherits your active Emacs theme (`'emacs`) automatically and docks cleanly on either window edge (`egaf-mesh-sidebar-side`, flipped live with `⇄` / `L` / `M-x egaf-mesh-sidebar-flip`). Adapts down to `240px` with zero horizontal scrolling even across dozens of hosts.
- **One-Click Host Onboarding (`+`)**: Click `+` to connect any SSH host (`user@host` or `~/.ssh/config` alias); `egfx-mesh` auto-bootstraps `egfx-meshd` and establishes an encrypted LAN-P2P or SSH-tunneled link.
- **Three Crisp Core Actions (`Term` / `Dired` / `Web`)**: Spawn or reattach persistent 120 FPS GPU terminals with native OS IME (`Term`), open zero-freeze `/mesh:<host>:<path>` native Emacs `Dired` (`Dired`), or launch synced [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser) pages beside your workspace (`Web`).
- **Three `1:1` Live-Synced Host Lists (`Terminals` / `Pages` / `Services`)**: Isolated per host — tracks running persistent terminals (including foreground CLI agents like `pi`, `claude`, `codex`), open browser tabs, and verified remote HTTP dev services with 1-click `127.0.0.1` forwarding.

## Installation

### Option 1: egfx Package Archive (Recommended — Zero Rust Toolchain Required)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET        ;; installs egfx, egaf, egfx-mesh, egaf-mesh
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx + egfx-meshd
```

### Option 2: From Monorepo Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-mesh-sidebar
```

## Commands & Keys

- `M-x egaf-mesh-sidebar`: Toggle docked workspace sidebar
- `M-x egaf-mesh`: Open full-window multi-host workbench
- `M-x egaf-mesh-sidebar-flip` (`L` or `⇄`): Flip sidebar live between Left and Right edges
- `+`: Open inline Add Machine drawer (`user@host` or SSH alias)
- `t`: Cycle theme (`emacs` / `dark` / `light`)
- `g`: Refresh live host telemetry immediately

## Documentation

- Online manual: [https://emacs-gfx.github.io/egfx-mesh/](https://emacs-gfx.github.io/egfx-mesh/)
