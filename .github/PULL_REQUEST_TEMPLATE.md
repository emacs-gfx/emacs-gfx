## Summary

- What changed and why?

## Affected Components

- [ ] `packages/egfx` (Elisp / native GPU backend / `egfx_abi.h`)
- [ ] `packages/egfx-audio` (native PCM stream / 32-voice mixer)
- [ ] `packages/egfx-wgpu` (Rust `wgpu` provider / WGSL / 2D/3D pipeline)
- [ ] `apps/egfx-browser` (WKWebView / WebView2 / WebKitGTK)
- [ ] `games/` (`egfx-game`, `egfx-retro`, `egfx-doom`, `egfx-bevy`, `egfx-arcade`)
- [ ] `site/`, `design/`, or ELPA archive (`scripts/build-elpa-archive.py`)
- [ ] CI / build tooling / projections

## Validation

- [ ] `make native` (if native C / Obj-C / Win32 / Rust code changed)
- [ ] `make check` (zero-warning byte-compile, ERT suites, public API verification)
- [ ] `make archive` (if package headers, files, or dependencies changed)
- [ ] `make site-build` (if `site/` or docs changed)
