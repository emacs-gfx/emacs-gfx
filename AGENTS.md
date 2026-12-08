# Emacs GFX Workspace Instructions

Colocated Git + `jj` monorepo for the `emacs-gfx` ecosystem (`packages/`, `apps/`, `games/`, registered in `workspace.json`). All packages target GNU Emacs 29.1+ with zero external UI framework dependencies.

## Workflow & Commands

- **Native builds**: `make native` (or `make -C packages/egfx native-build` and `make -C apps/egfx-browser native`).
- **Validation**: `make check` (zero-warning byte-compilation, ERT acceptance tests, and public API Commentary checks).
- **Public API boundary**: consumers and tests require only root `<pkg>.el` public APIs, never internal `lisp/` libraries or private `--` helpers.
- **Native ABI isolation**: native providers compile strictly against `packages/egfx/native/include/egfx_abi.h` and `<emacs-module.h>` with zero cross-library linking against `egfx-core`.
- **GUI verification**: run under the user's real Emacs configuration (`pi-skill eac` / `pi-skill eac instance open`); reserve `-Q --batch` strictly for compilation and headless ERT tests.
- **On-demand `egfx-browser` notes**: read `apps/egfx-browser/docs/architecture.md` and `apps/egfx-browser/docs/pitfalls.md` before modifying `apps/egfx-browser/native/`, Dark Reader, Reader Mode, Document PiP, or header-line chrome.

## Core Native Provider & Package Contracts

Trigger: when implementing or debugging C/Rust native providers, games, or package-manager/ERT harnesses in `~/src/emacs-gfx`.

- **Pointer/focus**: `egfx-canvas` defaults pointer routing to `pass-through` when no mouse callback is supplied, preventing click-to-focus and `:key-mode 'raw` delivery; always pass at least one pointer callback (e.g., `:on-click #'ignore`) alongside `:key-mode 'raw`.
- **Threading boundaries**: `create`, `resize`, `render`, `grab_rgba`, and `destroy` run on the GPU presentation thread; `call` runs on the Emacs main thread (use `host->run_on_gpu` for GPU mutations, never block); `on_input` runs on the OS window thread (atomic/lock-free queues only); `destroy` must join worker threads before freeing state.
- **Lock discipline**: never hold a per-surface mutex while calling `host->request_redraw` or `host->emit_event`; on macOS, `egfx_macos_present_visible` can synchronously re-enter `vtable->render` on the same thread and deadlock. Run heavy work (e.g., WGSL compilation) outside the mutex.
- **Rendering paths**: (a) pixel-upload fast path (`host->upload_pixels`, `render` returns `false`, zero GPU code); (b) direct-GPU swapchain (`host->get_raw_handle`, `render` returns `true` + `needs_redraw` + `grab_rgba`); (c) native OS subview container (`render = NULL`, `:backend 'native-container`).
- **Keyboard & bare `ESC`**: L0 normalizes `ev->code` to USB HID Usage IDs across OSes; bare `ESC` returns OS focus to Emacs, so pause or open a `transient` menu rather than trapping `ESC`.
- **Audio & third-party libs**: never vendor multi-megabyte single-header C libraries (`jj` rejects files > 1 MiB); reuse `packages/egfx-audio` (`egfx_audio.h` / `egfx_audio.c` + `egfx-audio-mute-hook`).
- **Subpackage `.gitignore`**: anchor nested build directories with `**/` (e.g., `**/native/target/`, `**/native/build/`), not bare `native/target/`.
- **Cross-platform builds**: Linux GTK3 window discovery (`lx_score_gtk_win`) must heavily penalize transient `GtkDialog` and non-`EmacsFixed` toplevels; Linux C11 modules using `clock_gettime` need `_POSIX_C_SOURCE 200809L` before `<emacs-module.h>` + `-lrt`; Windows COM modules using `IID_IUnknown` link `-luuid`; Windows MinGW Rust staticlibs build with `--target x86_64-pc-windows-gnu`.
- **60 Hz game loops & child-frame focus**: never allocate per-frame sprite cons lists or float vectors inside 60 Hz Elisp loops (reuse one pre-allocated float buffer with `sprite-count` and prefer `Mailbox`/`Immediate` swapchain presentation); `egfx-grab-focus` must ignore `no-accept-focus` child-frames and retry once after ~30 ms on macOS modal close; use `indent-rigidly` rather than `internal-border-width` on bordered child-frames.
- **Package manager & Windows batch ERT**: clear `(setq package-alist nil)` before `(package-load-all-descriptors)` after `package-delete`, and prune superseded `<pkg>/lisp` dirs from `load-path` in `egfx-install-update`; declare internal panel major modes with `:interactive nil` and anonymous keymap lambdas so `scripts/check-api.el` stays clean; bind `native-comp-enable-subr-trampolines nil` alongside `native-comp-jit-compilation nil` in `scripts/run-acceptance.py` for Windows Emacs 30.1.

## Prebuilt Native Releases, Site & Projections

Trigger: when maintaining `.github/workflows/native-modules.yml`, `*/native/manifest.json`, `site/`, `design/`, or `workspace.json`.

- **Native release workflow**: keep `*/native/manifest.json` excluded in `.github/workflows/native-modules.yml` triggers; keep `-Wl,--no-insert-timestamp` in Windows `PORTABLE_LDFLAGS` (`mk/native-common.mk` and standalone Makefiles) for deterministic PE hashes; after CI runs, sync via `python3 scripts/native-release.py sync-releases --write-packages` and verify 0 drift with `--check`.
- **Legacy `etaf.top` boundary**: never overwrite or delete immutable `https://etaf.top/native/egfx/3` binaries (still used by `etaf-mono`); `emacs-gfx` distributes exclusively via GitHub Releases (`emacs-gfx/*/releases/download/native-v*`).
- **GitHub projections (5 repos)**: `packages/egfx`, `packages/egfx-audio`, `packages/egfx-wgpu`, `apps/egfx-browser`, and aggregate `games/` (`egfx-games`), driven by `workspace.json` + `scripts/project-repos.py`.
- **Site & brand assets**: build via `make site-build` (`site/dist/`), deploy incrementally to `emacs-gfx/emacs-gfx.github.io` preserving `site/public/.nojekyll`; convert `design/*.svg` typography to `<path>` outlines and use `rx="0"` full-bleed squares for org avatars. Org homepages live in GitHub `emacs-gfx/.github` and Forgejo `emacs-gfx/.profile`.
- **Archive naming**: never call `https://emacs-gfx.github.io/packages/` "官方 ELPA 源" / "Official ELPA Archive" (easily confused with GNU Emacs's official ELPA); always use `egfx 归档源` / `egfx archive` / `egfx package archive` across docs, docstrings, site copy, and external issue/PR replies.
