---
title: EGAF — Declarative GPU GUI & Emacs Fusion
description: Five-layer declarative 120 FPS native GPU GUI framework for stock GNU Emacs 29.1+ with Spatial Text-Canvas Isomorphism (egaf-dom), headless Elisp programmability (egaf-emacs), and production desktop applications.
---

**EGAF (`egaf`, Emacs Graphical Application Framework)** is a five-layer declarative native GPU GUI framework built directly on `egfx`'s retained hardware rendering pipeline for stock **GNU Emacs 29.1+** (macOS Metal, Windows Direct3D 11, and Linux Vulkan with zero external UI toolkit dependencies).

EGAF is designed around a single architectural premise: delivering modern 120 FPS 2D layout and vector graphics inside Emacs while preserving 100% of Emacs's text-buffer interaction model and Lisp programmability. Through **Spatial Text-Canvas Isomorphism (`egaf-dom`)** and **View-Decoupled Headless Programmability (`egaf-emacs`)**, every EGAF application inherits your active Emacs theme automatically and behaves as a first-class text and Elisp citizen across search, motion, structured clipboards, in-place buffer editing, and headless automation.

![EGAF and egaf-monitor: 700+ collapsible process hierarchy tree, Inspector drawer, and 60s CPU load waveform](/showcase/egaf-01-monitor-tree-inspector.webp)

## 1. Five-Layer Architectural Overview

EGAF is organized into five orthogonal layers. Layers L0 through L3 provide hardware-accelerated 2D rendering, responsive layout virtualization, host-theme synthesis, and reactive concurrency; Layer L4 anchors the entire GPU view tree bidirectionally back into Emacs's core primitives.

| Layer | Architectural Responsibility | Core Primitives |
| --- | --- | --- |
| **L0 Hardware Paint & Vector** | 2D surfaces, linear/radial gradients, independent radii & borders, multi-shadows, transforms, and vector paths | `egaf-box`, `:shadow`, `egaf-vector`, `:draw` |
| **L1 2D Layout & Virtualization** | Flexbox, 2D CSS Track Grid, layout-time elastic scroll virtualization, multi-span rich text, and subtree memoization | `:cols` (`:fr`, `:minmax`, `:col-span`), `:virtual-items`, `egaf-rich-text`, `egaf-portal` |
| **L2 Style Cascade & Host Theme** | ECSS selector cascade, WCAG AA OKLCH host-theme synthesis, container queries, and demand-driven physics motion | `egaf-stylesheet`, `egaf-defstyle`, `egaf-host-theme-palette` (`'emacs`), `egaf-spring` |
| **L3 Reactive State & Concurrency** | Fine-grained signals, path stores, non-blocking async I/O, component state, and native-IME canvas text editors | `egaf-ref`, `egaf-computed`, `egaf-store-create`, `egaf-process-run`, `egaf-defcomponent`, `egaf-defapp`, `egaf-editable` |
| **L4 Widgets & Ecosystem Isomorphism** | Adaptive desktop widget kit, Spatial Text-Canvas Isomorphism engine, and headless Emacs ecosystem bridges | `egaf-ui-toolbar`, `egaf-ui-data-table`, `egaf-ui-chart`, `egaf-dom`, `egaf-emacs`, `egaf-ui-define-transient` |

## 2. Spatial Text-Canvas Isomorphism (`egaf-dom`)

`egaf-dom` maintains an `O(log N)` bidirectional sub-pixel mapping between the 2D visual glyph geometry on the GPU canvas (including unclipped off-screen rows inside virtualized collections) and Emacs's four C-kernel buffer primitives: `Buffer Text`, `point`, `region`, and `overlays`.

Because this isomorphism operates at the framework substrate, any built-in Emacs mechanism or third-party package that reads buffer text, moves `point`, or places overlays works out of the box across four universal capability classes:

