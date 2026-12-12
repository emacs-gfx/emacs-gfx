# egaf-monitor

Adaptive desktop Activity Monitor (`M-x egaf-monitor`) and docked sidebar strip (`M-x egaf-monitor-sidebar`) for host OS processes, memory, disk volumes, network interfaces, and Emacs runtime internals, built declaratively on `egaf` in **~587 SLOC** of UI code (`egaf-monitor.el` + `lisp/egaf-monitor-ui.el`).

Serves as the canonical production reference application for **[Building GUI Applications with EGAF](../../docs/building-egaf-apps.md)**.

## Views & Responsive Layout

Adapts smoothly across narrow side-by-side Emacs split windows (`~480–560px`), medium splits (`~560–920px`), full desktop frames (`920px+`), and `36`-column docked sidebars while preserving native Emacs window-border mouse drag resizing:

- **CPU**: Elastic virtualized process table (`All Processes`, `My Processes`, and collapsible parent-child `Hierarchy` tree via `egaf-data-table` `:tree-parent`), toggleable & resizable process `Inspector` drawer (horizontal split `>= 720px`, vertical split `< 720px`), right-click context menu, Quit (`SIGTERM`) / Force Quit (`SIGKILL`) confirmation modal, and adaptive 3-col / 2-col / 1-col bottom `CPU Load (60s)` telemetry dock with component-isolated hover scrub readout.
- **Memory**: Process RSS & memory-share table + Physical / Used / Cached / Available metrics, `Memory Pressure (60s)` chart, and App / Wired / Compressed breakdown.
- **Disk**: Mounted filesystems table with inline capacity bars (`RET`, double-click, or `Open in Dired` opens the mount point in `dired-other-window`).
- **Network**: Live network interfaces table (`en0`, tunnels, loopback) with per-interface `Received/s` and `Sent/s` throughput deltas + dual RX/TX waveform chart.
- **Emacs**: Live `Buffers` (`RET` / double-click switches buffer), `Timers` (`RET` / double-click jumps to Elisp source via `find-function-other-window`), and `Subprocesses` + `Collect GC` action, Lisp object heap breakdown (`Cons`, `Vectors`, `Strings`, `Symbols`), and `GC Pause Delta` chart.

## Commands & Keys

- `M-x egaf-monitor`: Open full Activity Monitor
- `M-x egaf-monitor-sidebar`: Toggle compact docked right-side resource strip
- `M-x egaf-monitor-dispatch` (`?`): Open Magit-style `transient` command panel
- `M-x egaf-monitor-export-report` (`E`): Project live OS + Emacs snapshot into `*Monitor Report*` Org buffer
- `C-c C-a`: Annotated `completing-read` palette over all monitor & user-registered actions (`egaf-app-execute-action`)
- `C-s` / `M-w`: Search across all 700+ virtualized process/buffer rows in Text-DOM (auto-scrolling the GPU table) and copy `'egaf-object` plists
- `C-x C-q` (`C-c C-c` / `C-c C-k`): `proced` / `ibuffer`-style Text-DOM editing — delete process rows (`flush-lines` / `dd`) to send `SIGTERM`, or delete `Emacs -> Buffers` rows to `kill-buffer`
- `C-c C-t`: Open live side-by-side Text-DOM mirror window beside the GPU monitor
- `C-x r m` / `C-x r b`: Native Emacs bookmark support for tabs, hierarchy mode, and filter queries
- `1`–`5`: Switch between `CPU`, `Memory`, `Disk`, `Network`, and `Emacs`
- `j` / `k` / `g` / `G` / `RET`: Navigate rows, jump to top/bottom, and inspect / open
- `h` (and `SPC` on tree rows): Toggle flat list vs collapsible parent-child process hierarchy
- `i`: Toggle process detail inspector drawer
- `/`: Focus live in-canvas filter input
- `SPC`: Pause / resume background telemetry sampling (non-blocking `egaf-process-run`)
- `t`: Cycle `Dark`, `Light`, and OKLCH host `Emacs` theme appearance
- `ESC`: Dismiss popup menu → confirmation modal → focused search → inspector drawer

## Headless Elisp Scripting & Customization

```elisp
;; Query live OS + Emacs telemetry headlessly without opening a GUI window
;; (auto-loads `egaf-monitor' on first call):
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
