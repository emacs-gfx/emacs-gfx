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
- **Lock discipline on host callbacks**: never hold a per-surface mutex while calling `host->request_redraw` or `host->emit_event`; on macOS, `egfx_macos_present_visible` can synchronously re-enter `vtable->render` on the same thread, causing an instant mutex deadlock. Always drop locks first, and run heavy work (like WGSL shader compilation) outside the surface mutex.
- **Rendering paths**: (a) pixel-upload fast path (`render` uploads via `host->upload_pixels` and returns `false`, reusing `egfx`'s native Metal/D3D11/Vulkan blitter and `egfx-snapshot` with zero platform GPU code); (b) direct-GPU swapchain path (e.g., `wgpu` adopts `host->get_raw_handle` and implements `render` returning `true`, `needs_redraw`, and `grab_rgba` so `CADisplayLink`/VSync drives presentation); (c) external OS subview container path (`render = NULL`, `:backend 'native-container`, e.g., WebView).
- **Keyboard normalization and bare `ESC`**: `egfx` L0 normalizes `ev->code` to canonical USB HID Usage IDs across macOS, Win32, and Linux; bare `ESC` automatically returns OS focus to Emacs across all hosts, so pause or open an Emacs `transient` menu rather than trapping `ESC`.
- **Native audio & third-party dependencies**: never vendor multi-megabyte single-header C libraries (e.g., 4 MB `miniaudio.h`; `jj` rejects new files over 1 MiB by default and large headers bloat history); reuse the shared zero-dependency single source of truth in `packages/egfx-audio` (`packages/egfx-audio/native/include/egfx_audio.h` + `native/src/egfx_audio.c` for C/Rust providers over `AudioQueue`/`waveOut`/`dlopen` `libpulse-simple.so.0`, plus `egfx-audio-mute-hook` for global Boss Key mute).
- **Subpackage `.gitignore` patterns**: always anchor nested build directories with leading `**/` (e.g., `**/native/target/`, `**/native/build/`), not `native/target/` (which anchors only to repo root and causes `jj` to snapshot Cargo build artifacts).
- **Linux GTK3 host & cross-platform native builds** (trigger: when maintaining `egfx` Linux GTK hosts or cross-platform native Makefiles in `emacs-gfx`): Linux GTK3 toplevel discovery (`lx_score_gtk_win`) must heavily penalize transient `GtkDialog` and non-`EmacsFixed` toplevels so they never beat real Emacs frames; Linux C11 modules using `clock_gettime` must define `_POSIX_C_SOURCE 200809L` before `<emacs-module.h>` / `<time.h>` (and link `-lrt`); Windows COM modules referencing `IID_IUnknown` must link `-luuid`; Windows Rust staticlibs linked with MinGW `gcc` (`egfx-wgpu`, `egfx-bevy`) must build with `--target x86_64-pc-windows-gnu`.
- **60 Hz game loop allocation & focus handoff**: Never allocate per-frame sprite cons lists or new float vectors inside 60 Hz Elisp game loops (causes multi-hundred-MB RSS growth and multi-second GC stalls under large `gc-cons-threshold`); precompute flat UV tables and reuse one pre-allocated float buffer passed with `sprite-count` to `egfx-wgpu-sprite-frame`, and prefer non-blocking `Mailbox`/`Immediate` swapchain presentation. `egfx-grab-focus` must ignore `no-accept-focus` child-frames (docks/tooltips), retry once after ~30 ms when a modal child-frame just closed on macOS, and use text indentation (`indent-rigidly`) rather than `internal-border-width` on child-frames with `child-frame-border-width > 0`.
- **Windows WebView2 environment options, proxy isolation, and dark background** (trigger: when modifying or debugging `apps/egfx-browser/native/egfx_webview_win32.c`): `ICoreWebView2EnvironmentOptions` must return the detected registry runtime version (or `NULL` for `WebView2Loader.dll`) from `get_TargetCompatibleBrowserVersion` and `NULL` from `get_Language` (never empty `L""`, which breaks `CreateWebViewEnvironmentWithOptionsInternal`); switching proxy mid-session on the same `userDataFolder` hits `ERROR_INVALID_STATE` (`0x8007139F`), so isolate proxy environments into a proxy-scoped subdir (`<profile>\wv2-proxy-<hash>` / `wv2-direct`) with retry; set initial dark background `#181a1b` via `ICoreWebView2Controller2::put_DefaultBackgroundColor` before `put_IsVisible(TRUE)`.

## Prebuilt Native Module Releases

Trigger: when maintaining `.github/workflows/native-modules.yml`, updating `*/native/manifest.json`, or debugging prebuilt native module SHA-256 / outdated Linux `.so` issues.

- **Workflow path exclusions**: keep `*/native/manifest.json` excluded (`!packages/*/native/manifest.json`, `!apps/*/native/manifest.json`, `!games/*/native/manifest.json`) in `.github/workflows/native-modules.yml` triggers so committing updated manifests never re-triggers builds and clobbers GitHub Releases.
- **Deterministic Windows PE hashes**: keep `-Wl,--no-insert-timestamp` in Windows `PORTABLE_LDFLAGS` (`mk/native-common.mk` and all 7 standalone `native/Makefile` fallbacks) for deterministic PE DLL hashes.
- **Post-CI manifest sync**: after any CI native release run, run `python3 scripts/native-release.py sync-releases --write-packages` and verify with `python3 scripts/native-release.py sync-releases --check` (0 drift) before final push.
- **Legacy `etaf.top` archive boundary**: never overwrite or delete legacy `https://etaf.top/native/egfx/3` binaries (immutable ETAF archive still referenced by `etaf-mono` packages); `emacs-gfx` prebuilt distribution exclusively uses GitHub Releases (`emacs-gfx/*/releases/download/native-v*`).

## Website, Brand Assets, Projections, and Org Pages

Trigger: when editing `design/`, `site/`, `workspace.json`, or organization homepages for `emacs-gfx`.

- **Read-only GitHub projections (5 repos)**: `packages/egfx` -> `emacs-gfx/egfx`, `packages/egfx-audio` -> `emacs-gfx/egfx-audio`, `packages/egfx-wgpu` -> `emacs-gfx/egfx-wgpu`, `apps/egfx-browser` -> `emacs-gfx/egfx-browser`, and aggregate `games/` -> `emacs-gfx/egfx-games` (declared in `workspace.json`, projected by `scripts/project-repos.py` and `.github/workflows/project.yml`).
- **Local build**: run `make site-build` (Astro + Starlight in `site/`, outputs to `site/dist/`).
- **Incremental Pages deploy**: publish to `emacs-gfx/emacs-gfx.github.io` incrementally (`git clone --depth 1` + `rsync -a --delete --exclude .git site/dist/ <tmp>/`), keeping `site/public/.nojekyll` so `_astro/` assets are served on GitHub Pages.
- **Brand SVG discipline**: convert wordmark and signature typography in `design/*.svg` to pure SVG `<path>` outlines (never rely on `<text>` web fonts that fall back in GitHub/Forgejo SVG sandboxes); use full-bleed `rx="0"` square SVGs (`*-icon-square.svg`) for GitHub/Forgejo org avatars so all four frame corners fill cleanly without double-rounding gaps.
- **Org homepages**: GitHub reads `emacs-gfx/.github` (`profile/README.md`, `CONTRIBUTING.md`); Forgejo reads `emacs-gfx/.profile` (`README.md`, logo pointing to Forgejo raw URL).
