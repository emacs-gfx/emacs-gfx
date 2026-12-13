---
title: "egfx-mesh & egaf-mesh — Multi-Host Persistent Workspace"
description: "Daemon-decoupled multi-host persistent workspace for GNU Emacs 29.1+: 120 FPS GPU terminals that survive restarts, zero-blocking /mesh: native Dired, zero-config SSH/P2P mesh networking, inline remote Web services, and cross-host EGAF apps."
---

**`egfx-mesh`** (cross-platform Rust daemon `egfx-meshd` + Emacs runtime) and **`egaf-mesh`** (dockable sidebar & full-window workbench) build a unified **Multi-Host Persistent Workspace** inside stock **GNU Emacs 29.1+**.

Rather than treating remote shells, file access, port forwarding, and host monitoring as disconnected tools tied to a fragile UI session, `egfx-mesh` consolidates **terminal processes, filesystems, network services, and host telemetry** across your local machine and remote Linux/macOS servers into one daemon-owned session fabric decoupled from the Emacs process lifecycle.

![egaf-mesh sidebar, remote 120 FPS GPU terminal with cursor-anchored Chinese IME preedit, /mesh: remote Dired, and ace-window jump badges](/showcase/mesh-02-gpu-term-ime-ace-window.webp)

## 1. Three-Layer Architectural Overview

The workspace stack is structured into three progressive layers:

| Layer | Architectural Responsibility | Key Mechanisms |
| --- | --- | --- |
| **1. Daemon Kernel & Encrypted Transport (`egfx-meshd`)** | Decouples session lifetimes from the Emacs UI and automates multi-node connectivity | Local & remote resident daemons, automatic SSH architecture detection & bootstrap, encrypted LAN-P2P links with seamless SSH-tunnel fallback |
| **2. Cross-Host Core Primitives (`egfx-mesh`)** | Projects local and remote terminals, filesystems, and HTTP ports as first-class Emacs primitives | 120 FPS native GPU terminals (`egfx-term`), zero-blocking `/mesh:<host>:<path>` file-name handler, automatic HTTP port discovery & `127.0.0.1` forwarding |
| **3. Host-Isolated Control Plane & App Bus (`egaf-mesh`)** | Orchestrates multi-host resources visually and exposes live cluster telemetry to EGAF apps | `240px+` responsive Left/Right dockable sidebar, `1:1` host-isolated resource lists, shared multi-host bus for [`egaf-monitor`](/egaf/) |

## 2. Three Unified Cross-Host Primitives

### 1. Daemon-Decoupled 120 FPS Native GPU Terminals (`egfx-term`)

- **Session Lifetime Decoupled from Emacs**: PTY process trees (shells, builds, and CLI agents such as `pi`, `claude`, and `codex`) live inside `egfx-meshd` on each host. Quitting and restarting Emacs, sleeping your laptop, or switching networks reattaches cleanly to the exact live screen matrix, 24-bit attributes, and scrollback buffer in milliseconds.
- **Hardware Glyph Rendering & Cursor-Anchored OS IME**: Terminal surfaces render directly on `egfx`'s hardware GPU backend (Metal / Direct3D 11 / Vulkan) at up to 120 FPS with system-native CJK Input Method Editor preedit anchored accurately at the terminal cursor.
- **Native Emacs Single-Event-Loop Integration**: Terminal windows participate directly in Emacs's global key dispatch — prefix keys (`C-c`, `C-x`, `which-key`), live `load-theme` updates, and floating `ace-window` / `avy` window-jump badges work seamlessly without keyboard trapping.

### 2. Zero-Blocking Unified Remote Filesystem (`/mesh:<host>:<path>`)

- **Transparent Native Emacs File Interface**: Registered directly in `file-name-handler-alist`, `/mesh:<host>:<path>` drives standard Emacs `Dired`, normal file buffers, and compilation jump workflows out of the box.
- **Local Shadow Cache + Async Blake2b Atomic CAS**: Directory listings and file reads synchronize over the persistent daemon channel into a fast local shadow cache so syntax highlighting, Tree-sitter, and editing never stall Emacs's UI thread. Saving (`C-x C-s`) performs an atomic 32-byte Blake2b compare-and-swap write on the remote host, automatically launching three-way `ediff` merge if a remote task modified the file concurrently.
- **Streaming Remote Search**: `M-x egfx-mesh-rg` executes multi-core remote `ripgrep` over the mesh channel and streams structured matches directly into Emacs.