1. **Spatial Cursor Motion & Viewport Synchronization**: Standard Emacs motion commands (`C-b/f/p/n/a/e`, arrow keys), paging (`C-v/M-v`, `C-l`), mark selection (`C-SPC`), and mouse text drag traverse the 2D GPU glyph stream directly. Moving `point` onto an off-screen virtualized row scrolls it smoothly into view in under `1 ms`.
2. **Full-Text Search, Filtering & Visual Overlay Composition**: Every search, navigation, and multi-cursor package (`isearch`, `swiper`, `consult-line`, `avy`, `ace-window`, `symbol-overlay`, `iedit`) composites its highlight capsules, active regions, and jump badges directly onto the 120 FPS GPU surface with zero per-package adapter code.
3. **Bimodal Structured Clipboard**: Copying (`M-w`) places human-readable text onto the kill-ring while carrying typed `'egaf-object` domain metadata (such as process records, tracks, or playlists); yanking (`C-y`) transfers structured domain entities seamlessly across queues, collections, and text buffers.
4. **In-GUI Live Buffer Reconciliation (`C-x C-q`)**: Entering `egaf-edit-mode` keeps the live GPU interface visible while full Emacs text-editing commands (`flush-lines`, `sort-lines`, `reverse-region`, `C-/` undo) stream draft updates straight to the GPU canvas. Pressing `C-c C-c` reconciles the buffer diff back into domain state; `C-c C-k` rolls back cleanly.

![Locate any track on the GPU song table via C-s / swiper and press RET directly to play](/showcase/egaf-04-search-and-ret-play.webp)

![Press C-SPC (set-mark) directly on the 60 FPS GPU rotating black-vinyl lyrics canvas to select and copy lyrics into Org](/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp)

![In-GUI C-x C-q Play Queue editing with plain-text song search insertion while keeping the GPU canvas live](/showcase/egaf-07-live-cx-cq-queue-and-text-add.webp)

## 3. View-Decoupled Headless Programmability & Visual Unity (`egaf-emacs`)

In EGAF, a GPU window is an optional view projection over a reactive state machine that exposes standardized **Queries**, **Actions**, and **Lifecycle Hooks**:

- **Headless Service Execution & Live View Promotion**: Any EGAF application can run in the background without opening a window (`egaf-app-ensure`). Scripts, timers, Org workflows, and `mode-line` segments query structured data via `egaf-app-query` and invoke commands via `egaf-app-call`; opening the GUI later attaches directly to the running instance with zero state loss.
- **Unified Command Surfaces & User Extensibility**: Built-in app commands and user-defined extensions registered in `init.el` (`egaf-register-action`, `egaf-register-query`) populate the annotated `completing-read` palette (`C-c C-a`) and Magit-style `transient` menu (`?`) automatically, alongside native `bookmark.el` state persistence (`C-x r m` / `C-x r b`).
- **OKLCH Host-Theme Synthesis**: All applications default to `:theme 'emacs`, deriving WCAG AA-compliant surfaces, borders, tracks, and accents in perceptually uniform OKLCH space directly from your active Emacs faces and updating live on `load-theme`.

![Live interactive 120 FPS GPU widget embedded inline inside Org prose (egaf-mount-inline) beside auto-discovered personal keycaps](/showcase/egaf-08-org-inline-gpu-and-timestamp-links.webp)

![Zero-config host theme inheritance: Elisp code buffer and two GPU apps switching to Modus Operandi Light in lockstep](/showcase/egaf-03-light-dark-host-theme.webp)

## 4. Production Application Matrix

Seven production packages demonstrate EGAF across system telemetry, financial charting & derivatives research, instant messaging, distributed workspaces, desktop music & open-protocol podcast media, and high-concurrency visual catalogs:

### 1. `egaf-monitor` — Cross-Host Native GPU Activity Monitor
Provides both a full desktop monitor (`M-x egaf-monitor`) and a compact docked strip (`M-x egaf-monitor-sidebar`) unifying telemetry across your local workstation and connected [`egfx-mesh`](/egfx-mesh/) remote Linux hosts:
- **Five Telemetry Domains**: Virtualized 700+ row process table with collapsible parent-child trees (`h`), toggleable Inspector drawer (`i`), and 60-second hover-scrubbable waveforms across **CPU**, **Memory**, **Disk** (`RET` opens local or remote `/mesh:` `Dired`), **Network**, and **Emacs** internals (`Buffers`, `Timers` source jump, `Subprocesses`, and Lisp heap GC).
- **Text Isomorphism & Headless Queries**: Delete rows in `C-x C-q` to terminate processes or kill buffers, export Org snapshots (`E`), or query `(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)` from any Elisp function.

