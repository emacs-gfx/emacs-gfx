# egaf

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egaf/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**Emacs Graphical Application Framework (`egaf`)** is a five-layer declarative 120 FPS GPU GUI framework for stock **GNU Emacs 29.1+**, built directly on [`egfx`](https://github.com/emacs-gfx/egfx)'s retained GPU scene protocol (Metal / Direct3D 11 / Vulkan, zero OpenGL, zero external UI dependencies).

Unlike opaque embedded webviews or Electron shells, EGAF keeps Emacs's text-centric workflow intact through **Spatial Text-Canvas Isomorphism (`egaf-dom`)** and headless Elisp programmability (`egaf-emacs`): every GPU app adapts automatically to your active Emacs theme and works seamlessly with `isearch`, `swiper`, `consult-line`, `avy`, `ace-window`, `M-w`/`C-y`, `C-x C-q` live editing, `transient`, `bookmark.el`, and Org-mode.

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="EGAF powering egaf-monitor cross-host GPU Activity Monitor inside GNU Emacs" width="100%">
</p>

## Five-Layer Architecture

- **L0 — GPU 2D Paint & Vector Substrate**: Solid, linear-gradient, and radial-gradient fills, independent 4-corner radii and 4-side borders, outer `:ring`, multi-layer `:shadow`, GPU `:transform`, `<svg viewBox>` / pixel-exact `egaf-vector`, and `:draw` procedural escape hatches.
- **L1 — 2D Flexbox, CSS Track Grid & Elastic Virtualization**: Algebraic units (`px`, `:pct`, `:vw`, `:vh`, `fill`, `auto`, `:calc`), Flexbox (`row`/`column`/wrap), 2D Track Grid (`:cols` with `:fr`, `:minmax`, `:col-span`, `:row-span`), layout-time elastic scroll virtualization (`:virtual-items`), multi-span `egaf-rich-text`, `sticky`/`egaf-portal`, and subtree memoization.
- **L2 — ECSS Selector Cascade, OKLCH Host Theme & Physics Animations**: Selector specificity cascade (`egaf-stylesheet`), reusable styles (`egaf-defstyle`), design variables (`egaf-vars`), automatic WCAG AA OKLCH host-face palette synthesis (`'emacs` default), pseudo-states (`:hover`, `:active`, `:focus`, `:selected`), `:container` queries, and demand-driven 60/120 FPS `egaf-spring` / `egaf-transition`.
- **L3 — Reactive Core, Non-Blocking Async & In-Canvas Editor**: Fine-grained `egaf-ref`, `egaf-computed`, `egaf-watch`, `egaf-batch`, `egaf-store-create`, non-blocking `egaf-process-run`, component-scoped `egaf-defcomponent` (`egaf-use-signal`, visibility-paused `egaf-use-poll`), two-way `:bind`, `egaf-defapp`, skin-agnostic overlay slots (`egaf-overlay-set`), and GPU-rendered `egaf-editable` / `egaf-textarea` with OS IME and `C-c '` live buffer editing.
- **L4 — Spatial Text-Canvas Isomorphism (`egaf-dom`), Headless Bridges (`egaf-emacs`) & Desktop Widgets**:
  - **Zero-Adapter Emacs Plugin Fusion (`egaf-dom`)**: Projects all visible UI text and off-screen virtual-scroll rows into the underlying Emacs buffer in 2D visual reading order with an `O(log N)` sub-pixel coordinate map. Standard `C-s` (`isearch`), `swiper`, `consult-line`, `avy`, `ace-window`, `symbol-overlay`, and `iedit` composite highlights, selection capsules, and jump badges directly onto the GPU canvas (auto-scrolling off-screen matches in `< 1 ms`). `M-w` copies both text and structured `'egaf-object` plists; `C-x C-q` edits live **without hiding the GPU canvas** (`flush-lines`, `sort-lines`, `C-/` undo, `C-c C-c` commit).
  - **Headless Elisp Programmability (`egaf-emacs`)**: Run apps headlessly via `egaf-app-ensure`, query pure data (`egaf-app-query`), invoke actions (`egaf-app-call`), register personal commands in `init.el` (`egaf-register-action`, auto-wired into `C-c C-a` and `?` `transient` menus), and bookmark app views (`C-x r m`).
  - **Adaptive Desktop Widget Kit**: `egaf-toolbar` (`:breakpoint`), `egaf-segmented`, `egaf-data-table` (virtualized sorting, filtering, `:tree-parent` trees, `:hide-below` responsive columns), `egaf-chart`, `egaf-notify`, `egaf-confirm`, `egaf-popup-menu`, and `egaf-mount-sidebar`.

## Production Apps Built on EGAF

- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)** — Cross-host native GPU Activity Monitor & sidebar for local/remote OS processes, memory, disks, network, and Emacs internals.
- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)** — Dockable multi-host workspace sidebar & workbench for persistent 120 FPS GPU terminals, `/mesh:` Dired, and remote Web services.
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)** — NetEase Cloud Music 3.x GPU desktop client, mini-player sidebar, headless Elisp API, and synced lyrics.
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-games)** — 26-title bilingual GPU cover-wall game launcher.

## Installation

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

## Minimal Example: Responsive `egaf-defapp`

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

## Documentation

- Online manual: [https://emacs-gfx.github.io/egaf/](https://emacs-gfx.github.io/egaf/)
- Developer guide: [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)
