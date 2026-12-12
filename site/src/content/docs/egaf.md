---
title: EGAF — Declarative GPU GUI & Emacs Fusion
description: Pure-Elisp 120 FPS declarative GUI framework with Spatial Text-Canvas Isomorphism (egaf-dom), zero-adapter Emacs ecosystem integration, egaf-monitor, and egaf-ncm.
---

**EGAF (`egaf`)** — the **Emacs Graphical Application Framework** — is a five-layer declarative GPU GUI framework built directly on `egfx` for stock **GNU Emacs 29.1+**.

Rather than turning GPU windows into opaque Electron-like islands, EGAF preserves Emacs's core text-centric model through **Spatial Text-Canvas Isomorphism (`egaf-dom`)** and headless Elisp programmability (`egaf-emacs`): every 120 FPS GPU application blends with the active Emacs theme by default and participates seamlessly in `isearch`, `swiper`, `consult-line`, `avy`, `ace-window`, `M-w`/`C-y`, `C-x C-q` live editing, `transient`, `bookmark.el`, and Org-mode.

![EGAF and egaf-monitor running live on Metal GPU inside GNU Emacs](/showcase/egaf-monitor.webp)

## Five-Layer Architecture

| Layer | Responsibility | Key Primitives |
| --- | --- | --- |
| **L0 Paint & Vector** | Hardware 2D surfaces, gradients, shadows, transforms, vector icons | `egaf-box`, linear/radial gradients, 4-corner radii, `:shadow`, `egaf-vector`, `:draw` |
| **L1 2D Layout** | Flexbox, 2D CSS Track Grid, elastic scroll virtualization, rich text | `:cols` (`:fr`, `:minmax`, `:col-span`), `:virtual-items`, `egaf-rich-text`, `sticky`/`egaf-portal` |
| **L2 Style & Motion** | ECSS selector cascade, OKLCH host-theme synthesis, physics transitions | `egaf-stylesheet`, `egaf-defstyle`, `egaf-host-theme-palette` (`'emacs`), `:hover`/`:focus`, `egaf-spring` |
| **L3 Reactive Runtime** | Fine-grained signals, path stores, non-blocking async, in-canvas editor | `egaf-ref`, `egaf-computed`, `egaf-store-create`, `egaf-process-run`, `egaf-defcomponent`, `egaf-defapp`, `egaf-editable` |
| **L4 Widgets & Emacs Fusion** | Headless primitives, desktop widgets, Spatial Text-DOM, ecosystem bridges | `egaf-toolbar`, `egaf-data-table`, `egaf-chart`, `egaf-dom`, `egaf-emacs`, `egaf-define-transient` |

## Spatial Text-Canvas Isomorphism (`egaf-dom`)

Traditional GUI toolkits embedded in Emacs force every package to either reimplement search, selection, and jumping from scratch or abandon Emacs plugins altogether. `egaf-dom` solves this at the framework root by maintaining a bidirectional, sub-pixel spatial mapping between Emacs's four C-kernel buffer primitives (`Buffer Text`, `point`, `region`, and `overlays`) and live GPU glyph geometry:

- **Zero-Adapter Ecosystem Compatibility**: All visible text — plus unclipped off-screen virtual-scroll rows — is projected into the app's underlying Emacs buffer in 2D visual reading order with an `O(log N)` interval table. Native `C-s` (`isearch`), `swiper`, `consult-line`, `avy`, `ace-window`, `symbol-overlay`, and `iedit` render highlights, selection capsules, and jump badges directly onto the 60/120 FPS GPU canvas with zero per-plugin adapters. When `point` lands on an off-screen virtual row, EGAF scrolls it into view in under 1 ms.
- **Native Motion & Structured Clipboard**: Arrow keys, `C-b/f/p/n/a/e`, `C-v/M-v`, `C-l`, `C-SPC`, and mouse text drag behave identically to text buffers. `M-w` copies both plain text and structured `'egaf-object` plists (processes, songs, playlists), while `C-y` yanks them back into queues, playlists, or editable collections.
- **In-GUI Live Visual Editing (`C-x C-q`)**: Pressing `C-x C-q` enters `egaf-edit-mode` **without hiding the GPU canvas**. Standard Emacs editing commands (`flush-lines`, `sort-lines`, `reverse-region`, `kill-line`, `C-/` undo) stream live drafts straight to the GPU; `C-c C-c` reconciles changes against the backing API (sending `SIGTERM`, killing Emacs buffers, or updating a music queue) and `C-c C-k` rolls back cleanly.

## Headless Programmability & Emacs Bridges (`egaf-emacs`)

- **Headless-First Lifecycle**: Any EGAF app can run without opening a GUI window (`egaf-app-ensure`). Callers query live state (`egaf-app-query`) or trigger actions (`egaf-app-call`) from Elisp, Org-mode, timers, or `mode-line`, then promote the same live session into a GPU window later with zero state loss.
- **User Extensibility**: `egaf-register-action` and `egaf-register-query` let users add custom commands in `init.el` that automatically appear in `C-c C-a` (`egaf-app-execute-action`) and the app's Magit-style `?` `transient` panel.
- **Pure Host Theme by Default**: All EGAF apps default to `:theme 'emacs`, synthesizing accessible WCAG AA surface, border, track, and accent tokens in OKLCH space directly from the active Emacs theme (`load-theme` updates live apps automatically).

