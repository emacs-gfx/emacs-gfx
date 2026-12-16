# Contributing to Emacs GFX (EGFX)

Thank you for your interest in contributing to the Emacs GFX ecosystem.

## Monorepo First

All first-party EGFX packages, native C/Objective-C/Win32/Linux/Rust backends, native GUI apps, the 60 FPS game ecosystem, the ELPA package archive builder, brand assets, and the bilingual documentation site are developed together in the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**:

- `packages/egfx/` — core GPU 2D engine, retained scene protocol, OS child-view container host, prebuilt native module installer, and `native/include/egfx_abi.h` (projected to **[emacs-gfx/egfx](https://github.com/emacs-gfx/egfx)**).
- `packages/egaf/` — five-layer declarative GPU GUI framework, ECSS stylesheet cascade, OKLCH host-theme fusion, headless primitives, and responsive desktop widget kit (see **[docs/building-egaf-apps.md](docs/building-egaf-apps.md)**).
- `packages/egfx-audio/` — zero-dependency OS-native PCM stream and 32-voice stereo mixer (projected to **[emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio)**).
- `packages/egfx-wgpu/` — zero-copy Rust `wgpu` direct-GPU provider, 16K 2D sprite batching, 3D meshes, Post-FX, and live WGSL shaders (projected to **[emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu)**).
- `apps/egfx-browser/` — native OS WebView browser built on `egfx` containers (projected to **[emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser)**).
- `apps/egaf-monitor/` — canonical adaptive desktop Activity Monitor built declaratively on `egaf`.
- `games/` — layered 60 FPS game ecosystem (`egfx-game`, `egfx-retro`, `egfx-doom`, `egfx-bevy`, `egfx-arcade`, projected together to **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)**).
- `scripts/build-elpa-archive.py` — `egfx` `package.el` archive builder published to **[emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)**.
- `site/` — bilingual Astro + Starlight website published to **[emacs-gfx.github.io](https://emacs-gfx.github.io)**.

### Pull Requests

- **Open all pull requests against [emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx/pulls).**
- Standalone package/app repositories (`egfx`, `egaf`, `egfx-mesh`, `egfx-audio`, `egfx-wgpu`, `egfx-browser`, `egaf-monitor`, `egaf-ncm`, `egaf-mesh`, `egfx-games`) are automated read-only code projections of the monorepo to prevent history divergence.
- Opening a PR in `emacs-gfx/emacs-gfx` automatically runs Elisp byte-compilation (`byte-compile-error-on-warn`), ERT acceptance suites, public API verification, native module builds, `egfx` package archive generation, and site build checks.

### Issues

- **Package/app-specific issues** may be opened directly in the corresponding projection repository (such as `emacs-gfx/egaf`, `emacs-gfx/egfx-browser`, `emacs-gfx/egfx`, or `emacs-gfx/egfx-mesh`), or in **[emacs-gfx/emacs-gfx/issues](https://github.com/emacs-gfx/emacs-gfx/issues)** for cross-package and monorepo topics.

## Local Checks

Contributors need **GNU Emacs 29.1+** (with dynamic module support), **Git**, **Python 3**, a native C compiler (`clang` / `gcc` / MinGW-w64), and **Rust** (`cargo`) for `egfx-wgpu` / `egfx-bevy`:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native      # compile native dynamic modules
make check       # byte-compile, run ERT suites, and verify public APIs across all 12 packages
make archive     # build & clean-room verify the package.el ELPA archive
make site-build  # build the Astro documentation site and ELPA archive together
```

## Guidelines

- **Public API boundaries**: Declare every supported public function, variable, and macro in the package's root `<pkg>.el` Commentary. Consumers and tests must only `require` the root package, never internal `lisp/` libraries or `--` helpers.
- **Zero-link C ABI (`egfx_abi.h`)**: Native providers discover `egfx` at runtime through `egfx_host_api_v3` via `egfx-register-native-module` and must never link directly against `egfx-core.so/.dylib/.dll`.
- **Main-thread UI & non-blocking input**: OS view creation, geometry sync, and occlusion updates must run on the UI main thread; heavy rendering or decoding belongs on worker threads; never steal Emacs frame keyboard focus on creation or resize.
- **Present-tense documentation**: Manuals, READMEs, and docstrings describe the delivered behavior in present tense; version history belongs exclusively in `CHANGELOG.md`.
- **Commit messages**: Follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) (`feat:`, `fix:`, `docs:`, `refactor:`, `chore:`).
