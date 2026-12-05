# Emacs GFX Workspace Instructions

Colocated Git + `jj` monorepo for the `emacs-gfx` ecosystem (`packages/`, `apps/`, `games/`, registered in `workspace.json`). All packages target GNU Emacs 29.1+ with zero external UI framework dependencies.

## Workflow and commands

- Build native modules locally with `make native` (or `make -C packages/egfx native-build` and `make -C apps/egfx-browser native`).
- Validate all packages with `make check` (zero-warning byte-compilation, ERT acceptance tests, and public API Commentary verification).
- Consumers and tests require only root `<pkg>.el` public APIs—never internal `lisp/` libraries or private `--` helpers.
- Native providers compile strictly against `packages/egfx/native/include/egfx_abi.h` and `<emacs-module.h>` with zero cross-library linking against `egfx-core`.
- Keep all GUI verification under the user's real Emacs configuration (`pi-skill eac` / `pi-skill eac instance open`); reserve `-Q --batch` strictly for compilation and headless ERT tests.
