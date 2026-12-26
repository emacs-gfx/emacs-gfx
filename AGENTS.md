# Emacs GFX Workspace Instructions

Colocated Git + `jj` monorepo for `emacs-gfx` (`packages/`, `apps/`, `games/`, registered in `workspace.json`), targeting GNU Emacs 29.1+ with zero external UI dependencies.

## Workflow & On-Demand Guides

- **Builds & gates**: `make native` (dynamic modules), `PATH=/opt/homebrew/bin:$PATH make check` (zero-warning byte-compile, ERT suites, `scripts/check-api.el` public Commentary check), `make autoloads` (`~/.cache/emacs-gfx/dev-autoloads.el`), `make archive`.
- **Public API & ABI isolation**: consumers and tests `require` only root `<pkg>.el` (never `lisp/*` or private `--` symbols); C/Rust providers compile strictly against `packages/egfx/native/include/egfx_abi.h` and `<emacs-module.h>` with zero linking against `egfx-core`.
- **GUI verification**: always use the user's real Emacs configuration (`pi-skill eac` / `pi-skill eac instance open`, closing temp instances on exit); reserve `-Q --batch` strictly for compilation, ERT, and clean-room `make archive`.
- **On-demand manuals**:
  - EGAF GUI apps (`packages/egaf`, `apps/egaf-*`): read `docs/building-egaf-apps.md` first (scaffold via `M-x egaf-new-app` / `(egaf-new-app "<slug>")`; canonical app: `apps/egaf-monitor/`).
  - Games (`games/*`): read `docs/adding-games.md`.
  - Native browser (`apps/egfx-browser/`): read `apps/egfx-browser/docs/architecture.md` and `apps/egfx-browser/docs/pitfalls.md`.

## EGAF GUI Framework & Application Contracts

- **Layering & pure host theme**: keep `egaf-runtime.el` skin-agnostic (`egaf-overlay-set`/`-clear` slots); put styled widgets/overlays in `egaf-widgets.el` on public Core APIs; split apps into `<app>.el` (`egaf-defapp`), `lisp/<app>-probe.el` (`egaf-process-run`), and pure `lisp/<app>-ui.el`. Default to `'emacs` (`egaf-default-palette` / `<app>-default-theme` = `'emacs`, `egfx-canvas` `:background nil`) and style bars/tracks/CTAs with OKLCH tokens (`:surface-chrome`, `:track`, `:accent`, `:cta-bg`), never hardcoded hexes.
- **Reactivity, async & Text-UI keys**: resolve `:bind` at render time before closures; isolate hover/scrub state in `egaf-defcomponent` (`egaf-use-signal`); no sync `call-process` in `:render`/`:poll`; never hijack native Emacs keys (`<left>/<right>/<up>/<down>`, `C-b/f/p/n/a/e`, `C-v/M-v`, `C-l`, `q`) in `:shortcuts` (use `:on-escape` so `q` dismisses overlays then `quit-window`).
- **Responsive layout & cross-platform UI scaling**: write all EGAF `:render` / widget coordinates in pure `1x dp` (never manually multiply inside `:render`); EGAF handles OS DPI + Emacs font scaling and user zoom (`egaf-ui-scale` default `'auto`, `C-x C-+`/`C-x C--`/`C-x C-0`, `egaf-ui-scale-change-hook`) automatically via GPU root group transform and pointer normalization. For Emacs-window/frame boundary `defcustom`s (`*-width`, `*-height`, `*-threshold`, `*-size`), default to `'auto` and resolve via `egaf-resolve-dim` (integer = cols/lines, float `< 1.0` = ratio, float `>= 1.0` = `em`, `(dp . N)`, `(px . N)`), never bare pixel defaults or `< 60`/`< 80` heuristics. Adapt across `~500px`, `~860px`, `1050px+` (`egaf-toolbar` `:breakpoint`, `egaf-data-table` `:hide-below` + `(:minmax 120.0 (:fr 1))`, adaptive `egaf-split-pane`/docks, `:flex-shrink 0.0`); preserve `egfx-anchor`'s `1px` `vertical-border` + `5px` `:right-hit-inset` resize zone.
- **Verification & hot-reload**: ERT tests dispatch real pointer events on `:bind` controls and test `500px` resize (never fake clicks via `egaf-set`); verify 3-width screenshots in `pi-skill eac instance open`; `(egaf-unmount old-app)` before reloading `.elc` in a live Emacs.