![Compact docked resource strip (egaf-monitor-sidebar) beside an Elisp code buffer](/showcase/egaf-02-responsive-and-sidebars.webp)

![Pressing RET on an active Emacs timer row jumps straight to its Elisp defun source via find-function-other-window](/showcase/egaf-06-avy-and-ret-jump-source.webp)

### 2. `egaf-ncm` — NetEase Cloud Music 3.x Native GPU Client
Delivers a full desktop client (`M-x egaf-ncm`), mini-player sidebar (`M-x egaf-ncm-sidebar`), global `transient` controller (`M-x egaf-ncm-dispatch`), and live `mode-line` lyric ticker (`M-x egaf-ncm-mode-line-mode`):
- **Desktop Media Chrome & Lossless Audio**: Collapsible navigation rail, autocomplete search, recommendations, playlists, charts, artist pages, podcasts, personal FM, lossless FLAC downloads, and 60 FPS vinyl playback with word-timed YRC/LRC lyrics over non-blocking `mpv.sock` IPC.
- **Emacs Workflow Synergy**: Headless background playback, batch queue editing via `C-x C-q` or `egaf-dom-apply-edit`, interactive `*NetEase Lyrics*` buffer (`L`, where `RET` seeks to any line), and `[[netease:song:<id>@<sec>]]` Org timestamp links (`egaf-ncm-org-insert-link`).

### 3. `egaf-market` — Multi-Market Research, Options & Charting Workstation
Delivers a 7-workspace CN/HK/US & Options research terminal (`M-x egaf-market`), compact watchlist sidebar (`M-x egaf-market-sidebar`), and headless programmable market engine:
- **Charting, Screening, F9 PK & Full Options Desk**: 10-timeframe candlestick & intraday charts with CYQ chip distribution profiles, trendline/Fibonacci drawing tools, centered GPU research memos, multi-factor & convertible-bond double-low screener, 2–4 stock side-by-side F9 PK, 24+ underlying CN/US Options T-Matrix (Greeks, IV Smile, OI Wall & Max Pain, 8-preset multi-leg Payoff), and CN/US Treasury yield & global FX macro review.
- **Isolated Real Holdings & Emacs Synergy**: Separate `real_holdings.json` multi-currency CNY valuation ledger alongside an isolated `1,000,000` paper/plan desk, `C-x C-q` live portfolio & watchlist buffer editing, `0 ms` `snapshot.json` cold boot, and centered GPU environment latency diagnostics (`M-x egaf-market-check-env`).

### 4. `egaf-podcast` — Account-Free Open-Protocol Native GPU Podcast Client
Delivers an open-protocol desktop podcast client (`M-x egaf-podcast`), docked mini-player sidebar (`M-x egaf-podcast-sidebar`), global GPU control panel (`M-x egaf-podcast-dispatch`), and `mode-line` progress indicator (`M-x egaf-podcast-mode-line-mode`):
- **100% Open Protocols, SQLite WAL Store & Native `mpv` DSP**: Bilingual `中文 / Global` public podcast directory, standard RSS / Atom XML feeds, Podcasting 2.0 `<podcast:transcript>` & Podlove chapters, OPML 2.0 import/export, account-free Apple Podcasts & Xiaoyuzhou share-link playback, dual-runtime SQLite WAL store (`podcast.sqlite` with local listening stats, bookmarks hub, and download manager), frameless symmetric soundwave scrubber, and `mpv` Trim Silence & Voice Boost filters.
- **Emacs Workflow Synergy**: Centered GPU Omnibox (`J`), clickable `[MM:SS]` Shownotes & windowed auto-follow transcripts, `[[podcast:episode:<eid>@<sec>]]` Org links (`O`), 1-key ±20s Org clip capture (`C`), full episode Org note export (`X`), and `C-x C-q` live queue/subscriptions/favorites editing.

