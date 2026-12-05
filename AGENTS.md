# Emacs GFX Workspace Instructions

Colocated Git + `jj` monorepo for the `emacs-gfx` ecosystem (`packages/`, `apps/`, `games/`, registered in `workspace.json`). All packages target GNU Emacs 29.1+ with zero external UI framework dependencies.

## Workflow and commands

- Build native modules locally with `make native` (or `make -C packages/egfx native-build` and `make -C apps/egfx-browser native`).
- Validate all packages with `make check` (zero-warning byte-compilation, ERT acceptance tests, and public API Commentary verification).
- Consumers and tests require only root `<pkg>.el` public APIs—never internal `lisp/` libraries or private `--` helpers.
- Native providers compile strictly against `packages/egfx/native/include/egfx_abi.h` and `<emacs-module.h>` with zero cross-library linking against `egfx-core`.
- Keep all GUI verification under the user's real Emacs configuration (`pi-skill eac` / `pi-skill eac instance open`); reserve `-Q --batch` strictly for compilation and headless ERT tests.

## Native Provider Contracts

Trigger: when implementing or debugging C/Rust native providers or games in `~/src/emacs-gfx` against `egfx_abi.h` v3.

- **Pointer/focus requirement**: `egfx-canvas` defaults pointer routing to `pass-through` when no mouse callback is supplied, preventing click-to-focus and `:key-mode 'raw` delivery on macOS/Win32; always pass at least one pointer callback (e.g., `:on-click #'ignore`) alongside `:key-mode 'raw`.
- **Threading boundaries**: `create`, `resize`, `render`, `grab_rgba`, and `destroy` run on the GPU presentation thread; `call` runs on the Emacs main thread (use `host->run_on_gpu` for GPU mutations and never block); `on_input` runs on the OS window event thread (use atomic or lock-free queues only); `destroy` must join all provider worker threads before freeing state.
- **Pixel-upload fast path vs container path**: returning `false` from `render` after staging pixels via `host->upload_pixels` reuses `egfx`'s native Metal/D3D11/Vulkan blitter and `egfx-snapshot` with zero platform GPU code; set `render = NULL` (`:backend 'native-container`) when an external renderer (`wgpu`, WebView) owns its own swapchain via `host->get_raw_handle`.
- **Keyboard normalization and bare `ESC`**: `ev->code` carries platform-native scancodes that must be normalized per OS; bare `ESC` automatically returns OS focus to Emacs across all hosts, so pause or open an Emacs `transient` menu rather than trapping `ESC`.
