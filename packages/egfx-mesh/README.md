# egfx-mesh

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egfx-mesh/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egfx-mesh/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egfx-mesh`** is the multi-host persistent workspace runtime for stock **GNU Emacs 29.1+**, powered by the resident cross-platform Rust daemon **`egfx-meshd`** (prebuilt for 5 platforms) and [`egfx`](https://github.com/emacs-gfx/egfx)'s 120 FPS native GPU terminal renderer.

It unifies **terminal processes, filesystems, listening HTTP services, and host telemetry** across your local workstation and remote Linux/macOS servers into a single daemon-owned session fabric decoupled from the Emacs UI process lifecycle.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egfx-mesh persistent 120 FPS GPU terminal, native Dired, and ace-window jump badges inside GNU Emacs" width="100%">
</p>
<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/mesh-04-remote-web-three-pane.webp" alt="Three-pane remote Web workflow: lightos sidebar, remote HTTP server terminal, and side-by-side egfx-browser" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/mesh-06-cross-host-linux-monitor.webp" alt="egaf-monitor inspecting remote 16-core Linux waveforms and systemd process tree" width="49%">
</p>

## 1. Three-Layer Architecture & Capabilities

1. **Daemon-Decoupled Sessions & Zero-Config Encrypted Mesh (`egfx-meshd` / `M-x egfx-mesh-connect`)**:
   - Session state lives inside resident `egfx-meshd` daemons on each host; quitting and restarting Emacs, sleeping your laptop, or changing networks reattaches every local and remote session intact.
   - Supplying any `user@host` or `~/.ssh/config` alias auto-detects the remote OS/CPU architecture, bootstraps `egfx-meshd`, and establishes an encrypted LAN-P2P link with seamless SSH-tunnel fallback.
2. **Native Unification of Three Cross-Host Primitives**:
   - **120 FPS Native GPU Persistent Terminals (`M-x egfx-mesh-shell`)**: Hardware glyph rendering (`egfx-term` on Metal / Direct3D 11 / Vulkan) with cursor-anchored native OS IME (CJK preedit) inside Emacs's single event loop — preserving `C-c` / `C-x` prefix keys, live theme updates, and `ace-window` / `avy` floating jump badges.
   - **Zero-Blocking Unified Remote Filesystem (`/mesh:<host>:<path>` / `M-x egfx-mesh-find-file`)**: Standard Emacs `file-name-handler-alist` integration backing native `Dired`, normal file buffers, and streaming remote search (`M-x egfx-mesh-rg`) via local shadow caches and asynchronous Blake2b atomic compare-and-swap writes (launching three-way `ediff` merge on concurrent edits).
   - **Automatic Remote Web Service Discovery & Forwarding (`M-x egfx-mesh-forward`)**: Detects listening HTTP ports per node and forwards them to local `127.0.0.1` for side-by-side preview in `egfx-browser`.
3. **Cross-Host EGAF Application Bus**: Exposes live node connectivity, process management, and host telemetry to [`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh) and [`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor).

## 2. Installation (Zero Rust Toolchain Required)

### Option 1: egfx Package Archive (Recommended)

Prebuilt `egfx-meshd` binaries for macOS (`arm64` / `x86_64`), Linux (`x86_64` / `arm64`), and Windows (`x86_64`) are downloaded and SHA-256 verified automatically by `M-x egfx-install-all-native`:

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

## 3. Core Commands

| Command | Description |
| --- | --- |
| `M-x egfx-mesh` | Open single-page multi-host workspace hub |
| `M-x egfx-mesh-connect` | Connect and auto-bootstrap a remote host (`user@host` or SSH alias) |
| `M-x egfx-mesh-shell` | Open or reattach a persistent 120 FPS GPU terminal on local or remote host |
| `M-x egfx-mesh-find-file` | Open `/mesh:<host>:<path>` in standard Emacs `Dired` or file buffer |
| `M-x egfx-mesh-rg` | Streaming multi-core remote `ripgrep` search on a connected host |
| `M-x egfx-mesh-forward` | Create a local `127.0.0.1` forward to a remote service port |

Pair with **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)** (`M-x egaf-mesh-sidebar`) for the dockable multi-host workspace sidebar and workbench.

## Documentation

- Online manual: [https://emacs-gfx.github.io/egfx-mesh/](https://emacs-gfx.github.io/egfx-mesh/)
