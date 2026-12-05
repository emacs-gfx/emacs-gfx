## Summary

- What changed and why?

## Affected Components

- [ ] `packages/egfx` (Elisp / native GPU backend / `egfx_abi.h`)
- [ ] `apps/egfx-browser`
- [ ] `site/` or `design/`
- [ ] CI / build tooling

## Validation

- [ ] `make native` (if native C / Obj-C / Win32 code changed)
- [ ] `make check` (zero-warning byte-compile, ERT suites, public API verification)
- [ ] `make site-build` (if `site/` or docs changed)