## Native Provider, Game & Package Contracts

- **Pointer, focus & `ESC`**: `egfx-canvas` defaults to `pass-through` without mouse callbacks — always pass `:on-click #'ignore` with `:key-mode 'raw`; L0 normalizes `ev->code` to USB HID Usage IDs (`egfx-hid-code`); bare `ESC` returns focus to Emacs (pause or open `transient`, never trap `ESC`).
- **Threading & locks**: `create`/`resize`/`render`/`grab_rgba`/`destroy` run on the GPU thread; `call` runs on the Emacs main thread (`host->run_on_gpu`, never block); `on_input` runs on the OS window thread (lock-free); `destroy` must join workers first; never hold a surface mutex across `host->request_redraw` or `host->emit_event` (macOS re-enters `render`).
- **Rendering & audio**: choose (a) `host->upload_pixels` (`render` returns `false`), (b) `host->get_raw_handle` swapchain (`render` returns `true` + `needs_redraw` + `grab_rgba`), or (c) `:backend 'native-container` (`render = NULL`); reuse `packages/egfx-audio` (`egfx_audio.h` + `egfx-audio-mute-hook`) and never vendor files > 1 MiB.
- **Cross-platform & 60 Hz**: anchor `.gitignore` build dirs with `**/`; Linux GTK3 `lx_score_gtk_win` penalizes `GtkDialog`/non-`EmacsFixed`, C11 `clock_gettime` sets `_POSIX_C_SOURCE 200809L` + `-lrt`; Windows links `-luuid` and builds Rust with `--target x86_64-pc-windows-gnu`; reuse pre-allocated sprite buffers at 60 Hz; `egfx-grab-focus` skips `no-accept-focus` child-frames and retries after ~30 ms; use `indent-rigidly` on bordered child-frames.
- **Package manager & batch ERT**: reset `(setq package-alist nil)` before `(package-load-all-descriptors)` after `package-delete` and prune old `<pkg>/lisp` from `load-path`; mark internal modes `:interactive nil`; bind `native-comp-enable-subr-trampolines nil` in `scripts/run-acceptance.py`.

## Releases, Site & Projections

- **Native CI & boundaries**: exclude `*/native/manifest.json` from `.github/workflows/native-modules.yml` triggers; keep `-Wl,--no-insert-timestamp` in Windows `PORTABLE_LDFLAGS`; sync via `python3 scripts/native-release.py sync-releases --write-packages` (`--check` = 0 drift); never touch legacy `https://etaf.top/native/egfx/3` binaries.
- **Projections, site, naming & org-wide triage**: GitHub projections across `emacs-gfx/*` (`egfx`, `egaf`, `evoke`, `egfx-audio`, `egfx-wgpu`, `egfx-mesh`, `egfx-browser`, `egaf-monitor`, `egaf-mesh`, `egaf-ncm`, and aggregate `egfx-games`) via `workspace.json` + `scripts/project-repos.py`; EGFX issue/PR sweeps and `.github/workflows/auto-close-verified.yml` cover every non-archived repo in the `emacs-gfx` org (`pi-skill github-ops issues emacs-gfx` + org-wide PR query); build site via `make site-build` preserving `site/public/.nojekyll` (`design/*.svg` text as `<path>`, `rx="0"` org avatars); always call `https://emacs-gfx.github.io/packages/` `egfx 归档源` / `egfx archive` (never "Official ELPA Archive").
