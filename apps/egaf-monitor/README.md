# egaf-monitor

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-monitor/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Cross-host adaptive desktop Activity Monitor (`M-x egaf-monitor`) and docked sidebar strip (`M-x egaf-monitor-sidebar`) for local and remote [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) OS processes, memory, disk volumes, network interfaces, and Emacs runtime internals, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) in pure Emacs Lisp.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="egaf-monitor cross-host GPU Activity Monitor running inside GNU Emacs" width="100%">
</p>

## Views & Capabilities

Adapts smoothly across narrow split windows (`~480–560px`), medium splits (`~560–920px`), full desktop frames (`920px+`), and `36`-column docked sidebars while defaulting to your active Emacs theme (`'emacs`):

- **Cross-Host Switching**: Monitors your local macOS/Linux workstation out of the box and automatically discovers connected `egfx-mesh` remote Linux hosts — switch the top-left host badge to inspect remote load, send remote `SIGTERM`/`SIGKILL`, or jump straight into remote `/mesh:` `Dired`.
- **CPU**: Elastic virtualized process table (`All Processes`, `My Processes`, and collapsible parent-child `Hierarchy` tree via `h`), toggleable `Inspector` drawer (`i`), right-click context menu, `SIGTERM` / `SIGKILL` confirmation modal, and live `CPU Load (60s)` waveform with hover scrub.
- **Memory**: Process RSS & memory-share table, Physical / Used / Cached / Available breakdown, and `Memory Pressure (60s)` chart.
- **Disk**: Mounted filesystems table with inline capacity bars (`RET` or double-click opens the mount point in `Dired`).
- **Network**: Live network interfaces table with per-interface RX/TX throughput deltas and dual waveform chart.
- **Emacs**: Live `Buffers` (`RET` switches buffer), `Timers` (`RET` jumps to Elisp source via `find-function-other-window`), `Subprocesses`, `Collect GC`, Lisp heap breakdown, and `GC Pause Delta` chart.

## Installation

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-monitor RET     ;; installs egfx, egaf, egaf-monitor
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx GPU engine
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-monitor
```

## Commands & Keys

- `M-x egaf-monitor`: Open full Activity Monitor
- `M-x egaf-monitor-sidebar`: Toggle compact docked resource strip
- `M-x egaf-monitor-dispatch` (`?`): Open Magit-style `transient` command panel
- `M-x egaf-monitor-export-report` (`E`): Project live OS + Emacs snapshot into `*Monitor Report*` Org buffer
- `C-c C-a`: Annotated `completing-read` palette over all monitor & user-registered actions
- `C-s` / `M-w`: Search across all 700+ virtualized rows directly on the GPU canvas (auto-scrolling off-screen matches) and copy text + `'egaf-object` plists
- `C-x C-q` (`C-c C-c` / `C-c C-k`): `proced` / `ibuffer`-style live GPU editing — delete process rows (`flush-lines` / `dd`) to send `SIGTERM`, or delete `Emacs -> Buffers` rows to `kill-buffer`
- `C-x r m` / `C-x r b`: Native Emacs bookmark support for tabs, hierarchy mode, and filter queries
- `1`–`5`, `j`/`k`/`g`/`G`/`RET`, `h`, `i`, `/`, `SPC`, `t`, `ESC`: Full keyboard navigation

## Headless Elisp Scripting & Customization

```elisp
;; Query live OS + Emacs telemetry headlessly without opening a GUI window:
(defun my-monitor-top-cpu ()
  "Return top 5 CPU processes via headless `egaf-monitor'."
  (egaf-app-query 'egaf-monitor :top-processes 5 :cpu))

;; Register a custom action in `init.el' (auto-bound to `e` and listed in `?`):
(egaf-register-action 'egaf-monitor :only-emacs
  (lambda (app)
    (egaf-app-call app :tab 'cpu)
    (egaf-app-call app :filter "Emacs"))
  :doc "Filter CPU table to Emacs processes"
  :keys "e")
```
