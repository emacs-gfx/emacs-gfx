# Building GUI Applications with EGAF

This guide covers the complete architecture, API idioms, responsive layout rules, and real-GUI verification workflow for building declarative GPU-accelerated applications in GNU Emacs 29.1+ with **EGAF** (`packages/egaf`) over **EGFX** (`packages/egfx`).

Read this document once before scaffolding or modifying an EGAF application. Every signature and pattern below reflects the live public API in `packages/egaf/egaf.el` and the canonical reference application `apps/egaf-monitor/` (~587 SLOC of declarative GUI code).

---

## 1. Four-Layer Architecture & Responsibility Boundaries

Keep each layer strictly focused so framework core stays minimal and applications remain concise:

| Layer | Location | Responsibility | What Must NOT Live Here |
| --- | --- | --- | --- |
| **L0 GPU Engine** | `packages/egfx` | Native Metal / D3D11 / Vulkan 2D SDF scene graph (`egfx-scene-apply`), `< 1 ms` OS pipe input wakeup, child-frame occlusion hole-punching, and side-by-side Emacs window `vertical-border` + `5px` `:right-hit-inset` resize passthrough | Application widgets, reactive state, or stylesheets |
| **EGAF Core** | `packages/egaf/lisp/egaf-{signal,store,async,nodejs,db,animation,theme,css*,style,node,component,layout,motion,scene,runtime}.el` | Fine-grained reactive graph (`egaf-ref`, `egaf-computed`, `egaf-store`), dual-runtime SQLite WAL persistence & sync watermarks (`egaf-db-open`, `egaf-db-query`, `egaf-db-get-watermark`, `egaf-db-put-watermark`), non-blocking async & keep-alive NDJSON workers (`egaf-process-run`, `egaf-worker-create`, `egaf-worker-call`, `egaf-encode-cursor`), OKLCH host-theme synthesis, CJK×Latin `:typography` axis, ECSS cascade, 2D Flex/Track-Grid/Virtual-Scroll layout, in-canvas `egaf-editable`, `egaf-defcomponent`, `egaf-defapp` (`:persist`), and skin-agnostic overlay slots (`egaf-overlay-set` / `egaf-overlay-clear`) | Hardcoded styled widget markup (toasts, modals, menus, toolbars) or app-specific business logic |
| **Modular `egaf-ui-*` Suite & Headless Primitives** | `packages/egaf/lisp/egaf-{headless,ui*,emacs}.el` | Zero-style behavioral engines (`egaf-headless-*`), reusable styled UI components (`egaf-ui-toolbar`, `egaf-ui-segmented`, `egaf-ui-search-bar`, `egaf-ui-fold-strip`, `egaf-ui-progress-ring`, `egaf-ui-range-slider`, `egaf-ui-swatch-picker`, `egaf-ui-waveform`, `egaf-ui-timeline`, `egaf-ui-appearance-button`, `egaf-ui-theme-button`, `egaf-ui-typography-button`, `egaf-ui-appearance-settings-section`, `egaf-ui-preferences-open`, `egaf-ui-data-table`, `egaf-ui-chart`, `egaf-ui-notify`, `egaf-ui-confirm`, `egaf-ui-popup-menu`), and Emacs bridges (`egaf-ui-command-button`, `egaf-ui-define-transient`, `egaf-mount-sidebar`, `egaf-mount-inline`) built exclusively on Core APIs | App-specific data probes or single-app layouts |
| **Application** | `apps/<app>/` | Thin `<app>.el` entry (`defcustom`s + `egaf-defapp` + public API Commentary), `lisp/<app>-probe.el` (or `-model.el`) for data/async I/O, and `lisp/<app>-ui.el` for pure declarative views | Reinventing generic table filter/sort/tree state, synchronous `call-process` inside timers, or requiring internal `egaf--*` / `egfx--*` symbols |

**Public API rule**: Applications and tests must only `(require 'egaf)` (and `(require 'egfx)` when testing canvas resize in ERT). Never require internal files under `packages/egaf/lisp/` or call private `--` helpers (`scripts/check-api.el` enforces this during `make check`).

---

## 2. Standard Application Package Skeleton

### One-Command Scaffolding (`M-x egaf-new-app`)

Scaffold a complete, zero-warning, `check-api.el`-compliant package directly from Emacs or batch CLI (defaults to the monorepo `apps/` folder):

```elisp
;; Interactive inside Emacs:
;; M-x egaf-new-app RET egaf-notes RET

;; Non-interactive (e.g. from an Agent or script):
(egaf-new-app "egaf-notes" "/path/to/emacs-gfx/apps")
```

This generates `apps/egaf-notes/` with `<slug>.el`, `lisp/<slug>-model.el`, `lisp/<slug>-ui.el` (responsive `egaf-ui-toolbar`, `egaf-ui-data-table`, collapsible `egaf-ui-split-pane` inspector, and docked `<slug>-sidebar`), `tests/<slug>-tests.el` (real pointer-click and `500px` split-window resize assertions), `Makefile`, and `README.md` — passing `make -C apps/egaf-notes check` immediately.

### Directory Layout & Monorepo Registration

Create new first-party apps under `apps/<app>/` and register them in `workspace.json`:

```text
apps/egaf-notes/
├── Makefile
├── README.md
├── egaf-notes.el              # Public API Commentary, defcustoms, egaf-defapp commands (~80–150 lines)
├── lisp/
│   ├── egaf-notes-model.el    # Data loading, non-blocking subprocesses, pure domain helpers
│   └── egaf-notes-ui.el       # Pure declarative render functions (zero I/O or timers)
└── tests/
    └── egaf-notes-tests.el    # Headless ERT suite exercising real pointer clicks & narrow resize
```

Add the entry to `workspace.json` under `"packages"`, then run `PATH=/opt/homebrew/bin:$PATH make autoloads`. This regenerates `~/.cache/emacs-gfx/dev-autoloads.el`, making every `;;;###autoload` command immediately available in the user's Emacs without editing personal init files.

### Copy-Paste `Makefile` (Inheriting Shared `mk/package.mk`)

```makefile
EGFX_DIR ?= $(firstword $(wildcard ../../packages/egfx ../egfx ../../egfx))
EGAF_DIR ?= $(firstword $(wildcard ../../packages/egaf ../egaf ../../egaf))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/egaf-notes-model.el lisp/egaf-notes-ui.el egaf-notes.el

-include ../../mk/package.mk

ifndef EGFX_PACKAGE_MK
.DEFAULT_GOAL := check
EMACS ?= emacs
compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)
acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf-notes.el -l tests/egaf-notes-tests.el -f ert-run-tests-batch-and-exit
check: compile acceptance
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
```

### Copy-Paste Minimal App (`<app>.el`)

Every public variable, function, and `egaf-defapp` command must be listed in the `;;; Commentary:` `Public API` block so `scripts/check-api.el` and `scripts/dev-autoloads.py` validate it:

```elisp
;;; egaf-notes.el --- Declarative GPU notes browser -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.1.5") (egaf "0.1.0"))
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Graphical notes workspace built declaratively on `egaf'.
;;
;; Public API
;;
;; Load this package with (require 'egaf-notes).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-notes-default-theme
;; Default appearance (`emacs', `dark', or `light').
;;
;; Variable: egaf-notes-default-font
;; Default CJK x Latin typography preset (`wenkai', `source-sans', `system', etc.).
;;
;; Function: egaf-notes ()
;; Open the graphical notes workspace.
;;;###autoload (autoload 'egaf-notes "egaf-notes" nil t)
;;
;; Function: egaf-notes-sidebar ()
;; Toggle the docked side-window notes strip.
;;;###autoload (autoload 'egaf-notes-sidebar "egaf-notes" nil t)

;;; Code:

(eval-and-compile
  (dolist (f (list (bound-and-true-p byte-compile-current-file)
                   (and load-file-name (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   (locate-library "egaf-notes") buffer-file-name))
    (when-let* ((d (and (stringp f) (expand-file-name "lisp" (file-name-directory f)))))
      (when (file-directory-p d) (add-to-list 'load-path d)))))

(require 'egaf)

(defgroup egaf-notes nil
  "Graphical notes workspace."
  :group 'applications
  :prefix "egaf-notes-")

(defcustom egaf-notes-default-theme 'emacs
  "Default appearance for `egaf-notes' (`emacs', `dark', or `light')."
  :type '(choice (const emacs) (const dark) (const light))
  :group 'egaf-notes)

(defcustom egaf-notes-default-font 'wenkai
  "Default CJK x Latin typography preset for `egaf-notes'."
  :type 'symbol
  :group 'egaf-notes)

(defun egaf-notes--initial-state ()
  "Return initial reactive state plist for `egaf-notes'."
  (list :theme egaf-notes-default-theme
        :font-preset egaf-notes-default-font
        :tab 'all
        :query ""
        :selected-id 1
        :inspector-open nil
        :items '((:id 1 :title "Architecture Notes" :tag "core" :words 840)
                 (:id 2 :title "Split-Window Layout" :tag "ui"   :words 520))))

(defun egaf-notes--render (app st vw _vh)
  "Render responsive `egaf-notes' view for viewport width VW."
  (let ((tab (egaf-get app :tab 'all)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (egaf-ui-toolbar
       :id 'notes-toolbar :breakpoint 760.0
       :left (egaf-ui-button "Inspector" :id 'notes-btn-info :variant 'ghost :size 'xs
                          :icon 'info :active (egaf-get app :inspector-open)
                          :on-click (lambda (_e) (egaf-update app :inspector-open #'not)))
       :center (egaf-ui-segmented '((all "All") (core "Core") (ui "UI"))
                               :bind :tab :id 'notes-tabs :item-width 72.0)
       :right (list (egaf-ui-appearance-button
                     :app app :id 'notes-btn-appearance
                     :compact (< vw 680.0)
                     :on-open-settings (lambda () (egaf-ui-preferences-open app)))
                    (let ((th (egaf-get app :theme 'emacs)))
                      (egaf-ui-button (egaf-theme-label th)
                                      :id 'notes-btn-theme :variant 'ghost :size 'xs
                                      :icon (egaf-theme-icon th st)
                                      :on-click (lambda (_e) (egaf-cycle-palette app))))
                    (egaf-ui-icon-button 'settings :id 'notes-btn-prefs :size 26.0
                                         :variant 'ghost :tooltip "偏好设置 (,)"
                                         :on-click (lambda (_e) (egaf-ui-preferences-open app)))
                    (egaf-ui-search-bar :bind :query :id 'notes-search
                                     :input-id 'notes-search-input
                                     :width (if (< vw 560.0) 128.0 172.0))))
      (egaf-ui-data-table
       :key 'notes-dt :id 'notes-table :scroll-id 'notes-vlist :flex 1.0
       :row-id :id :bind :selected-id
       :filter :query :filter-keys '(:title :tag)
       :where (unless (eq tab 'all)
                (lambda (r) (equal (plist-get r :tag) (symbol-name tab))))
       :sort-by :words
       :rows (egaf-get app :items)
       :columns '((:key :title :title "Title" :width (:minmax 120.0 (:fr 1)))
                  (:key :tag   :title "Tag"   :width 84.0 :hide-below 540 :mono t)
                  (:key :words :title "Words" :width 88.0 :align right :format "%d"))
       :on-activate (lambda (row _id _idx)
                      (egaf-ui-notify app (format "Opened %s" (plist-get row :title))
                                   :variant 'success)))
      (egaf-ui-statusbar
       :left (egaf-text "1-3 Tabs · j/k Select · g Refresh · / Filter · t Theme"
                        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)
       :right (egaf-text (format "%d notes" (length (egaf-get app :items)))
                         :size 11.0 :font "tabular" :ellipsis nil
                         :color (egaf-style-get st :text-secondary))))))

(egaf-defapp egaf-notes
  :doc "Open the graphical notes workspace."
  :buffer "*egaf-notes*"
  :palette :theme
  :typography :font-preset
  :state #'egaf-notes--initial-state
  :render #'egaf-notes--render
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'all)))
        (cons "2" (lambda (a) (egaf-set a :tab 'core)))
        (cons "3" (lambda (a) (egaf-set a :tab 'ui)))
        (cons "i" (lambda (a) (egaf-update a :inspector-open #'not)))
        (cons "/" (lambda (a) (egaf-focus a 'notes-search-input)))
        (cons "t" #'egaf-cycle-palette)
        (cons "F" #'egaf-cycle-typography)
        (cons "," #'egaf-ui-preferences-open)))

(egaf-defapp egaf-notes-sidebar
  :doc "Toggle the docked side-window notes strip."
  :buffer "*egaf-notes-sidebar*"
  :side 'right :side-width 36 :toggle t
  :palette :theme
  :typography :font-preset
  :state #'egaf-notes--initial-state
  :render #'egaf-notes--render)

(provide 'egaf-notes)
;;; egaf-notes.el ends here
```

---

## 3. Declarative Application Shell (`egaf-defapp` & `egaf-app-open`)

Always define top-level commands with `egaf-defapp` (note: **no `()` argument list** after `NAME` — write `(egaf-defapp my-app :doc ... :render ...)`). `egaf-defapp` wraps `egaf-app-open` and returns the mounted buffer (or `nil` when `:toggle t` closes an already-open buffer).

### Supported Shell Keywords

| Keyword | Type | Description |
| --- | --- | --- |
| `:doc` | string | Interactive command docstring (`egaf-defapp` only) |
| `:name` | symbol | Application registry identifier (populated automatically by `egaf-defapp`) |
| `:buffer` | string | Buffer name (defaults to `"*<name>*"`) |
| `:render` | `(lambda (app style vw vh) -> egaf-node)` | **Required.** Pure view renderer receiving the `egaf-app`, resolved token plist `style`, and live logical viewport `vw` × `vh` in pixels |
| `:state` | plist or `(lambda () plist)` | Initial reactive key-value state; each key becomes an independent `egaf-ref` |
| `:store` | `egaf-store` | Optional structured path-reactive store created with `egaf-store-create` |
| `:palette` | `'dark` \| `'light` \| `'emacs` \| plist \| `:state-key` \| signal | Color palette. Passing a state keyword such as `:palette :theme` automatically watches `(egaf-get app :theme)` and live-repaints the GPU scene and buffer background whenever `:theme` changes |
| `:aesthetic` | `'modern` \| `'editorial` \| `'brutalist` \| `'terminal` \| symbol | Structural token preset (radii, borders, shadows, typography, density) |
| `:typography` | `'wenkai` \| `'source-sans` \| `'source-serif` \| `'sarasa` \| `'emacs` \| `'system` \| string \| plist \| `:state-key` \| signal | First-class CJK × Latin typography axis (`egaf-typography-presets`, plus `egaf-typography-pair` custom Latin × CJK combinator with `@scale` optical sizing). Resolves `:font-sans`, tabular-aware `:font-num`, and `:font-mono` independently of `:palette`, so switching color themes never wipes the user's chosen font stack |
| `:style-overrides` | plist | Per-app token overrides merged on top of `palette × aesthetic × typography` |
| `:styles` | `egaf-stylesheet` or rule list | Optional ECSS selector stylesheet cascaded across the rendered node tree |
| `:keymap` | keymap or symbol | User-customizable Emacs sparse keymap composed above action `:keys`, `:shortcuts`, and `egaf-mode-map` |
| `:actions` | list or thunk | Declarative programmable actions `((:id (lambda (app &rest args) ...) :doc DOC :keys KEYS) ...)` callable from Elisp via `egaf-app-call` and `C-c C-a` (`egaf-app-execute-action`) |
| `:queries` | list or thunk | Declarative pure-data queries `((:id (lambda (app &rest args) ...) :doc DOC) ...)` callable from Elisp via `egaf-app-query` |
| `:bookmark-make` / `:bookmark-jump` | functions | Native Emacs `bookmark.el` (`C-x r m` / `C-x r b`) record constructor `(lambda (app) (cons TITLE ALIST))` and state restorer `(lambda (app alist) ...)` |
| `:shortcuts` | alist `(("k" . (lambda (app) ...)) ...)` | Buffer-local single-key or chord bindings composed over `egaf-mode-map` |
| `:poll` | fn or `(:interval SEC :key KEY :immediate BOOL :background BOOL :fn FN)` | Periodic poller. Pauses when hidden unless `:background t` or running `:headless t`, and skips overlapping ticks |
| `:persist` | `(:key1 :key2 ...)` or `(:keys (...) :file PATH)` | Declaratively hydrates and atomically (`0600`) persists selected reactive `:state` keys across restarts (skipped automatically in `noninteractive` / `'mock` tests unless an explicit `:file` is provided) |
| `:side` / `:side-width` | `'left` \| `'right` + columns int | Mounts inside `display-buffer-in-side-window` with `no-delete-other-windows` |
| `:toggle` | boolean | When `t`, invoking the command while already open kills the buffer cleanly |
| `:headless` | boolean | Starts reactive state, `:actions`, `:queries`, `:on-mount`, and `:poll` silently with zero window or GPU canvas; promotes seamlessly in place when the GUI opens |
| `:node` | string or `nil` | Execution target node (`nil`, `"local"`, or connected remote Mesh host) routed automatically by `egaf-process-run` and switchable live via `egaf-set-app-node` |
| `:sync-keys` | list of keywords | Reactive `:state` keys synchronized across connected Mesh devices via `egaf-state-sync-function` |
| `:on-mount` | `(lambda (app) ...)` | Runs once right after initial mount |
| `:on-unmount` | `(lambda (app) ...)` | Runs automatically on `kill-buffer` or `egaf-unmount` (cancel subprocesses here) |
| `:on-escape` | `(lambda (app) ...)` | Fallback `ESC` handler invoked after popups, modals, and focused inputs are clear |
| `:width` / `:height` | number | Default logical dimensions used under `'mock` headless tests (default `1080 × 720`) |
| `:backend` | `'native-gpu` \| `'mock` \| nil | Optional backend override (`'mock` runs headless ERT tests without a GUI display) |

### Built-in `egaf-mode-map` Keys & Four-State Interaction (`egaf-interaction-state`)

Every `egaf-mode` buffer partitions keyboard and pointer ownership cleanly across four mutually exclusive interaction states (`navigation`, `text`, `input`, and `dom-edit`), determined directly by visible cursor state on the 60 FPS GPU canvas:
- **Four-state cursor & key ownership (`egaf-visual-caret` default `'auto`)**:
  - `navigation` (default, no text caret): 100% app `:shortcuts`, `:actions`, `j` / `k` table selection, `TAB` control cycling, and `RET` activation.
  - `text` (pane-locked `2px` GPU text caret): entered by clicking pure non-interactive text, dragging across any text, starting search/mark (`C-s`, `C-SPC`), or pressing `C-c v` (`egaf-dom-toggle-caret`). Gives 100% keyboard priority to Emacs read-only motion and selection (`<left>` / `<right>` / `<up>` / `<down>`, `C-b` / `C-f` / `C-p` / `C-n`, `M-b` / `M-f`, `C-a` / `C-e`, `M-<` / `M->`, `SPC` / `DEL`, `0..9` `digit-argument`, `C-x h`, `C-SPC`, `S-<arrow>`, `M-w`) locked strictly inside the active pane (`egaf-dom-pane-at`) so selection and motion never bleed across sidebars or toolbars. Clicking blank space/controls or pressing `ESC` / `C-g` (after clearing any active region) exits back to `navigation`.
  - `input` (`egaf-editable` focus) & `dom-edit` (`C-x C-q` `egaf-edit-mode`): 100% native text entry, IME, and editing chords without triggering single-key `:shortcuts`.
- `j` / `k`: `egaf-dom-next-line` / `egaf-dom-prev-line` (steps rows/lines in `navigation` without popping up a text caret; initial `j` enters row 0 of the primary selectable table).
- `C-v` / `<next>` & `M-v` / `<prior>`: `egaf-dom-scroll-up` / `egaf-dom-scroll-down` (`<remap> <scroll-up-command>` / `<remap> <scroll-down-command>`).
- `C-l`: `egaf-dom-recenter` (`<remap> <recenter-top-bottom>` — cycles center / top / bottom on the enclosing GPU scroll container).
- `C-c v`: `egaf-dom-toggle-caret` (toggles read-only pane-locked `text` cursor state on the active content pane).
- `TAB` / `<backtab>`: `egaf-dom-next-action` / `egaf-dom-prev-action` (jumps across interactive controls, inputs, and rows; switches to `egaf-focus-next` automatically inside active modal `:focus-trap` dialogs).
- `RET`: `egaf-dom-activate-at-point` (activates the control or row at point, or focuses an `egaf-editable` input when point sits on its text or placeholder; submits single-line `egaf-editable` when focused).
- `<escape>` / `C-g`: `egaf-dismiss-or-escape` — unified stack closing `:popup` → `:confirm`/`:modal` → focused `egaf-editable` → active `region` → `text` caret → `egaf-portal` → `:tooltip` → `:on-escape`.
- `q`: runs `egaf-dismiss-or-escape` first so open drawers/overlays close one layer at a time, then calls `quit-window` when nothing remains open; `Q`: `kill-current-buffer`.
- `M-w` / `C-y` / `C-x C-q`: `egaf-dom-copy` / `egaf-dom-yank` / `egaf-dom-toggle-edit` (also bound via `<remap>` for `kill-ring-save`, `yank`, and `read-only-mode`).
- `C-c C-j` / `C-c C-a`: `egaf-dom-goto-collection` / `egaf-app-execute-action` (annotated `completing-read` command palette over all app & user-registered actions).
- `C-x r m` / `C-x r b`: native Emacs `bookmark-set` / `bookmark-jump` via `egaf-bookmark-jump-handler`.
- `<f12>`: `egaf-toggle-inspector`; `g`: `egaf-refresh`.

**Shortcut hygiene rule (enforced by `scripts/check-egaf-docs.el`)**: Never bind native Emacs cursor/scroll/quit keys (`<left>`, `<right>`, `<up>`, `<down>`, `C-b/f/p/n/a/e`, `<home>`, `<end>`, `M-</>`, `C-v/M-v`, `C-l`, `q`) in `:shortcuts`. Put custom drawer/overlay dismissal in `:on-escape` (returning non-nil when dismissed, `nil` when nothing was open) so `q` and `ESC` compose cleanly, and choose non-conflicting keys such as `[` / `]` or `u` for app-specific actions.

**Mode-line preservation rule (enforced by `scripts/check-egaf-docs.el`)**: Every EGAF application buffer and window must preserve Emacs's native `mode-line` (never set `mode-line-format` to `nil` or window parameter `'mode-line-format` to `'none` on app workspaces; only transient fullscreen views or floating child-frame popups hide their `mode-line`).

---

## 4. Reactive State, Two-Way `:bind`, & Non-Blocking Subprocesses

### App State & Keyword `:bind`

Each key in `:state` is backed by its own `egaf-ref`, so reading `(egaf-get app :tab)` subscribes only to `:tab`:

- `(egaf-get app :key &optional default)` — reactive read.
- `(egaf-set app :key value)` — reactive write (schedules a single coalesced frame commit).
- `(egaf-update app :key fn)` — functional update (e.g. `(egaf-update app :paused #'not)`).
- `(egaf-bind app :key)` — returns the underlying `egaf-ref` cell.
- `(egaf-batch BODY...)` — coalesces multiple `egaf-set` / `egaf-sig-set` / `egaf-store-set` mutations into one layout & GPU flush.
- `(egaf-untracked BODY...)` — reads state inside event handlers or `:on-unmount` without recording reactive dependencies.

**Two-way `:bind` shorthand**: Every interactive widget (`egaf-ui-segmented`, `egaf-ui-search-bar`, `egaf-ui-input`, `egaf-ui-textarea`, `egaf-ui-toggle`, `egaf-ui-checkbox`, `egaf-ui-slider`, `egaf-ui-dropdown`, `egaf-ui-data-table`) accepts **either** an `egaf-ref` **or** an app state keyword directly (`:bind :query`, `:bind :tab`, `:bind :selected-pid`). You never need manual `:value` + `:on-change (lambda (v) (egaf-set app :key v))` boilerplate unless running an extra side effect (such as resetting scroll position).

### Path-Level Store (`egaf-store`) for Large Nested Models

When an application manages deep domain state shared across actions:

```elisp
(defvar my-store (egaf-store-create '(:filters (:status open) :tasks nil)))
(egaf-store-get my-store :filters :status)            ;; subscribes only to (:filters :status)
(egaf-store-set my-store '(:filters :status) 'done)
(egaf-store-patch my-store '(:filters :status) 'all :tasks '((:id 1 :title "Ship")))
(egaf-store-select my-store '(:tasks) #'length)       ;; memoized egaf-computed
```

### Non-Blocking Async Subprocesses (`egaf-process-run`)

**Never call synchronous `call-process` or `shell-command-to-string` inside `:render` or periodic `:poll` timers** — doing so stalls Emacs typing and cursor motion on every tick. Use `egaf-process-run` combined with a 2-arg async `:poll` function `(lambda (app done) ...)`:

```elisp
;; Inside lisp/<app>-probe.el:
(cl-defstruct my-tracker job)

(defun my-app--parse (stdout)
  "Parse raw CLI STDOUT lines."
  (split-string (or stdout "") "\n" t))

(defun my-app--poll-async (tracker done)
  "Collect CLI output asynchronously and invoke DONE with parsed snapshot."
  (when (egaf-process-live-p (my-tracker-job tracker))
    (egaf-process-cancel (my-tracker-job tracker)))
  (setf (my-tracker-job tracker)
        (egaf-process-run
         '("ps" "-axo" "pid=,pcpu=,rss=,comm=")
         :timeout 4.0
         :output 'string   ;; or 'json for automatic JSON parsing
         :callback
         (lambda (res)
           (setf (my-tracker-job tracker) nil)
           (when (and (eq (plist-get res :status) 'exit)
                      (= (or (plist-get res :exit) -1) 0))
             (funcall done (my-app--parse (plist-get res :output))))))))
```

Always cancel any in-flight job inside `:on-unmount` via `egaf-process-cancel`. For one-shot async fetches with reactive `idle`/`pending`/`ready`/`error` states inside components, use `egaf-resource` (`egaf-resource-status`, `egaf-resource-value`, `egaf-resource-load`).

---

## 5. Layout Engine & Mandatory Responsive Split-Window Design

Emacs users rarely run GUI apps exclusively in maximized frames — they split windows side-by-side (`C-x 3`, `~480–860px` wide) or dock sidebars (`~320px` wide) beside code buffers. **Every EGAF application must adapt cleanly across narrow, medium, and wide viewports with zero overlapping text or controls.**

### Core Layout Primitives & Dimension Syntax

- **Containers**:
  - `egaf-vstack` / `egaf-hstack`: Flexbox column / row (`:gap`, `:padding`, `:margin`, `:align 'start|'center|'end|'stretch`, `:justify 'start|'center|'end|'between|'around|'evenly`, `:wrap t`, `:flex`, `:flex-shrink`, `:overflow 'hidden`).
  - `egaf-grid`: 2D CSS Track & Bento Grid (`:cols`, `:gap`, plus child placement `:col`, `:row`, `:col-span`, `:row-span`).
  - `egaf-zstack`: Layered stack (`:position 'absolute`, `:left`/`:right`/`:top`/`:bottom`, `:z`).
  - `egaf-scroll`: 1D/2D GPU-clipped scroll viewport (`:scroll-id`, `:overflow-x`, `:overflow-y`, `:overscroll 'contain|'none|'auto`, `:show-scrollbar t`, `:ensure-visible` + `:ensure-margin` for single-frame keyboard selection auto-scrolling without fighting trackpad wheel input, `:position 'sticky :top 0.0` headers, and layout-time elastic `:virtual-items` + `:item-height` + `:render-item`). Wheel and trackpad input routes strictly along the pointer's ancestor hit chain (with trackpad gesture/momentum latching and automatic portal/modal containment) and never jumps to unrelated sibling scroll panes.
  - `egaf-portal`: Top-level overlay escaping parent clip rects (`:anchor`, `:placement 'center|'bottom-start|...`, `:backdrop`, `:focus-trap t`, `:on-dismiss`).
- **Leaves**: `egaf-text` (`:size`, `:weight`, `:color`, `:font`, `:align`, `:valign`, `:wrap`, `:max-lines`, `:ellipsis t`, `:padding`), `egaf-rich-text` (flowing multi-span inline text, pills, and clickable links), `egaf-editable`, `egaf-vector` (`:view-box '(0 0 W H)` or `:view-box 'pixel` + `:render (lambda (w h) cmds)`), `egaf-image` (accepts both local file paths and remote `http://`/`https://` URLs with automatic non-blocking disk caching via `egaf-image-resolve-url` and coalesced GPU recommit), `egaf-icon`, `egaf-shape`, `egaf-divider`, `egaf-spacer`.
- **Dimensions**: numbers (`px`), `'fill` (100% of available axis), `'auto` (hug content), `'(:pct 0.5)`, `'(:vw 50)`, `'(:vh 50)`, `'(:calc - (:vw 100) 240)`, plus `:min-width`, `:max-width`, `:min-height`, `:max-height`, `:aspect-ratio`.
- **Grid Tracks (`:cols`)**: fixed px (`220.0`), fractional (`'(:fr 1)`, `'(:fr 2)`), content-hugging (`'auto`), or bounded (`'(:minmax 120.0 (:fr 1))`).

### Five Mandatory Split-Window Responsive Rules

1. **Read live viewport width `vw`**: Root `:render` receives `(app style vw vh)`; nested `egaf-defcomponent`s read `(let ((vw (car (egaf-use-viewport)))) ...)`.
2. **Set `egaf-ui-toolbar` `:breakpoint` to match actual control width**: Above `:breakpoint`, `egaf-ui-toolbar` uses a `((:fr 1) auto (:fr 1))` 3-column grid keeping `:center` dead-center with `0.0px` shift; below `:breakpoint`, it wraps automatically into a clean 2-row compact header (centered tabs on row 1, left/right actions on row 2). Use `:breakpoint 760.0` for 2–3 center tabs, or `:breakpoint 920.0` when combining 5 center tabs with multiple right-hand status buttons and a search bar.
3. **Prioritize table columns with `:hide-below PX` and proportional `:fr` weights**: On `egaf-ui-data-table`, annotate secondary columns with progressive `:hide-below` thresholds (e.g. `:hide-below 860` for `PPID`, `:hide-below 760` for `User`, `:hide-below 660` for `State`). When the primary label column is short (e.g. 4-char stock names or tickers) alongside many numeric columns, give **every** data column proportional `(:minmax MIN (:fr WEIGHT))` tracks rather than putting `(:fr 1)` on `:name` alone — preventing wide monitors from dumping hundreds of blank pixels right after `:name`.
4. **Adapt multi-pane splits and bottom telemetry docks by `vw`**:
   - Flip `egaf-ui-split-pane` from horizontal to vertical below `~720px`: `:orientation (if (< vw 720.0) 'vertical 'horizontal)`.
   - Collapse 3-column bottom docks (`'(232 (:fr 1) 248)`) to 2 columns (`'(206 (:fr 1))` below `820px`) and to 1 full-width chart (`'((:fr 1))` below `560px`).
5. **Protect atomic controls from crushing**: `egaf-ui-button`, `egaf-ui-icon-button`, and `egaf-ui-segmented` set `:flex-shrink 0.0` automatically; add `:flex-shrink 0.0` to custom status readouts that must not compress and `:overflow 'hidden` to bounded flex rows. Note that `egfx` automatically preserves Emacs's `1px` `vertical-border` and `5px` mouse drag-resize hit zone on windows with a right-hand neighbor — never override canvas anchor margins to cover window dividers.

---

## 6. Official Desktop Widget Kit & Component Isolation

### High-Density `egaf-ui-data-table`

`egaf-ui-data-table` handles 10,000+ rows at 60 FPS via layout-time elastic virtualization (laying out only the ~25 visible rows inside a `:flex 1.0` container) and absorbs filtering, sorting, tree hierarchy, column resize, and keyboard navigation inside the widget:

```elisp
(egaf-ui-data-table
 :key 'proc-dt :id 'mon-proc-table :scroll-id 'mon-proc-vlist
 :flex 1.0
 :row-id :pid                   ;; keyword plist key or (lambda (row) id)
 :tree-parent :ppid             ;; optional parent-id key enabling DFS tree + collapse!
 :bind :selected-pid            ;; two-way binds selected row ID to app state
 :filter :query                 ;; state keyword, egaf-ref, string, or predicate fn
 :filter-keys '(:name :user :pid)
 :where (when mine-only-p       ;; optional pre-filter predicate composable with :filter
          (lambda (r) (equal (plist-get r :user) current-user)))
 :sort-by 'cpu                  ;; initial default sort column (:sort-key or :key)
 :sort-asc nil                  ;; nil = descending default, t = ascending
 :rows process-plists
 :on-select (lambda (row id idx) ...)
 :on-activate (lambda (row id idx) ...)       ;; RET or double-click
 :on-context-menu (lambda (ev row id idx)     ;; right-click -> egaf-ui-popup-menu
                    (egaf-ui-popup-menu app ev ...))
 :columns
 `((:key :name :sort-key name :title "Process Name"
    :width (:minmax 120.0 (:fr 1)) :tree ,(eq view 'tree) :header-id mon-sort-name)
   (:key :cpu :sort-key cpu :title "% CPU" :width 80.0 :align right
    :format "%.1f"              ;; printf format string OR (lambda (val row) str)
    :color ,(lambda (v _r s) (when (>= (or v 0.0) 50.0) (egaf-style-get s :danger))))
   (:key :mem-mb :sort-key mem :title "Memory" :width 98.0 :align right :format "%.1f MB")
   (:key :rx-str :sort-value :rx-bytes :title "Received" :width 104.0 :align right)
   (:key :user :title "User" :width 106.0 :hide-below 760)
   (:key :pct :title "Usage" :width 140.0
    :render ,(lambda (v _row _sel s)
               (egaf-box :padding '(8 8)
                 (egaf-ui-progress (/ (or v 0.0) 100.0) :height 6.0 :style s))))))
```

Built-in `egaf-ui-data-table` behaviors:
- Clicking any sortable column header toggles ascending/descending sort internally (right-aligned numeric columns default to descending `▼` on first click; left-aligned text columns default to ascending `▲`). Pass `:sort-value :raw-numeric-key` when `:key` holds a pre-formatted display string.
- Dragging the right border of numeric-width column headers resizes columns live (`:resizable t` by default).
- When `:tree-parent` and a `:tree t` column are active (and `:filter` query is empty), rows automatically indent by depth with clickable `▾`/`▸` chevrons and `SPC` keyboard expand/collapse.
- `j` / `k` / `<down>` / `<up>` / `RET` work immediately on the primary visible table without requiring an initial mouse click inside the table body (`SPC` is bound by the table only when tree mode is active, so top-level `SPC` shortcuts continue to work in flat tables).

### Component-Isolated High-Frequency Widgets (`egaf-ui-chart` & `egaf-defcomponent`)

Wrap any widget with high-frequency local pointer interaction (hover scrubbing, local popover state, animation ticks) in `egaf-defcomponent` using `egaf-use-signal`. Mutating a component-local signal marks **only that component instance dirty**, leaving sibling 700-row tables untouched (`egaf-ui-chart` uses this out of the box):

```elisp
(defun my-app--cpu-chart (st cpu-history)
  "Render isolated 60s CPU chart from CPU-HISTORY using style ST."
  (egaf-ui-chart
   :key 'chart-cpu :id 'mon-graph-cpu
   :height 148.0
   :title "CPU Load (60s)"
   :right-label "18.4% · Load 3.12"
   :y-max 100.0                           ;; fixed number or 'auto (1.15x peak)
   :format-y (lambda (v) (format "%.1f%%" v))
   :series `((:label "CPU" :values ,cpu-history :color ,(egaf-style-get st :accent)))))
```

Available hooks inside `egaf-defcomponent`:
- State & memoization: `(egaf-use-signal :slot init)`, `(egaf-use-state :slot init)`, `(egaf-use-computed :slot fn)`, `(egaf-use-memo :slot deps fn)`.
- Context: `(egaf-use-app)`, `(egaf-use-style)`, `(egaf-use-viewport)` -> `(VW . VH)`, `(egaf-use-vars)`, `(egaf-use-context :key default)`, `(egaf-slot :name scope fallback)`.
- Lifecycle (all auto-cleaned on component unmount): `(egaf-use-effect :slot deps (lambda () ... cleanup-fn))`, `(egaf-use-unmount :slot fn)`, `(egaf-use-poll :slot sec loader-fn)`, `(egaf-use-timer :slot sec repeat-p fn)`, `(egaf-use-subscribe :slot 'some-hook fn)`, `(egaf-use-process :slot cmd-list :on-line fn)`, `(egaf-use-buffer :slot buf :debounce 0.15)` (defaults to `egaf-buffer-sync-debounce`; pass `:debounce 0` for immediate sync).

### Shell Controls, Inputs & Imperative Overlays

- **Navigation, Media & Drawer Kit**:
  - `egaf-ui-sidebar-nav`: responsive left navigation rail (`:brand`, `:groups`, `:bind`, `:width`, `:compact-below 760.0` auto-collapsing to a `60px` icon rail, gradient `:active-bg`, icon & rounded thumbnail items).
  - `egaf-ui-tabs`: horizontal underline (`'underline`) or pill (`'pill`) tab bar with `:bind`, optional counts, and custom `:accent`.
  - `egaf-ui-section-header`: bold section title with optional clickable chevron (`:on-click`), `:subtitle`, and `:right` slot.
  - `egaf-ui-media-card`: poster / album / playlist cover card in `'below` (square cover + 2-line title) or `'overlay` (tall tinted footer band + `:body-overlay`) mode with remote URL cover art, badges, and stop-propagated `:on-play` badge.
  - `egaf-ui-avatar`: circular or rounded-square cover / profile disc with fallback initials or icon and optional ring border.
  - `egaf-ui-drawer`: flush `'right` / `'left` / `'bottom` slide-over portal drawer with backdrop scrim and `ESC` dismissal.
- **Zero-shift tabs**: `(egaf-ui-segmented '((cpu "CPU") (mem "Memory" 12)) :bind :tab :id 'main-tabs :item-width 74.0)` — always supply fixed `:item-width` on top-level view switchers so active font-weight changes cause `0.0px` layout shift (auto-compresses gracefully on ultra-narrow viewports).
- **In-canvas inputs**: `egaf-ui-search-bar` (`:bind :query`, `:input-id 'my-search` so `(egaf-focus app 'my-search)` focuses it on `"/"`), `egaf-ui-input`, and multi-line `egaf-ui-textarea` (supports mouse drag selection, `C-a`/`C-e`/`C-k`, `C-/` undo, `M-w`/`C-y` `kill-ring` sync, OS IME, and `C-c '` to edit in a native Emacs buffer).
- **Controls**: `egaf-ui-button` (`:variant 'secondary|'primary|'cta|'ghost|'danger|'accent-soft`, `:size 'xs|'sm|'md|'lg`, `:radius`, `:icon`, `:dot t`, `:active`, `:disabled`, `:tooltip`), `egaf-ui-icon-button` (`:color`, `:hover-bg`, `:active-bg`, `:radius`, `:active-border` for dark/media surfaces), `egaf-ui-toggle`, `egaf-ui-checkbox`, `egaf-ui-slider` (`:bind`, `:track-height`, `:thumb-size`, `:fill-color`, `:on-commit` for seek-on-release), `egaf-ui-range-slider` (dual-handle `(START . END)` trim/range slider with optional `:playhead`), `egaf-ui-swatch-picker` (solid & gradient swatch grid), `egaf-ui-timeline` (multi-track zoomed NLE timeline with isolated hover scrubbing), `egaf-ui-dropdown`, `egaf-ui-progress`, `egaf-ui-kv-list`, `egaf-ui-split-pane`, `egaf-ui-empty-state`.
- **Table chrome**: `egaf-ui-data-table` also accepts `:bg 'transparent`, `:header-bg 'transparent`, and `:row-radius 8.0` for canvas-blended consumer lists (tracks, playlists, mail).
- **Imperative overlays (stably z-sorted portals with unified `ESC` dismissal)**:
  - `(egaf-ui-notify app "Saved" :variant 'success :duration 2.4 :placement 'top-center)` (`'bottom-right`, `'top-center`, `'top-right`, `'bottom-center`, `:bottom-offset`; renders at `:z 300` above modals/overlays)
  - `(egaf-ui-confirm app :title "Quit process?" :subtitle "..." :confirm-label "Quit" :danger t :extra-buttons '(("Force Quit" fn)) :on-confirm fn)` (`:z 250`)
  - `(egaf-ui-popup-menu app pointer-ev '(("Inspect" fn :icon info :shortcut "i") separator ("Delete" fn :icon close :danger t)))` (`:z 270`, floats above fullscreen portals `:z 180`, drawers `:z 220`, and modals `:z 240`)
  - `(egaf-ui-omnibox-open :name 'my-omnibox :host-app app :items seed-rows :query-fn search-fn :render-item row-fn :on-select pick-fn)` — pooled centered GPU quick-picker (`egaf-popup-open` with `:scrim-app app`, `<up>`/`<down>`/`C-p`/`C-n`/`C-v`/`M-v` `:ensure-visible` scroll tracking, and automatic outside-click dismissal across both native Emacs windows and GPU canvases via `egaf-popup-dismiss-outside`).
  - `egaf-ui-settings-section`, `egaf-ui-settings-row`, `egaf-ui-appearance-settings-section`, & `egaf-ui-preferences-open` — grouped desktop preferences cards, adaptive horizontal (`>= 560px`) / stacked (`< 560px`) preference rows, drop-in theme + live-font + custom Latin × CJK combinator + zoom scale appearance section, and centered `,` preferences dialog for utility apps (while multi-view apps provide a dedicated `settings` view alongside `egaf-ui-appearance-button` / `egaf-ui-theme-button` using `"原生"` / `"浅色"` / `"深色"` labels and state-reflective `'contrast` / `'sun` / `'moon` icons).
  - Custom app-specific overlays can mount directly into core slots via `(egaf-overlay-set app :my-slot (lambda (style vw vh) (egaf-portal ...)) :on-dismiss fn)` and `(egaf-overlay-clear app :my-slot)`.
- **Custom visual skins**: When building an app whose visual language intentionally diverges from standard desktop chrome, compose `egaf-headless-button`, `egaf-headless-switch`, `egaf-headless-popover`, `egaf-headless-select`, `egaf-headless-dialog`, `egaf-headless-tabs`, and `egaf-headless-split` with ECSS `egaf-stylesheet` rules (`M-x egaf-gallery` demonstrates 5 distinct visual worlds).

---

## 7. Styling, Host Emacs Theme Fusion & Desktop Visual Restraint

### Palettes, Aesthetics & Host Theme Sync

- **Always default to `'emacs` (pure OKLCH single-hue host theme)**: Every EGAF/EGFX application MUST open matching the user's active Emacs theme by default (`egaf-default-palette` defaults to `'emacs`, and `<app>-default-theme` MUST default to `'emacs`, never hardcoded `'dark` or `'light`). Pass `:palette :theme` with `:theme` initialized to `'emacs`, and optionally bind `"t"` (or a toolbar button) to `#'egaf-cycle-palette` (`emacs` -> `dark` -> `light` -> `emacs`).
- When `:palette` resolves to `'emacs`, `egaf-host-theme-palette` locks the OKLCH hue `H0` and proportional chroma `C0` of `default :background` to derive every surface step (`:surface`, `:surface-chrome`, `:surface-2`, `:surface-elevated`, `:input-bg`, `:track`, and borders) with zero color-cast clash, while aligning `:cta-bg` to the host theme's WCAG AA `:accent` and re-syncing automatically on `enable-theme-functions` and `disable-theme-functions` (`M-x load-theme` / `M-x disable-theme`). Never hardcode dark/light hexes (e.g. `#181822` or `#ffffff`) on toolbars, player bars, sliders, or primary pills when `:palette` is `'emacs` — read semantic tokens below.
- Semantic style tokens read via `(egaf-style-get st :key)`:
  - Surfaces: `:bg`, `:bg-subtle`, `:surface`, `:surface-chrome`, `:surface-2`, `:surface-hover`, `:surface-active`, `:surface-elevated`, `:input-bg`, `:track`, `:scrim`.
  - Borders: `:border`, `:border-chrome`, `:border-subtle`, `:border-strong`, `:border-focus`.
  - Text: `:text`, `:text-secondary`, `:text-muted`, `:text-subtle`, `:text-inverse`.
  - Accents & status: `:accent`, `:accent-soft`, `:accent-border`, `:accent-text`, `:cta-bg`, `:cta-hover`, `:cta-active`, `:cta-text`, `:success`, `:warning`, `:danger`.
  - Typography & metrics: `:font-sans`, `:font-num`, `:font-mono`, `:radius-control`, `:radius-card`.

### Unified Appearance, CJK × Latin Typography & Two-Tier Preferences (Mandatory)

Every EGAF application shares one cohesive appearance, typography, and preferences standard (enforced mechanically by `scripts/check-egaf-docs.el`):

1. **Orthogonal `:palette` & `:typography` axes**: Wire both `:palette :theme` (default `'emacs`) and `:typography :font-preset` on every `egaf-defapp` (including `-sidebar` companions) and persist `:theme` and `:font-preset` via `:persist`. Switching themes (`t` / `egaf-cycle-palette`) must never reset the user's chosen typography (`F` / `egaf-cycle-typography`).
2. **Terminology & state-reflective vector icons**:
   - Label `'emacs` theme `"原生"` (short) / `"原生（跟随 Emacs）"` (long) via `egaf-theme-label` — never `"宿主"`.
   - Render theme state via `egaf-theme-icon` (`'contrast` half-lit circle for `'emacs`, `'sun` for light palettes, `'moon` for dark palettes) — never use the 3-dot `'palette` painter icon or raw Unicode glyphs for theme switchers.
   - Render typography controls with `:icon 'typography` (`Aa` geometric vector icon) — never prepend Chinese text prefixes such as `"字 "`.
3. **Curated screen-grade CJK × Latin typography (`egaf-typography-presets`) & optical `@scale`**:
   - Delegate directly to `egaf-typography-presets` (`wenkai` `PragmataPro × 霞鹜文楷@1.05`, `source-sans` `Inter × 思源黑体`, `source-serif` `Charter × 思源宋体@1.02`, `sarasa` `JetBrains Mono × 更纱黑体`, `emacs` live GUI frame font sync, and `system` `SF Pro × 苹方`) and `egaf-typography-pair` (independent `egaf-latin-font-catalog` × `egaf-cjk-font-catalog` pairing with `egaf-cjk-optical-scale` face-size compensation and `egaf-available-font-choices` local font filtering).
   - Never include legacy print or bitmap fallback fonts (`SimSun`, `SimHei`, `KaiTi`, `STKaiti`, `Hiragino Maru Gothic ProN`) in any preset or fallback stack.
4. **Two-tier Preferences UX**:
   - **Tier 1 (Toolbar Quick Popover)**: Place `egaf-ui-appearance-button` (`[Aa 外观]`, auto-compacting to `'typography` icon on narrow viewports) in the toolbar for 1-click access to the 3-state theme bar, 6 live-font-rendered specimen rows, UI zoom (`egaf-zoom-in` / `egaf-zoom-out` / `egaf-zoom-reset`), and `"更多偏好设置…"`.
   - **Tier 2 (Full Preferences)**: Multi-view workspaces (e.g. `egaf-podcast`, `egaf-ncm`, `egaf-market`) provide a dedicated `'settings` view embedding `egaf-ui-appearance-settings-section` (with `设为全局默认` via `egaf-save-global-appearance` / `egaf-load-global-appearance` and independent `西文 × 中文` combinator) above domain `egaf-ui-settings-section` cards; single-view utility apps (e.g. `egaf-monitor`, `egaf-mesh`, `reel`) open `egaf-ui-preferences-open` on `,` (or `C-,` when `,` is reserved for frame/chart stepping).

### Visual Quality Rules (Avoiding "AI Dashboard" Aesthetics)

1. **Structural `1px` borders over nested card spam**: Desktop productivity apps divide regions (`toolbar` / `scope-bar` / `data-table` / `bottom-dock` / `statusbar`) with flush surfaces and `1px` `:border-bottom`, `:border-top`, and `:border-right` dividers — do not wrap every table, metric, and toolbar inside rounded floating cards with heavy outer margins.
2. **Typography discipline**: Leave body UI labels on proportional sans (`:font nil`, inheriting `:font-sans`). Use `:font "tabular"` for live-updating right-aligned numeric metrics (`% CPU`, byte rates, counts, timestamps) so digits never jitter horizontally, and reserve `:font (egaf-style-get st :font-mono)` (`:mono t`) for PIDs, file paths, device names, code, and keycaps.
3. **Calm active tabs & tonal filter pills**: Active segmented pills use subtle recessed elevation (`:surface-2` + `:border` in dark mode, crisp white surface with `1.5px` micro-shadow in light mode), and active filter chips use tonal `:accent-soft` + `:accent-border` — never chalky milky-white boxes, bright neon fills, or width-changing prefix glyphs.
4. **Restrained hover & ghost-idle secondary tools**: Apply `4%–6%` alpha hover (`:surface-hover`) only to clickable unselected items, and leave secondary toolbar/header tools frameless in idle state (revealing their pill only on hover or when active) instead of boxing every secondary button in `:surface-2`.
5. **Read-only group prefixes vs interactive controls (Gestalt proximity)**: Never render read-only grouping labels (e.g. `"主图"`, `"副图"`, `"市值"`, `"视图"`) at the same contrast or tight gap as adjacent buttons. Subordinate prefix captions with `:text-subtle` (`normal` weight) and separate them from the first control by `>= 2.5x` the intra-button gap (`7.5–8.0 dp` vs `2.5–3.0 dp`) so selected pill borders never touch prefix text.
6. **Horizontal peer-bar scale parity**: Peer sub-headers seated along the same horizontal line across split panes (left sidebar filter bar, center action ribbon, right inspector sub-tabs) must share one unified bar height, control height, and font size (`egaf-ui-segmented` scales font size and radius proportionally with `:height`).
7. **Unified dark-mode canvas (zero horizontal zebra bands)**: Seat multi-row central stages (quote/title header + filter/period ribbon + telemetry strip + primary canvas/table) on a single calm `:bg` surface separated by `1px` `:border-subtle` hairlines rather than alternating `:surface` / `:bg-subtle` / `:bg` bands.

---

## 8. Emacs Programmability, Headless Control & Ecosystem Integration

In Emacs, **Elisp owns the application — the GPU canvas is a projection of live state, never a sealed black box.** Every EGAF application generated by `M-x egaf-new-app` or defined via `egaf-defapp` inherits seven universal Emacs integration capabilities automatically:

1. **Headless-First Lifecycle & Zero-Loss GUI Promotion**:
   - Calling `(egaf-app-ensure 'my-app :headless t)`, `(egaf-app-call 'my-app :action ...)`, or `(egaf-app-query 'my-app :query ...)` before the GUI window is open auto-loads and boots `my-app` **headlessly** (`egaf-headless-p` = `t`, zero window popup, zero GPU layout/scene cost).
   - When the user later invokes `M-x my-app`, `egaf-app-open` attaches the GPU canvas **in place** onto that running headless instance with zero state, timer, or subprocess loss.
   - Discover registered and live apps via `egaf-registered-apps` and `egaf-app-find`.
2. **Programmable Action Bus & User Overrides**:
   - Declare `:actions` on `egaf-defapp` and invoke them anywhere from Elisp via `egaf-app-call`, interactively via `C-c C-a` (`egaf-app-execute-action` with live key + docstring annotations for Vertico / Marginalia / Ivy), or inspect them via `egaf-app-actions`.
   - Users can add new actions or override built-in ones in `init.el` without touching app source via `egaf-register-action` (including optional `:keys` auto-bound in the app buffer), and observe/advise actions globally via `egaf-before-action-hook`, `egaf-after-action-hook`, `egaf-app-mount-hook`, and `egaf-app-unmount-hook`.
3. **Self-Documenting Query & UI Automation Protocol**:
   - Declare domain `:queries` on `egaf-defapp` (extendable by users via `egaf-register-query`) and read pure Lisp plists via `egaf-app-query` and `egaf-app-queries`.
   - Every app also exposes built-in queries (`:state`, `:store`, `:stats`, `:nodes`, `:actions`, `:queries`) plus direct scripting helpers `egaf-app-state-plist`, `egaf-app-nodes`, `egaf-app-click` (clicks any `:id` without stealing `selected-window`), and `egaf-app-set-input`.
4. **User Keymap Precedence & Centered EGAF GPU Command Panels (`?`)**:
   - Expose `<app>-map` via `:keymap <app>-map`; bindings set by users in `<app>-map` always outrank action `:keys`, `:shortcuts`, and `egaf-mode-map`.
   - Build browser-style centered EGAF GPU command & shortcut panels in ~15 lines with `egaf-ui-define-transient` (powered by `egaf-popup-open`, with multi-column keycap cards, fuzzy command search, and an automatic `"Custom (User)"` column whenever the user registers custom actions via `egaf-register-action` — never use raw plain-text Emacs `transient` buffers for EGAF help panels).
5. **Native Emacs Buffer Projection, Command Buttons, Multi-Mount & `bookmark.el`**:
   - Project structured app data (timestamped lyrics, telemetry reports, logs, comments) into real `special-mode` or `org-mode` buffers via `egaf-open-text-view` so users can `isearch`, yank, `avy`, or press `RET` on lines to drive the app.
   - **Spatial Text-Canvas Isomorphism & Four-State Live Visual Editing (`egaf-dom`)**: Every mounted EGAF app automatically projects its pure 2D visual UI text (including full unclipped `:virtual-items` rows on `egaf-ui-data-table`, `egaf-ui-virtual-list`, and `egaf-ui-reorder-list`) into its underlying `*egaf-<app>*` Emacs buffer with `'egaf-object`, `'egaf-collection`, `'egaf-item-id`, `'egaf-field`, and `'egaf-pane` text properties, keeping the raw Emacs text buffer 100% stealth-masked behind the GPU canvas unless the user explicitly toggles `M-x egaf-dom-toggle-view` (`egaf-dom-view-mode`), while compositing Emacs's 4 C-kernel visual primitives (`Buffer Text`, `point`, `region`, and standard Emacs `overlays` via `pre-redisplay-functions`) directly onto the 60 FPS GPU canvas (`egaf-visual-caret`, `egaf-interaction-state`, `egaf-dom-toggle-caret`). Apps open in cursorless `navigation` mode; clicking pure text, dragging text, `C-s` (`isearch`), `C-SPC`, or `C-c v` enters pane-locked `text` mode (`egaf-dom-pane-at`) so `avy` jump badges, multi-line selection, `M-w` (`egaf-dom-copy`), and `C-y` (`egaf-dom-yank`) operate visually in-place without cross-pane bleed (`point` motion auto-scrolls virtualized GPU viewports with zero buffer rewrites); and `C-x C-q` (`egaf-dom-toggle-edit`) enters in-GUI `egaf-edit-mode` (never hiding the GPU canvas!) where live field edits (`egaf-dom-draft-field`), row edits (`egaf-dom-draft-items`), `flush-lines`, `sort-lines`, `reverse-region`, `C-k`/`C-y`, native `C-/` `undo`, or `(egaf-dom-apply-edit app fn collection)` update the 60 FPS GPU view live and reconcile back into domain state on `C-c C-c` (`egaf-dom-commit`) or roll back on `C-c C-k` (`egaf-dom-abort`; mark high-frequency clocks `:dom-ignore t`).
   - Wire `:bookmark-make` and `:bookmark-jump` so `C-x r m` / `C-x r b` bookmark and restore exact views via `egaf-bookmark-jump-handler`.
   - Bind native Emacs commands with live keycap badges via `egaf-ui-command-button` (`egaf-command-keys`), and mount as full windows, docked sidebars (`egaf-mount-sidebar`), or inline Org/Markdown widgets (`egaf-mount-inline`).

```elisp
(defvar-keymap my-feed-map
  :doc "User-customizable keymap for `my-feed'."
  "?" #'my-feed-dispatch)

(egaf-defapp my-feed
  :doc "Programmable RSS reader demonstrating headless & transient bridges."
  :buffer "*my-feed*"
  :palette :theme
  :keymap my-feed-map
  :state '(:theme emacs :tab unread :items ("Emacs 30" "EGAF GPU"))
  :actions
  (list (list :tab (lambda (a tab) (egaf-set a :tab tab))
              :doc "Switch feed filter tab")
        (list :export
              (lambda (a)
                (egaf-open-text-view
                 "*My Feed Export*"
                 (string-join (egaf-untracked (egaf-get a :items)) "\n")
                 :pop nil))
              :doc "Project items into a native Emacs text buffer" :keys "E"))
  :queries
  (list (list :summary
              (lambda (a)
                (list :tab (egaf-untracked (egaf-get a :tab))
                      :count (length (egaf-untracked (egaf-get a :items)))))
              :doc "Return active tab and item count"))
  :bookmark-make
  (lambda (a)
    (let ((tab (egaf-untracked (egaf-get a :tab))))
      (cons (format "My Feed (%s)" tab) (list (cons 'tab tab)))))
  :bookmark-jump
  (lambda (a rec)
    (egaf-set a :tab (or (alist-get 'tab rec) 'unread)))
  :render
  (lambda (a st _vw _vh)
    (egaf-vstack :width 'fill :height 'fill :padding 16.0
                 :bg (egaf-style-get st :bg)
      (egaf-ui-segmented '((unread "Unread") (all "All"))
                      :bind :tab :id 'feed-tabs :item-width 80.0)
      (egaf-text (format "%d articles" (length (egaf-get a :items)))
                 :size 13.0))))

(egaf-ui-define-transient my-feed-dispatch my-feed
  "Centered EGAF GPU command panel for `my-feed'."
  :banner (lambda (a)
            (if a (format "Feed (%s)" (egaf-untracked (egaf-get a :tab))) "Feed"))
  (("Filter"
    ("u" "Unread" :action :tab :args (unread))
    ("a" "All"    :action :tab :args (all)))
   ("Emacs"
    ("E" "Export Buffer" :action :export))))
```

---

## 9. Testing, Real-GUI Verification & Hot-Reload Protocol

### Step 1: Automated Batch Gate (`make -C apps/<app> check`)

Every app must ship `tests/<app>-tests.el` running headlessly under `(let ((egfx-default-backend 'mock) (egaf-motion-enabled nil)) ...)`.

**Critical testing rule — test REAL pointer events, never fake clicks with `egaf-set`**:
Capturing `:on-pointer-down`, `:on-pointer-up`, `:on-click`, `:on-hover`, `:on-drag`, `:on-wheel`, and `:on-resize` from `egfx-canvas` (or dispatching through `egfx--canvas-handle-event`) exercises the exact hit-testing and closure bindings used in GUI Emacs:

```elisp
;; Inside tests/<app>-tests.el:
(cl-flet ((click-id (id)
            (let ((r (egaf-layout-rect app id)))
              (should r)
              (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                    (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                (funcall cap-click (list :type 'click        :button 'left :x cx :y cy))))))
  ;; 1. Click every tab & button and assert state transitions + 0.0px toolbar shift
  (click-id 'notes-tabs-core)
  (should (eq (egaf-get app :tab) 'core))
  (click-id 'notes-btn-theme)
  ;; 2. Verify narrow 500px split-window resize -> 2-row toolbar & hidden optional columns
  (egfx-configure (egaf-canvas-of app) :width 500 :height 760)
  (when (functionp cap-resize)
    (funcall cap-resize (egaf-canvas-of app) 500 760))
  (let ((r-tabs (egaf-layout-rect app 'notes-tabs))
        (r-info (egaf-layout-rect app 'notes-btn-info)))
    (should (>= (nth 1 r-info) (+ (nth 1 r-tabs) (nth 3 r-tabs))))
    (should (null (egaf-layout-audit app)))))
```

### Step 2: Real-Config GUI Emacs Verification (`pi-skill eac`)

Batch ERT tests alone are never sufficient for delivery. Always verify inside a real GUI Emacs running the user's full configuration (`pi-skill eac instance open --name <verify>` — **never** `emacs -Q` for GUI checks):

1. Open an isolated full-config background instance (`pi-skill eac instance open --name egaf-verify`).
2. Split the frame horizontally (`split-window-horizontally`) with your EGAF app on the left and a code buffer on the right, and capture + visually inspect screenshots (`pi-skill eac --server egaf-verify capture --frame selected --out <png>`) at **three widths**:
   - **Narrow split (`~500px`)**: confirm 2-row toolbar wrap, hidden `:hide-below` columns, non-overlapping primary column text, full-width bottom chart/panel, and visible `1px` `vertical-border` between windows.
   - **Medium split (`~860px`)**: confirm comfortable spacing with zero button/search-bar collisions.
   - **Wide view (`1050px+`)**: confirm 1-row centered 3-column toolbar and full multi-column panels.
3. Verify real pointer clicks through `(egfx-surface-on-event sf)` (`pointer-move` → `pointer-down` → `pointer-up`) on every tab, sub-tab, toolbar button, and table row, plus keyboard navigation (`j`, `k`, `SPC`, `/`, `t`, `ESC`).
4. Close the temporary verification instance immediately when finished (`pi-skill eac instance close --name egaf-verify`) and confirm its PID has exited.

### Step 3: Safe Hot-Reload into a Live Running Emacs

When reloading updated `.elc` files into an already-running Emacs session:
1. Run `make -C packages/egaf compile && make -C apps/<app> compile && make autoloads` first so disk `.elc` files are fresh.
2. **Unmount any active `egaf-app` instance (`(egaf-unmount old-app)`) BEFORE loading updated `.elc` files** so `cl-defstruct` changes never access shifted slot indices on an older live struct.
3. Reload `.elc` files and re-open the app inside its existing window (`save-selected-window`) without creating new frames or stealing OS focus.

### Step 4: Universal Performance Benchmark & Bottleneck Diagnostics (`egaf-bench`)

Every new or modified EGAF application can be stress-tested automatically across 8 real interaction scenarios (`cold-render`, `control-clicks`, `hover-sweep`, `scroll-steps`, `keyboard-nav`, `text-input`, `resize-sweep`, and `state-tick`) with mutually exclusive pipeline phase attribution (`render`, `reconcile`, `layout`, `scene`, `dom`, `input`, and `gc`) and automatic `[FRAMEWORK]` vs `[APP]` bottleneck classification:

- **Interactive inside Emacs**: `M-x egaf-bench-app` runs the benchmark suite on any registered `egaf-defapp` (or the current buffer's app) and opens `*EGAF Benchmark*` via `egaf-open-text-view`.
- **Programmatic Elisp API**: call `egaf-bench-run` (single app), `egaf-bench-all` (multi-app matrix), `egaf-bench-measure` (single action micro-profiler), and `egaf-bench-format-report` (Markdown report formatter).
- **CLI against a live real-config GUI server or headless CI**:

```sh
# Real Metal/D3D11/Vulkan GPU benchmark on an isolated full-config GUI instance:
python3 scripts/bench-egaf.py --server egaf-verify --apps egaf-notes --out /tmp/bench.md

# Quick headless batch regression check (mock backend):
python3 scripts/bench-egaf.py --headless --apps egaf-notes
```

---

## 10. High-Frequency Pitfalls & Standard Fixes

| Symptom | Root Cause | Standard Fix |
| --- | --- | --- |
| Keyboard shortcuts switch tabs, but mouse clicking tabs / toggles does nothing | Resolving a keyword `:bind` via `(egaf-use-app)` lazily inside an `:on-click` closure after render context exited | Always resolve `(egaf-bind (egaf-use-app) bind)` at **render time** (built into all `egaf-ui-*` components); in ERT tests, click widgets via pointer events instead of calling `egaf-set` |
| Toolbar buttons overlap center tabs or search bar in a side-by-side split window | Fixed 1-row toolbar width exceeds `500–860px` split window, or `:breakpoint` is set too low for 5 tabs + right controls | Use `egaf-ui-toolbar` with `:breakpoint 920.0` (for 5-tab + search bars) and shrink search bar `:width` at `< 560px` / `< 1020px` |
| Header badges or ribbons collide with right-hand action buttons on narrow `< 460px` splits | Fixed single-row `:height` without `:wrap t`, or un-ellipsized text overflowing a shrunk container | Use `:min-height` + `:wrap t` + `:row-gap` on action/filter headers (`egaf-spacer` expands on wide rows and wraps trailing buttons onto Row 2 when narrow), and assert `(should (null (egaf-layout-audit app)))` across `400..1480px` in ERT |
| Primary table column text bleeds across `% CPU` / adjacent columns when narrow | Too many fixed-width columns leave `0px` for `(:fr 1)` column | Use `:width '(:minmax 120.0 (:fr 1))` on the primary column and add progressive `:hide-below` thresholds to secondary columns |
| Cannot drag the vertical window border between an EGAF window and a code window | Custom margins or stale geometry covered Emacs's `vertical-border` / `vertical-line` drag zone | Keep standard `'window` anchor mounting (`egaf-defapp` / `egaf-app-open`); `egfx-anchor` reserves `1px` `vertical-border` + `5px` `:right-hit-inset` passthrough automatically |
| Top bar shifts horizontally by 1–4px when clicking different tabs | Active tab switches font weight (`normal` → `bold`) without a fixed segment width | Pass explicit `:item-width` (e.g. `:item-width 74.0`) to `egaf-ui-segmented` |
| Hovering across a live chart lags or re-renders the entire 700-row process table | Scrub X position stored in root app state (`egaf-set app :scrub-x`) instead of component-local signal | Use `egaf-ui-chart` (or `egaf-defcomponent` + `egaf-use-signal`) so hover scrubbing only re-commits the chart's own vector node |
| Emacs typing stutters once per second while a monitor/dashboard app is open | Synchronous `call-process` or `shell-command-to-string` inside `:poll` or `:render` | Spawn CLI collectors with `egaf-process-run` inside a 2-arg async `:poll` `(lambda (app done) ...)` and cancel in `:on-unmount` |
| Pressing `SPC` stops toggling app pause after clicking a flat table row | Table keymap unconditionally bound `SPC` even when tree folding was inactive | `egaf-ui-data-table` binds `SPC` only when `:tree-parent` + `:tree t` is active; keep custom `:keymap` bindings scoped strictly to active capabilities |
| Bottom player bar, toolbar, or slider clashes with the active Emacs theme (e.g. indigo bar on teal-slate `material` theme) | Hardcoded dark/light hexes (`#181822`, `#323244`, `#ffffff`) bypassed the OKLCH host palette | Read `(egaf-style-get st :surface-chrome)`, `:border-chrome`, `:track`, `:accent`, and `:cta-bg` so `'emacs` stays single-hue and preserves custom brand palettes separately |
| Arrow keys or `q` do not behave like a normal Emacs buffer (seek/switch tabs instead of moving cursor, or open a drawer instead of quitting) | App `:shortcuts` or an unfocused widget `:keymap` hijacked native Emacs motion/quit bindings | Keep `<left>/<right>/<up>/<down>`, `C-b/f/p/n/a/e`, `C-v/M-v`, `C-l`, and `q` out of `:shortcuts` (enforced by `scripts/check-egaf-docs.el`); put drawer dismissal in `:on-escape` returning non-nil when dismissed |
| High-frequency animated indicator (EQ bars, spinner, live clock) inside virtualized rows stutters or triggers buffer re-projection | Mutating root app state every tick triggers full layout + Spatial Buffer diff | Drive deterministic-ID GPU nodes via `egaf-scene-patch-batch` (zero layout) and annotate non-content animated nodes with `:dom-ignore t` |
| `scripts/check-api.el` fails during `make check` | Exported symbol missing from root `<pkg>.el` `;;; Commentary:` `Public API`, or test/app called a private `--` symbol | Document all public symbols in `<pkg>.el` Commentary and keep internal helpers prefixed with `<pkg>--` |
| `wrong-type-argument` during live hot-reload in running Emacs | Loaded new `.elc` with modified `cl-defstruct` slots before unmounting existing live `egaf-app` | Always `(egaf-unmount old-app)` (or `kill-buffer`) before loading newly compiled `.elc` files |
| UI text & controls look tiny on Windows 150%/200% DPI, Linux `Xft.dpi`, or large-font Emacs setups | Hardcoded bare-pixel `defcustom` defaults or unscaled custom child-frame geometry | Keep all `:render` geometry in pure `1x dp` so EGAF's `egaf-scale` (`'auto` default, `C-x C-+`/`C-x C--`/`C-x C-0`) scales the entire GPU scene & pointer hit-testing uniformly with crisp HiDPI glyph rasterization; use `egaf-popup` or `egaf-dp->px` + `egaf-scale-change-hook` for child-frames; default boundary `*-width`/`*-height`/`*-threshold` `defcustom`s to `'auto` and resolve via `egaf-resolve-dim` (`cols`/`lines`, ratio, `em`, `(dp . N)`, `(px . N)`) |

---

## 11. Web Applications & Self-Hosted Deployment (`packages/egaf-web`)

`egaf` itself stays a pure, zero-Web Emacs GUI framework while exposing the transport-agnostic `egaf-remote-*` Host Adapter SPI (`egaf-remote-open-session`, `egaf-remote-attach-view`, `egaf-remote-register-host`). Installing the companion `egaf-web` package projects any `egaf-defapp` application into web browsers (`egfx-browser`, desktop Chrome/Safari/Firefox, mobile PWA) with zero changes to application code:

- **Interactive Emacs Companion (`M-x egaf-web-serve`)**: Loads `egaf-web`, starts the local HTTP + binary WebSocket gateway (`127.0.0.1:8765` by default), and opens the current buffer's EGAF app in a browser tab with isolated per-tab session views, browser audio streaming, notifications, URL deep-linking, and per-device `localStorage` appearance preferences.
- **Headless CLI & Docker Self-Hosting (`emacs-nox` + Node.js)**: Launch the standalone server from `./scripts/egaf-serve` or Docker without X11, Wayland, Cocoa, or native GPU dynamic modules:

```sh
# Bare-metal headless server (reads optional ./egaf-config/init.el & saves custom.el):
./scripts/egaf-serve --host 0.0.0.0 --port 8765 --auth-token change-me --config-dir ./egaf-config

# Docker container deployment with persistent config & app data under ./egaf-config:
docker build -t egaf-web .
docker run -d --name egaf-web -p 8765:8765 -e EGAF_AUTH_TOKEN=change-me -v ./egaf-config:/data egaf-web
```
