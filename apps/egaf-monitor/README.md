# egaf-monitor

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-monitor/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-monitor`** is a cross-host 120 FPS native GPU Activity Monitor (`M-x egaf-monitor`) and compact docked sidebar (`M-x egaf-monitor-sidebar`) built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) in pure Emacs Lisp, unifying OS and Emacs runtime telemetry across your local workstation and connected [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) remote Linux hosts.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="egaf-monitor cross-host GPU Activity Monitor running inside GNU Emacs" width="100%">
</p>

## 1. Architecture & Telemetry Domains

Inherits your active Emacs theme (`'emacs`) by default and reflows seamlessly across narrow splits (`~480–560px`), dual-pane layouts (`~560–920px`), full desktop frames (`920px+`), and `36`-column docked sidebars:

1. **Unified Local & Remote Host Bus**: Samples local macOS/Linux metrics out of the box and discovers connected `egfx-mesh` remote Linux nodes automatically — click the top-left host badge to inspect remote waveforms, manage remote process trees, or jump straight into remote `/mesh:` `Dired`.
2. **Five Real-Time Telemetry Views**:
   - **CPU**: Virtualized 700+ process table (`All Processes`, `My Processes`, and collapsible parent-child `Hierarchy` trees via `h`), toggleable `Inspector` drawer (`i`), `SIGTERM` / `SIGKILL` signal dispatch, and 60-second load waveform with hover scrub.
   - **Memory**: Process RSS & memory-share ranking, Physical / Used / Cached / Available breakdown, and 60-second memory pressure waveform.
   - **Disk**: Mounted volumes table with inline capacity gauges (`RET` or double-click opens the mount point in native local or `/mesh:` `Dired`).
   - **Network**: Live per-interface RX/TX throughput table and dual-line throughput waveform.
   - **Emacs**: Live host Emacs introspection across `Buffers` (`RET` switches buffer), `Timers` (`RET` jumps to Elisp definition via `find-function-other-window`), `Subprocesses`, Lisp heap distribution, and on-demand `Collect GC`.
3. **Spatial Text Isomorphism & Headless Scripting**: Search across all 700+ virtualized rows directly on the GPU canvas (`C-s`, `swiper`, `avy`), copy structured `'egaf-object` records (`M-w`), delete rows in live `C-x C-q` edit mode to terminate processes or kill buffers, export Org diagnostic reports (`E`), and query telemetry headlessly from any Elisp script.

## 2. Installation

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

## 3. Commands, Keys & Headless Elisp API

- `M-x egaf-monitor` / `M-x egaf-monitor-sidebar`: Full Activity Monitor / Compact docked strip
- `M-x egaf-monitor-dispatch` (`?`) / `C-c C-a`: Magit-style `transient` panel / Annotated action palette
- `M-x egaf-monitor-export-report` (`E`): Project live OS + Emacs snapshot into `*Monitor Report*` Org buffer
- `C-x C-q` (`C-c C-c` / `C-c C-k`): Live in-GUI buffer editing — delete rows (`flush-lines`) to send `SIGTERM` or `kill-buffer`
- `C-x r m` / `C-x r b`: Native Emacs bookmark support for tabs, hierarchy mode, and filter queries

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
