# egaf-mesh

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egfx-mesh/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-mesh/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-mesh`** is the 120 FPS multi-host persistent workspace control plane for stock **GNU Emacs 29.1+**, providing a dockable Left/Right sidebar (`M-x egaf-mesh-sidebar`) and full-window workbench (`M-x egaf-mesh`) built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh).

It organizes persistent GPU terminals, remote `/mesh:` filesystems, and listening Web services across your local machine and remote servers into strictly host-isolated views synchronized `1:1` with your active Emacs windows.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egaf-mesh workspace sidebar beside a 120 FPS GPU terminal, native Dired, and ace-window jump badges inside GNU Emacs" width="100%">
</p>

## 1. Architecture & Interaction Model

- **Host-Theme Sync & Zero-Horizontal-Scroll Responsive Layout**: Inherits your active Emacs theme (`'emacs`) by default, docks on either frame edge (`egaf-mesh-sidebar-side`, flipped live with `⇄` / `L` / `M-x egaf-mesh-sidebar-flip`), and reflows cleanly down to `240px` across dozens of connected hosts.
- **Inline Zero-Config Host Onboarding (`+`)**: Click `+` to open the inline host drawer (`user@host` or `~/.ssh/config` host entries); `egfx-mesh` detects the remote platform automatically, bootstraps `egfx-meshd`, and establishes an encrypted LAN-P2P or SSH-tunneled channel.
- **Three Unified Host Actions (`Term` / `Dired` / `Web`)**: For the active host, spawn or reattach a persistent 120 FPS GPU terminal with native OS IME (`Term`), open zero-blocking `/mesh:<host>:<path>` native Emacs `Dired` (`Dired`), or launch a synced [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser) window (`Web`).
- **Three Strictly Host-Isolated Live Lists (`Terminals` / `Pages` / `Services`)**: Switching nodes switches all three lists in lockstep — tracking active persistent PTYs (with live foreground CLI/Agent detection), open browser tabs, and listening HTTP services (with 1-click `127.0.0.1` forwarding and inline preview).

## 2. Installation (Zero Rust Toolchain Required)

### Option 1: egfx Package Archive (Recommended)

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

## 3. Commands & Keys

| Command / Key | Description |
| --- | --- |
| `M-x egaf-mesh-sidebar` | Toggle docked multi-host workspace sidebar |
| `M-x egaf-mesh` | Open full-window multi-host workbench |
| `M-x egaf-mesh-dispatch` (`?`) | Open centered GPU command & shortcut panel |
| `M-x egaf-mesh-sidebar-flip` (`L` or `⇄`) | Flip sidebar live between Left and Right window edges |
| `TAB` / `f` / `c` (`+`) | Switch active host / Host switcher drawer / Inline Add Machine drawer |
| `m` / `d` / `S` | Open 120 FPS GPU terminal / Open host `Dired` / Dock sidebar or expand |
| `t` / `F` / `,` / `g` / `SPC` | Cycle theme / Cycle font / Preferences / Refresh / Pause polling |

## Documentation

- Online manual: [https://emacs-gfx.github.io/egfx-mesh/](https://emacs-gfx.github.io/egfx-mesh/)
