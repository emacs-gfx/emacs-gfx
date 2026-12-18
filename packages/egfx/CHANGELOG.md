# Changelog

All notable changes to `egfx` are documented in this file.

## [0.2.14] - 2026-12-18

### Fixed

- **Windows DirectComposition + `SetWindowPos` atomic modal batching & child-frame Z-order**: Implement `egfx_host_sync_batch_begin` / `egfx_host_sync_batch_end` in `native/core/egfx_host_win32.c` (Windows equivalent of macOS `CATransaction` during `egfx--sync-pass`), pre-presenting newly shown or resized D3D11 DirectComposition swapchains in parallel before exposing/resizing child HWNDs, ordering `native_container` siblings (such as Edge WebView2) strictly below visible Emacs `WS_CHILD` child-frames and higher-Z direct GPU overlays while raising active Emacs child-frames to `HWND_TOP`, synchronously clearing Win32 `WS_VISIBLE` on hidden child-frame anchors in `egfx--apply-native-hidden` (`lisp/egfx-sync.el`) so asynchronous `WM_WINDOWPOSCHANGED` messages cannot resurrect closed popups, and issuing a single `IDCompositionDevice::Commit()` across all surfaces so floating cards and translucent backdrop scrims appear, resize, and dismiss in lockstep.
- **Windows minimized (`IsIconic`) GPU & native-container availability**: Measure `GetWindowPlacement` (`rcNormalPosition`) instead of `GetClientRect` (`0x0`) for minimized Win32 frames in `w32_enum_cb` (`native/core/egfx_host_win32.c`), guard `egfx_host_configure` against iconic `0x0` client rects, and preserve verified `w32` GPU/container readiness across minimized `'icon` frames in `egfx--native-gpu-ready-p` / `egfx--native-container-ready-p` (`lisp/egfx-core.el`) so `(egfx-available-p 'native-gpu)` and `(egfx-available-p 'native-container)` never drop to `nil` when Emacs is minimized on Windows.
- **`package-quickstart` synchronization**: Automatically refresh `package-quickstart` (`egfx-install--maybe-refresh-quickstart` in `lisp/egfx-install.el`) after `egfx-install`, `egfx-install-ensure`, `egfx-install-update`, and `egfx-install-remove` when `package-quickstart` is enabled or `package-quickstart-file` exists on disk.

## [0.2.9] - 2026-12-16

### Fixed

- **Windows / UTF-8 FFI string packing**: Normalize unibyte and mixed multibyte strings in `egfx--to-utf8-str` before computing `string-bytes` offsets for `egfx-scene-apply`, `egfx-2d` `submit-frame`, `egfx-measure-text`, and `egfx-image-dominant-color`. Decodes non-UTF-8 unibyte and raw `eight-bit` runs via `w32-ansi-code-page` (e.g. `cp936` for Chinese Windows `w32font` family names such as `微软雅黑`), `locale-coding-system`, and `default-file-name-coding-system`, and replaces undecodable / non-Unicode characters with `U+FFFD`, eliminating `(egfx-error "scene-apply string offset out of bounds")` across all platforms without requiring a native DLL rebuild.

## [Unreleased]

### Fixed

- Linux GTK3 native container (`egfx_host_linux.c`): wrap the provider `GtkBox` inside a `HAS_WINDOW` `GtkEventBox` (`h->gtk_frame`) so embedded GTK3 widgets (such as `WebKitWebView`) receive `(0, 0)` allocation inside their own `GdkWindow` origin instead of inheriting split-window/header-line offsets, while preserving `egfx_host_get_raw_handle` ABI compatibility and floating child-frame occlusion hole-punching.

## [0.1.8] - 2026-12-11

### Changed

- Reorganized `*EGFX Packages*` (`egfx-install-manage`) groups into `Application` (`egfx-browser`, `egfx-arcade`), `Game Engine` (`egfx-retro`, `egfx-doom`, `egfx-tyrian`, `egfx-bevy`), and `Framework` (`egfx`, `egfx-audio`, `egfx-wgpu`, `egfx-game`), with top-level applications displayed first, hover group descriptions, and topological dependency ordering preserved for `egfx-install-update`.