## Production Applications Built on EGAF

### `egaf-monitor` — Cross-Host Activity Monitor

`M-x egaf-monitor` (full window) and `M-x egaf-monitor-sidebar` (docked strip) provide real-time CPU, Memory, Disk, Network, and Emacs internal telemetry across both the local machine and connected `egfx-mesh` remote Linux hosts:

- **Virtualized Process Table & Hierarchy (`h`)**: Handles 700+ processes effortlessly with collapsible parent-child trees, toggleable Inspector drawer (`i`), live 60 s load waveform with hover scrub, and remote `SIGTERM` / `SIGKILL`.
- **Emacs-Native Actions**: `RET` on Disk opens the mount point in `Dired` (or remote `/mesh:` `Dired`); `RET` on Emacs Timers jumps to the Elisp source via `find-function-other-window`; `C-x C-q` lets you delete rows like `proced` / `ibuffer` to terminate processes or kill buffers.
- **Headless Queries**: `(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)` works from any Elisp function or status bar.

### `egaf-ncm` — NetEase Cloud Music 3.x Client

`M-x egaf-ncm` (full desktop client), `M-x egaf-ncm-sidebar` (mini-player sidebar), `M-x egaf-ncm-dispatch` (global `transient` panel), and `M-x egaf-ncm-mode-line-mode` (live clickable song & synced lyric in `mode-line`):

- **Desktop Chrome & Lossless Playback**: Responsive left navigation rail, autocomplete search, home recommendations, personal playlists, charts, podcast FM, vinyl turntable with YRC/LRC synced lyrics, comments & play queue drawers, EQ presets, speed control, and sleep timer over non-blocking `mpv.sock` IPC.
- **Deep Emacs Integration**: Interactive `*NetEase Lyrics*` buffer (`L`, where `RET` seeks `mpv` to any lyric line), `[[netease:song:<id>@<sec>]]` Org timestamp links (`egaf-ncm-org-insert-link`), `C-x r m` bookmarks, and full `egaf-dom-apply-edit` batch queue editing in pure Elisp.

### `egaf-mesh` & `egfx-arcade`

Both the multi-host workspace workbench ([`egaf-mesh`](/egfx-mesh/)) and the 26-title GPU game library ([`EGFX ARCADE`](/game-ecosystem/)) are built declaratively on EGAF.

## Installation

Install from the [`egfx` package archive](/introduction/#option-1-egfx-package-archive-recommended):

```elisp
;; After adding ("egfx" . "https://emacs-gfx.github.io/packages/") to package-archives:
M-x package-install RET egaf-monitor RET   ;; installs egfx + egaf + egaf-monitor
M-x package-install RET egaf-ncm RET       ;; installs egfx + egaf + egaf-ncm
M-x egfx-install-all-native RET            ;; download prebuilt egfx GPU engine
```

## Minimal `egaf-defapp` Example

```elisp
(require 'egaf)

(egaf-defapp my-tasks
  :doc "Open a responsive GPU task inspector."
  :buffer "*my-tasks*"
  :palette :theme
  :state '(:theme emacs :tab all :query "" :selected 1
           :rows ((:id 1 :name "GPU ECSS Cascade"      :kind "core" :ms 0.4)
                  (:id 2 :name "Elastic Virtual Table" :kind "ui"   :ms 0.8)))
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'all)))
        (cons "2" (lambda (a) (egaf-set a :tab 'core)))
        (cons "3" (lambda (a) (egaf-set a :tab 'ui)))
        (cons "/" (lambda (a) (egaf-focus a 'tasks-search)))
        (cons "t" #'egaf-cycle-palette))
  :render
  (lambda (app st vw _vh)
    (let ((tab (egaf-get app :tab 'all)))
      (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
        (egaf-toolbar
         :breakpoint 760.0
         :center (egaf-segmented '((all "All") (core "Core") (ui "UI"))
                                 :bind :tab :item-width 68.0)
         :right (egaf-search-bar :bind :query :input-id 'tasks-search
                                 :width (if (< vw 560.0) 132.0 176.0)))
        (egaf-data-table
         :key 'tbl :flex 1.0
         :row-id :id :bind :selected :filter :query :sort-by :ms
         :where (unless (eq tab 'all)
                  (lambda (r) (equal (plist-get r :kind) (symbol-name tab))))
         :rows (egaf-get app :rows)
         :columns '((:key :name :title "Task"  :width (:minmax 120.0 (:fr 1)))
                    (:key :kind :title "Layer" :width 84.0 :hide-below 540 :mono t)
                    (:key :ms   :title "Time"  :width 96.0 :align right :format "%.1f ms")))))))
```

For full component contracts, responsive layout breakpoints, and real-GUI testing rules, see [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md).