![Blake2b CAS concurrent edit protection automatically opens native side-by-side Ediff instead of overwriting remote changes](/showcase/mesh-03-remote-wdired-and-ediff.webp)

### 3. Zero-Config Host Onboarding & Inline Remote Web Services

- **One-Step SSH/P2P Node Bootstrap**: Click `+` in the sidebar or run `M-x egfx-mesh-connect` with any `user@host` or `~/.ssh/config` alias. `egfx-mesh` detects the remote OS/CPU architecture, bootstraps `egfx-meshd`, and establishes an encrypted LAN-P2P or SSH-tunneled channel automatically.
- **Auto-Discovered HTTP Services & Side-by-Side Preview**: Listening HTTP ports on each host are detected automatically and forwarded to `127.0.0.1` on click, opening side-by-side inside native [`egfx-browser`](/egfx-browser/).

![Inline zero-preinstall SSH onboarding drawer beside the single-page M-x egfx-mesh Magit-style command hub](/showcase/mesh-01-sidebar-and-command-hub.webp)

![Three-pane remote Web workflow: lightos sidebar, live remote HTTP server terminal, and side-by-side in-Emacs egfx-browser](/showcase/mesh-04-remote-web-three-pane.webp)

## 3. Host-Isolated Control Plane & Cross-Host App Bus (`egaf-mesh`)

- **Dockable Left/Right Sidebar (`M-x egaf-mesh-sidebar`) & Full Workbench (`M-x egaf-mesh`)**: Follows your active Emacs theme (`'emacs`) by default, flips live between the Left and Right window edges (`⇄`, `L`, or `M-x egaf-mesh-sidebar-flip`), and reflows down to `240px` with zero horizontal scrolling across dozens of machines.
- **Three Unified Actions & Strictly Host-Isolated Live Lists**:
  - Top action bar provides **`Term`** (new persistent GPU terminal), **`Dired`** (native `/mesh:` directory), and **`Web`** (synced `egfx-browser` window);
  - **`Terminals`**, **`Pages`**, and **`Services`** track the selected host strictly `1:1`, synchronizing focus and close actions bidirectionally with your active Emacs windows.
- **Cross-Host EGAF Application Bus**: Every connected Mesh host is immediately available to EGAF applications — switch the host badge in [`egaf-monitor`](/egaf/) to inspect remote Linux CPU/memory waveforms, expand remote process trees, send `SIGTERM`/`SIGKILL`, or jump straight into remote `/mesh:` `Dired`.

![Multi-host Attention Inbox with [!Mesh:1 waiting] mode-line alert and one-key 3ms remote [y] approval](/showcase/mesh-05-ai-context-and-inbox.webp)

![egaf-monitor inspecting remote 16-core Linux (lightos) waveforms, systemd process tree, and live PID Inspector drawer](/showcase/mesh-06-cross-host-linux-monitor.webp)

## 4. Installation & Quick Start (Zero Rust Toolchain Required)

Prebuilt `egfx-meshd` binaries for all 5 platforms (`darwin-arm64`, `darwin-x86_64`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`) are published on GitHub Releases and installed automatically from the `egfx` archive:

```elisp
;; After adding ("egfx" . "https://emacs-gfx.github.io/packages/") to package-archives:
M-x package-refresh-contents RET
M-x package-install RET egaf-mesh RET        ;; installs egfx + egaf + egfx-mesh + egaf-mesh
M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx + egfx-meshd
```

Start immediately inside GUI Emacs:

```elisp
M-x egaf-mesh-sidebar   ;; toggle dockable multi-host workspace sidebar
M-x egfx-mesh-connect   ;; onboard a remote SSH host automatically
M-x egfx-mesh-shell     ;; open or reattach a persistent 120 FPS GPU terminal
M-x egfx-mesh-find-file ;; open /mesh:<host>:<path> in native Dired or find-file
```

### Building `egfx-meshd` from Source (Optional)

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx-mesh/kernel
```