### 5. `egaf-telegram` — Declarative GPU Telegram Desktop Client over TDLib
Delivers a 60/120 FPS Telegram Desktop workstation (`M-x egaf-telegram`), docked sidebar (`M-x egaf-telegram-sidebar`), centered GPU command palette (`M-x egaf-telegram-dispatch`), and `mode-line` unread counter (`M-x egaf-telegram-mode-line-mode`):
- **Signal-Isolated TDLib Engine & 24 FPS GPU Media Cinema**: Frame-0 `ui-cache.eld` pre-hydration, component-isolated composer & O(1) virtualized timeline, 100% viewport media gallery with 24 FPS in-Emacs GPU MJPEG video streaming (`scripts/video-frame-stream.py` + `mpv`), isolated `~/.emacs.d/egaf-telegram/` TDLib session (QR / Phone / 2FA, SOCKS5 / HTTP / MTProto proxy), 48 kHz Opus voice recording, multi-file DnD albums, Chat Folders & Forum Topics, inline translation (`T`), and Voice-to-Text (`X`).
- **Emacs Workflow Synergy**: Centered GPU Chat Switcher Omnibox (`C-c j`), `egaf-telegram-send-region` / `-buffer` / `-file`, fenced code cards (`Copy` / `Buffer`), `*Telegram Chat*` projection (`E`), `[[tg:chat:<cid>/msg:<mid>]]` Org deep links (`O`), Org/Markdown export (`C-c e`), and `C-x C-q` live message deletion.

### 6. `egaf-mesh` & `egfx-arcade`
- **[`egaf-mesh`](/egfx-mesh/)**: Dockable multi-host persistent workspace sidebar and workbench orchestrating 120 FPS persistent GPU terminals, `/mesh:` native `Dired`, and remote Web services.
- **[`EGFX ARCADE`](/game-ecosystem/)**: 26-title bilingual GPU cover-wall game launcher.

## 5. Installation & Minimal Declarative Example

Install directly from the [`egfx` package archive](/introduction/#option-1-egfx-package-archive-recommended):

```elisp
;; After adding ("egfx" . "https://emacs-gfx.github.io/packages/") to package-archives:
M-x package-install RET egaf-monitor RET   ;; installs egfx + egaf + egaf-monitor
M-x package-install RET egaf-market RET    ;; installs egfx + egaf + egaf-market
M-x package-install RET egaf-ncm RET       ;; installs egfx + egaf + egaf-ncm
M-x package-install RET egaf-podcast RET   ;; installs egfx + egaf + egaf-podcast
M-x package-install RET egaf-telegram RET  ;; installs egfx + egaf + egaf-telegram
M-x egfx-install-all-native RET            ;; downloads prebuilt egfx GPU engine
```

The following self-contained `egaf-defapp` defines a 120 FPS responsive GPU application with an adaptive toolbar, two-way `:bind` filtering, and a virtualized data table — automatically inheriting full `egaf-dom` and `egaf-emacs` integration:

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
        (egaf-ui-toolbar
         :breakpoint 760.0
         :center (egaf-ui-segmented '((all "All") (core "Core") (ui "UI"))
                                 :bind :tab :item-width 68.0)
         :right (egaf-ui-search-bar :bind :query :input-id 'tasks-search
                                 :width (if (< vw 560.0) 132.0 176.0)))
        (egaf-ui-data-table
         :key 'tbl :flex 1.0
         :row-id :id :bind :selected :filter :query :sort-by :ms
         :where (unless (eq tab 'all)
                  (lambda (r) (equal (plist-get r :kind) (symbol-name tab))))
         :rows (egaf-get app :rows)
         :columns '((:key :name :title "Task"  :width (:minmax 120.0 (:fr 1)))
                    (:key :kind :title "Layer" :width 84.0 :hide-below 540 :mono t)
                    (:key :ms   :title "Time"  :width 96.0 :align right :format "%.1f ms")))))))
```

For complete component contracts, responsive layout rules, and GUI verification standards, see [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md).
