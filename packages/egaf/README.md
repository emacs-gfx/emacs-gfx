# egaf

**Emacs Graphical Application Framework** (`egaf`) is a universal, five-layer, declarative GPU-accelerated GUI system for GNU Emacs 29.1+, built directly on `egfx`'s native retained GPU scene protocol.

Rather than locking applications inside a fixed widget skin or bloating core runtime code, `egaf` keeps a minimal, skin-agnostic reactive & layout core and builds its official desktop widget kit strictly on top of public core APIs — letting developers author everything from adaptive desktop tools (`M-x egaf-monitor`) to cardless editorial broadsheets, spatial glass panels, Neo-Brutalist posters, and docked Emacs IDE sidebars (`M-x egaf-gallery`).

> **Developer Guide**: Read **[Building GUI Applications with EGAF](../../docs/building-egaf-apps.md)** for the full package skeleton, responsive split-window rules, API reference, and real-GUI verification checklist.

## Five-Layer Architecture

- **L0 — Universal GPU 2D Paint & Vector Substrate**: Any `egaf-box` supports solid, angled linear-gradient (`(:linear deg c1 c2)`), and radial-gradient (`(:radial cx cy r c1 c2)`) fills, independent 4-corner border-radius (`'(tl tr br bl)`), independent 4-side borders (`:border-top`, `:border-right`, `:border-bottom`, `:border-left`), outer `:ring`, multi-layer `:shadow` and glow stacks, center-origin GPU `:transform` (`:tx`, `:ty`, `:scale`), scalable `<svg viewBox>` or pixel-exact (`:view-box 'pixel` + `:render (lambda (w h) ...)`) vector graphics (`egaf-vector`), and `:draw` procedural `<canvas>` escape hatches.
- **L1 — Universal 2D Box, Track Grid, Elastic Virtualization & Rich Inline Layout Engine**: Algebraic units (`px`, `(:pct N)`, `(:vw N)`, `(:vh N)`, `fill`, `auto`, `(:calc +|-|*|/ A B)`), 4-side `padding` and `margin`, Flexbox (`row`/`column`, grow/shrink/wrap), full 2D CSS Track Grid (`:cols '(220 (:fr 2) (:fr 1) auto (:minmax 120 (:fr 1)))` with proportional narrow-viewport overflow protection and `:col-span`/`:row-span` Bento occupancy), layout-time elastic scroll virtualization (`:virtual-items` on `egaf-scroll` with `:flex 1.0` / `:height 'fill`), flowing multi-span `egaf-rich-text`, `relative`/`absolute`/`sticky`/`egaf-portal` positioning, 2D `overflow-x`/`overflow-y` scroll, and weak `:test 'eq` subtree layout memoization.
- **L2 — Full ECSS Selector Cascade, OKLCH Host Theme & Physics/Easing Animation Engine**: Complete CSS selector specificity & combinator cascade (`egaf-stylesheet`, `egaf-css-read-rules`, component-scoped `:styles`), reusable style classes (`egaf-defstyle`, `:class`), scoped design variables (`egaf-vars`, `($ :brand "#38bdf8")` / `egaf-var`), OKLCH WCAG AA host-face palette synthesis (`egaf-host-theme-palette`, `'emacs` palette), universal pseudo-states (`:hover`, `:active`, `:focus`, `:focus-visible`, `:disabled`, `:selected`, `:checked`), `:container` width queries, and demand-driven 60 FPS animations (`:transition`, `egaf-transition`, `egaf-spring`, `egaf-animation-timeline`).
- **L3 — Minimal Reactive Core, Path Store, Non-Blocking Async & In-Canvas Multi-Line Editor**: Fine-grained reactive `egaf-ref`, `egaf-computed`, `egaf-watch`, `egaf-batch`, and `egaf-effect-scope` (auto-disposed on component unmount), path-level `egaf-store-create` / `egaf-dispatch`, non-blocking `egaf-process-run` / `egaf-resource`, `egaf-defcomponent` (`egaf-use-signal`, `egaf-use-computed`, `egaf-use-memo`, `egaf-use-viewport`, visibility-paused `egaf-use-poll`), two-way `:bind` (accepting either `egaf-ref` or app state keywords `:bind :query`), declarative `egaf-defapp` / `egaf-app-open` shell (reactive `:palette :theme`, `egaf-cycle-palette`, `:toggle t`, visibility-paused `:poll`), skin-agnostic overlay slot host (`egaf-overlay-set` / `egaf-overlay-clear` + unified `ESC` stack `egaf-dismiss-or-escape`), and GPU-rendered single/multi-line `egaf-editable` / `egaf-textarea` (`C-/` undo, `kill-ring` sync, `C-c '` live Emacs buffer editing, OS IME).
- **L4 — Zero-Style Headless Primitives, Desktop Widget Kit, Spatial Text-Canvas Isomorphism & Deep Emacs Programmability**: Headless behavior engines (`egaf-headless-button`, `egaf-headless-switch`, `egaf-headless-popover`, `egaf-headless-select`, `egaf-headless-dialog`, `egaf-headless-tabs`, `egaf-headless-split`), responsive desktop widgets (`egaf-toolbar` with 1-row/2-row `:breakpoint`, `egaf-scope-bar`, `egaf-statusbar`, zero-shift `egaf-segmented`, `egaf-data-table` with elastic virtualization, built-in `:filter`/`:where`, click-to-sort, `:tree-parent` hierarchy, `:hide-below` responsive columns, and `j/k/g/G/SPC/RET` navigation; component-isolated `egaf-chart`; `egaf-notify`, `egaf-confirm`, `egaf-popup-menu`), **Spatial Text-Canvas Isomorphism (`egaf-dom`)** (maps pure 2D UI text + full unclipped virtual collections 1-to-1 with 60 FPS GPU glyph coordinates, renders Emacs `point` (`egaf-visual-caret`), `C-SPC` / mouse drag `region`, and standard Emacs `overlays` (`isearch`, `lazy-highlight`, `avy` jump badges) directly on the live GPU canvas with zero per-plugin adapters, supports substring & `'egaf-object` `M-w`/`C-y` clipboard, in-GUI live `C-x C-q` `egaf-dom-toggle-edit` visual editing with `C-/` `undo` & `C-c C-c` `egaf-dom-commit`, and pure-Elisp `egaf-dom-apply-edit`), and universal Emacs ecosystem programmability (`:headless t` via `egaf-app-ensure`, `:actions` & `:queries` via `egaf-app-call` / `egaf-app-query`, `egaf-register-action` / `egaf-register-query`, `C-c C-a` `egaf-app-execute-action`, `egaf-define-transient`, `egaf-open-text-view`, `bookmark.el` `egaf-bookmark-jump-handler`, `egaf-command-button`, `egaf-mount-sidebar`, and `egaf-mount-inline`).

## Quick Start

```elisp
(require 'egaf)

;; Open EGAF Studio (5 distinct Web-class worlds + L0-L4 sandbox):
;; M-x egaf-gallery

;; Open adaptive desktop Activity Monitor (~587 SLOC declarative UI):
;; M-x egaf-monitor

;; Scaffold a new responsive EGAF GUI application package in 1 second:
;; M-x egaf-new-app RET egaf-notes RET
```

## Minimal Example: Responsive `egaf-defapp` + Keyword `:bind` + `egaf-data-table`

```elisp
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
         :left (egaf-button "Toast" :size 'xs
                 :on-click (lambda (_e)
                             (egaf-notify app "Ready" :variant 'success)))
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
         :columns '((:key :name :title "Task"     :width (:minmax 120.0 (:fr 1)))
                    (:key :kind :title "Layer"    :width 84.0 :hide-below 540 :mono t)
                    (:key :ms   :title "Time"     :width 96.0 :align right :format "%.1f ms")))))))
```
