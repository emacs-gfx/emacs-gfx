---
title: "egfx-mesh & egaf-mesh — Multi-Host Persistent Workspace"
description: "Persistent 120 FPS GPU terminals that survive Emacs restarts, zero-freeze /mesh: native Dired, SSH/P2P auto-bootstrap, remote Web services, and cross-host EGAF apps."
---

**`egfx-mesh`** (Rust daemon `egfx-meshd` + Emacs runtime) and **`egaf-mesh`** (dockable sidebar & full-window workbench) unify persistent terminals, remote files, remote Web services, and cross-host EGAF apps into one native GNU Emacs workspace.

Instead of stitching together `vterm`, `tmux`, `TRAMP`, and manual SSH port forwarding, `egfx-mesh` maintains a single persistent session fabric across your local machine and remote Linux/macOS servers. Close Emacs, sleep your laptop, or switch networks: every terminal and workspace state reconnects intact.

![egaf-mesh sidebar, 120 FPS GPU terminal, native Dired, and ace-window overlay badges inside GNU Emacs](/showcase/egaf-mesh.webp)

## Core Capabilities

### 1. Persistent 120 FPS GPU Terminals (`egfx-term`)

- **Native GPU Text Rendering & OS IME**: Terminal buffers render directly on `egfx`'s hardware GPU backend (Metal / Direct3D 11 / Vulkan) at up to 120 FPS with full native OS Input Method Editor (Chinese / Japanese / Korean preedit anchored cleanly at the cursor).
- **True Emacs Keymap Integration**: Terminal windows participate natively in Emacs's single event loop. Prefix keys (`C-c`, `C-x`, `which-key`), live theme switching, and `ace-window` / `avy` floating jump badges work seamlessly without trapping keyboard focus.
- **Survives Emacs Restarts**: PTYs live inside `egfx-meshd` (locally and on remote hosts). Closing Emacs or reconnecting from another session reattaches to the exact live screen matrix, scrollback, and running CLI processes (`pi`, `claude`, `codex`, builds).

### 2. Zero-Freeze `/mesh:` Native Dired & Shadow File Editing

- **Native Emacs `Dired` Everywhere**: Opening `/mesh:<host>:<path>` uses standard Emacs `Dired` and standard file buffers — no custom file-browser widget required.
- **Local NVMe Shadow + Async Blake2b CAS**: Rather than blocking Emacs's UI thread on synchronous TRAMP shell probes, `egfx-mesh` synchronizes directory listings and edited files over its persistent daemon channel using local shadow caches and atomic Blake2b compare-and-swap writes (surfacing `ediff` if a remote agent modified the same file concurrently).
- **Streaming Remote Search**: `M-x egfx-mesh-rg` runs remote `ripgrep` over the mesh channel straight into Emacs's compilation/grep workflow.

### 3. Zero-Config Multi-Host Onboarding & Remote Web Services

- **One-Click Host Onboarding (`+`)**: Click `+` in `egaf-mesh-sidebar` (or run `M-x egfx-mesh-connect`) to add any host by SSH target (`user@host` or `~/.ssh/config` alias). `egfx-mesh` automatically detects the remote architecture, bootstraps `egfx-meshd`, and establishes an encrypted LAN-P2P or SSH-tunneled link.
- **Auto-Discovered Remote Web Services**: Listening HTTP/dev ports on each host appear automatically in the `Services` list with 1-click `127.0.0.1` forwarding that opens straight inside [`egfx-browser`](/egfx-browser/) beside your terminal.
- **Cross-Host EGAF App Linkage**: EGAF applications such as [`egaf-monitor`](/egaf/) discover connected mesh hosts automatically — switch the host badge to inspect remote Linux CPU/memory/processes, terminate remote PIDs, or jump straight into remote `/mesh:` `Dired`.

## Sidebar & Workbench (`egaf-mesh`)

- `M-x egaf-mesh-sidebar`: Toggle the dockable workspace sidebar (`Left` or `Right`, flipped live with `⇄` / `L` / `M-x egaf-mesh-sidebar-flip`). Adapts cleanly down to narrow widths (`240px`) with zero horizontal scrolling even across dozens of hosts.
- `M-x egaf-mesh`: Open the full-window multi-host workbench.
- **Three Action Buttons (`Term` / `Dired` / `Web`)**: Spawn a persistent 120 FPS GPU terminal, open `/mesh:<host>:~` in native `Dired`, or open `egfx-browser` synced to the selected machine.
- **Three Live Lists (`Terminals` / `Pages` / `Services`)**: Every list tracks the currently selected host 1-to-1 and follows the active Emacs theme (`'emacs`) by default.

## Installation (Zero Rust Toolchain Required)

Prebuilt `egfx-meshd` binaries for all 5 platforms (`darwin-arm64`, `darwin-x86_64`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`) are published on GitHub Releases and installed automatically via `egfx-install-all-native`:

```elisp
;; After adding ("egfx" . "https://emacs-gfx.github.io/packages/") to package-archives:
M-x package-refresh-contents RET
M-x package-install RET egaf-mesh RET        ;; installs egfx + egaf + egfx-mesh + egaf-mesh
M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx + egfx-meshd
```

Launch immediately inside GUI Emacs:

```elisp
M-x egaf-mesh-sidebar   ;; open dockable multi-host sidebar
M-x egfx-mesh-shell     ;; open a persistent 120 FPS GPU terminal directly
M-x egfx-mesh-find-file ;; open /mesh:<host>:<path> in Dired or find-file
```

### Building `egfx-meshd` from Source (Optional)

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx-mesh/kernel
```
