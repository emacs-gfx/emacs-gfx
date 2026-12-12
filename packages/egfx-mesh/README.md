# egfx-mesh

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egfx-mesh/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egfx-mesh/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egfx-mesh`** is the multi-host persistent workspace runtime for stock **GNU Emacs 29.1+**, powered by the Rust daemon **`egfx-meshd`** (prebuilt for all 5 platforms) and [`egfx`](https://github.com/emacs-gfx/egfx)'s 120 FPS native GPU terminal renderer.

It replaces fragmented `vterm` + `tmux` + `TRAMP` + manual `ssh -L` setups with one unified session fabric across your local machine and remote Linux/macOS servers.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egfx-mesh persistent 120 FPS GPU terminal, native Dired, and ace-window jump badges inside GNU Emacs" width="100%">
</p>

## Core Features

- **Persistent 120 FPS GPU Terminals (`M-x egfx-mesh-shell`)**: Hardware-accelerated GPU glyph rendering (`egfx-term` on Metal / Direct3D 11 / Vulkan) with cursor-anchored native OS IME (CJK preedit), true Emacs single-event-loop keymaps (`C-c`, `which-key`, live theme changes, `ace-window` / `avy` floating jump badges), and daemon-owned PTYs that survive Emacs restarts, laptop sleep, and network switches intact.
- **Zero-Freeze `/mesh:<host>:<path>` Native Dired (`M-x egfx-mesh-find-file`)**: Standard Emacs `Dired` and standard file buffers backed by local shadow caches and asynchronous Blake2b compare-and-swap writes over the persistent mesh channel (launching `ediff` if a remote agent edited the same file concurrently).
- **Streaming Remote Search (`M-x egfx-mesh-rg`)**: Runs remote `ripgrep` over the mesh channel straight into Emacs's grep/compilation jump workflow.
- **Zero-Config SSH & Encrypted P2P Bootstrap (`M-x egfx-mesh-connect`)**: Connect to any `user@host` or `~/.ssh/config` alias; `egfx-mesh` detects the remote architecture, bootstraps `egfx-meshd`, and establishes an encrypted LAN-P2P or SSH-tunneled link with automatic remote HTTP port discovery and 1-click `127.0.0.1` forwarding.
- **Cross-Host EGAF App Fabric**: Exposes connected hosts and live telemetry to EGAF apps such as [`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh) and [`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor).

## Installation

### Option 1: egfx Package Archive (Recommended — Zero Rust Toolchain Required)

Prebuilt `egfx-meshd` binaries for macOS (`arm64` / `x86_64`), Linux (`x86_64` / `arm64`), and Windows (`x86_64`) are installed automatically via `M-x egfx-install-all-native`:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET        ;; installs egfx, egaf, egfx-mesh, and egaf-mesh
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx + egfx-meshd
```

### Option 2: Build from Source

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egfx-mesh.git
make -C egfx/native
make -C egfx-mesh/kernel
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egfx-mesh")
(require 'egfx-mesh)
```

## Key Commands

| Command | Description |
| --- | --- |
| `M-x egfx-mesh-connect` | Connect and auto-bootstrap a remote host (`user@host` or SSH alias) |
| `M-x egfx-mesh-shell` | Open or reattach a persistent 120 FPS GPU terminal on local or remote host |
| `M-x egfx-mesh-find-file` | Open `/mesh:<host>:<path>` in standard Emacs `Dired` or file buffer |
| `M-x egfx-mesh-rg` | Streaming remote `ripgrep` search across a connected host |
| `M-x egfx-mesh-forward` | Create a local `127.0.0.1` forward to a remote service port |

For the dockable sidebar & multi-host workbench UI, pair with **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)** (`M-x egaf-mesh-sidebar`).

## Documentation

- Online manual: [https://emacs-gfx.github.io/egfx-mesh/](https://emacs-gfx.github.io/egfx-mesh/)
