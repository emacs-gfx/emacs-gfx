# egaf

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egaf/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**Emacs Graphical Application Framework (`egaf`)** is a five-layer declarative 120 FPS native GPU GUI framework for stock **GNU Emacs 29.1+**, built directly on [`egfx`](https://github.com/emacs-gfx/egfx)'s retained hardware rendering pipeline (macOS Metal, Windows Direct3D 11, and Linux Vulkan with zero external UI toolkit dependencies).

EGAF establishes an architectural isomorphism between modern 2D desktop graphics and Emacs's text-buffer model: through **Spatial Text-Canvas Isomorphism (`egaf-dom`)** and **View-Decoupled Headless Programmability (`egaf-emacs`)**, every EGAF application inherits your active Emacs theme automatically and participates natively in Emacs search, cursor motion, structured clipboards, live in-place editing, and Elisp scripting.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="EGAF powering egaf-monitor cross-host GPU Activity Monitor inside GNU Emacs" width="100%">
</p>
<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp" alt="C-SPC set-mark region selection right on the 60 FPS GPU rotating vinyl lyrics screen" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-08-org-inline-gpu-and-timestamp-links.webp" alt="Live interactive 120 FPS GPU card embedded inline inside Org prose via egaf-mount-inline" width="49%">
</p>

## 1. Five-Layer Architectural Stack

- **L0 — Hardware 2D Paint & Vector Substrate**: Solid, linear-gradient, and radial-gradient fills, independent 4-corner radii and 4-side borders, outer `:ring`, multi-layer `:shadow`, GPU `:transform`, `<svg viewBox>` / pixel-exact `egaf-vector`, and `:draw` procedural rendering.
- **L1 — 2D Grid Layout & Elastic Virtualization**: Algebraic units (`px`, `:pct`, `:vw`, `:vh`, `fill`, `auto`, `:calc`), Flexbox (`row`/`column`/wrap), 2D CSS Track Grid (`:cols` with `:fr`, `:minmax`, `:col-span`, `:row-span`), layout-time elastic scroll virtualization (`:virtual-items`), multi-span `egaf-rich-text`, `sticky` / `egaf-portal`, and subtree memoization.
- **L2 — ECSS Cascade, OKLCH Host Theme & Physics Motion**: Selector specificity cascade (`egaf-stylesheet`), reusable styles (`egaf-defstyle`), design variables (`egaf-vars`), automatic WCAG AA OKLCH host-face palette synthesis (`:theme 'emacs` default), pseudo-states (`:hover`, `:active`, `:focus`, `:selected`), `:container` queries, and demand-driven 60/120 FPS `egaf-spring` / `egaf-transition`.
- **L3 — Reactive State, Non-Blocking Async & Canvas Editor**: Fine-grained `egaf-ref`, `egaf-computed`, `egaf-watch`, `egaf-batch`, `egaf-store-create`, non-blocking `egaf-process-run`, component-scoped `egaf-defcomponent` (`egaf-use-signal`, visibility-paused `egaf-use-poll`), two-way `:bind`, `egaf-defapp`, skin-agnostic overlay slots (`egaf-overlay-set`), and GPU-rendered `egaf-editable` / `egaf-ui-textarea` with native OS IME.
- **L4 — Adaptive Desktop Widgets & Emacs Ecosystem Isomorphism**: Responsive `egaf-ui-toolbar` (`:breakpoint`), `egaf-ui-segmented`, virtualized `egaf-ui-data-table` (sorting, filtering, `:tree-parent` hierarchies, `:hide-below` responsive columns), `egaf-ui-chart`, `egaf-ui-notify`, `egaf-ui-confirm`, `egaf-ui-popup-menu`, `egaf-mount-sidebar`, and bidirectional Emacs bridges (`egaf-dom`, `egaf-emacs`).

## 2. Two Core Emacs Fusion Pillars

### 1. Spatial Text-Canvas Isomorphism (`egaf-dom`)
Maintains an `O(log N)` bidirectional sub-pixel mapping between 2D GPU glyph geometry (including unclipped off-screen rows in virtualized collections) and Emacs's four C-kernel primitives (`Buffer Text`, `point`, `region`, `overlays`), unlocking four universal zero-adapter capability classes:
- **Four-State Pane-Locked Cursor & Viewport Alignment**: Opens in cursorless `navigation` mode so single-key app `:shortcuts` and table navigation work conflict-free; clicking pure text, dragging text, `C-SPC`, `C-s`, or `C-c v` (`egaf-dom-toggle-caret`) enters pane-locked `text` mode (`egaf-interaction-state`) where native Emacs motion, `digit-argument`, `C-x h`, and mouse drag stay strictly inside the active pane (`ESC` / `C-g` or blank/control click dismisses) while scrolling off-screen virtual rows into view in `< 1 ms`;
- **Full-Text Search & Live Overlay Composition**: `isearch`, `swiper`, `consult-line`, `avy`, `ace-window`, `symbol-overlay`, and `iedit` composite highlight capsules, active regions, and jump badges straight onto the 120 FPS GPU surface;
- **Bimodal Structured Clipboard**: `M-w` copies human-readable text together with typed `'egaf-object` domain plists; `C-y` yanks structured entities seamlessly across queues, playlists, and editable lists;
- **In-GUI Live Buffer Reconciliation (`C-x C-q`) & Explicit DOM View (`M-x egaf-dom-toggle-view`)**: `egaf-edit-mode` keeps the live GPU canvas visible while standard buffer editing commands (`flush-lines`, `sort-lines`, `C-/` undo) preview changes live on screen, reconciling back to domain state on `C-c C-c` (or rolling back on `C-c C-k`); underlying DOM buffer text stays strictly invisible unless explicitly revealed with `M-x egaf-dom-toggle-view`.

### 2. View-Decoupled Headless Programmability (`egaf-emacs`)
- **Headless Service Lifecycle**: Run any app without a window (`egaf-app-ensure`), read structured state (`egaf-app-query`), trigger commands (`egaf-app-call`), and open or close the GPU view at any time with zero state loss;
- **Unified Command & Bookmark Surfaces**: App actions and user extensions registered in `init.el` (`egaf-register-action`, `egaf-register-query`) populate `C-c C-a` (`egaf-app-execute-action`) and centered EGAF GPU `?` command & shortcut panels (`egaf-ui-define-transient`) automatically, alongside native `bookmark.el` state persistence (`C-x r m`).
- **Remote Host Adapter SPI (`egaf-remote-*`)**: Clean, transport-agnostic remote viewport and multi-session extension protocol powering external display hosts such as the standalone `egaf-web` browser & self-hosted server package with zero Web runtime overhead inside `egaf` core.

## 3. Production Application Matrix

- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)** — Cross-host native GPU Activity Monitor & sidebar for local and `egfx-mesh` remote OS processes, memory, disks, network, and Emacs internals.
- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)** — Dockable multi-host persistent workspace sidebar & workbench.
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)** — NetEase Cloud Music 3.x native GPU desktop client, mini-player sidebar, and headless Elisp music engine.
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-games)** — 26-title bilingual GPU cover-wall game launcher.

## 4. Installation

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf RET
;; M-x egfx-install-all-native RET
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egaf.git
make -C egfx/native
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egaf")
(require 'egaf)
```

## 5. Minimal Declarative Example: `egaf-defapp`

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

## Documentation & Reference Apps

- Canonical reference application: [`apps/egaf-monitor`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-monitor)
- Production EGAF applications in the monorepo: [`apps/egaf-ncm`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-ncm), [`apps/egaf-mesh`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-mesh), and [`apps/egfx-browser`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egfx-browser)
- Online manual: [https://emacs-gfx.github.io/egaf/](https://emacs-gfx.github.io/egaf/)
- Developer guide: [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)

## Issues & Pull Requests

`emacs-gfx/egaf` is a read-only projection of `packages/egaf` in the `emacs-gfx` monorepo. Please file `egaf` bug reports and feature requests directly in [emacs-gfx/egaf/issues](https://github.com/emacs-gfx/egaf/issues) (or in [emacs-gfx/emacs-gfx/issues](https://github.com/emacs-gfx/emacs-gfx/issues) under component `egaf`), and open all pull requests in [emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx/pulls).