### Fixed

- Automatically synchronize archive `manifest.json` asynchronously when opening `*EGFX Packages*` if missing or stale, populating the `Updated` column in place without blocking panel open or requiring manual `g` refresh.

## [0.1.7] - 2026-12-10

### Added

- Standalone zero-ETAF-dependency `egfx` package targeting GNU Emacs 29.1+.
- Cross-platform `egfx-core` dynamic module with modern native GPU hosts across all desktop platforms (macOS Metal `CAMetalLayer`, Windows Direct3D 11 + DXGI Flip Model + DirectComposition, Linux Vulkan 1.0+ WSI on X11/Wayland, and non-desktop stub).
- Versioned C Provider ABI v3 (`native/include/egfx_abi.h`) exposed via `egfx-abi-handle` without cross-library linking.
- Built-in `egfx-2d` (instanced SDF 2D vector, rounded image, and HiDPI UTF-8/CJK text engine) and `pixels` channels plus an L0 native pixel blitter for external providers.
- Unified anchor system (`overlay`, `region`, `window`, `frame`, `custom`), occlusion hole-punching and zero-disk memory snapshot fallback, three-level input routing, Emacs 32 `:type 'canvas` bridge, and deterministic `mock` backend for batch tests.

### Changed

- Unified all desktop GPU backends onto modern native APIs (ABI v3, zero OpenGL / WGL / EGL):
  - **macOS**: Pure Metal (`CAMetalLayer` + MSL + triple-buffered shared `MTLBuffer`/texture rings + synchronous `RGBA8Unorm` offscreen readback), modernized AppKit cursor tracking (`NSTrackingCursorUpdate` / `cursorUpdate:`), sRGB CoreGraphics bitmaps, and `(egfx-available-p 'metal)`.
  - **Windows**: Native Direct3D 11 + DXGI Flip-Model swapchains with DirectComposition premultiplied-alpha compositing (runtime `dcomp.dll` and `d3dcompiler_47.dll`, HLSL SM 5.0 shaders, `GetDpiForWindow` Per-Monitor DPI scaling snap, and `(egfx-available-p 'd3d11)`).
  - **Linux**: Native Vulkan 1.0+ WSI on both X11 (`VK_KHR_xlib_surface`, 32-bit ARGB TrueColor visual) and Wayland (`VK_KHR_wayland_surface`, `wl_proxy_marshal_flags`) with offline-compiled SPIR-V (`providers/egfx_vk_spv.h`), zero-`-dev`-header runtime `dlopen("libvulkan.so.1")`, GTK4 (`libgtk-4.so.1`, `GListModel`, `GdkSurface`) and GTK3 support, and `(egfx-available-p 'vulkan)`.
- Retained GPU scene and immediate 2D pipeline (`egfx-2d` / `egfx-scene` / `egfx-core` / `pixels`): GPU group transform buffers, compact RGBA8-`u32` delta opcodes with single-pass `cl-case` scene packing, O(1) in-place item patching, instanced GPU text batching with viewport/clip frustum culling, single-call `submit-frame` with GPU-side immediate label/image caching, module-level cached FFI symbol refs, and pointer-swapped `pixels` staging.

### Fixed

- **Windows**: Resolved `_write`/`_close` for `env->open_channel` pipe descriptors dynamically from `emacs.exe`'s own PE-imported CRT (`msvcrt.dll` or `ucrtbase.dll`), preventing `0xc0000409` fast-fail crashes when module and host Emacs use different CRTs.
- **Linux**: Synchronized Cairo font options, 96 DPI resolution, and `round_glyph_positions = 0` onto the Pango rasterization context (plus negative `ink.x` left padding), eliminating right-edge clipping on long mixed CJK/ASCII strings.
- **2D text atlas**: Widened shelf gutters to 2 px and reset/recreated atlas textures cleanly across all three GPU backends, preventing 1 px edge bleed under linear filtering.
