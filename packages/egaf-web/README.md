# egaf-web — Standalone Web Application Runtime & Self-Hosted Server for EGAF

`egaf-web` projects any `egaf-defapp` GUI application into modern web browsers (`egfx-browser`, Chrome, Safari, Firefox, Edge, and mobile PWAs) with zero modifications to application code, strictly consuming `egaf`'s public `egaf-remote-*` Host Adapter SPI so `egaf` core remains a pure Emacs GUI framework.

## Key Capabilities

- **120 FPS Binary Scene Bus & Multi-Surface `<canvas>` Compositor**: Single-pass `"EGF1"` binary scene delta frames over loopback TCP + HiDPI Retina `<canvas>` 2D renderer hosting base viewports, modal dialogs, `?` command palettes, `/` omniboxes, and draggable/resizable corner floats inside the browser tab, with `0 ms` client-side optimistic wheel scrolling.
- **Multi-Tab & Multi-Device Session View Isolation**: Per-tab `sessionStorage` session IDs keep independent view state (active tab, selected symbol, open modals) across concurrent browser tabs and devices while retaining warm state across `F5` reloads and Wi-Fi reconnects.
- **Two-Tier Configuration & Persistence**:
  - **Server Config Directory Tier (`--config-dir`, default `~/.config/egaf`)**: Loads optional `<config-dir>/init.el` and persists interactive Web UI workspace `defcustom` changes atomically into `<config-dir>/custom.el` (redirecting `user-emacs-directory` into `<config-dir>` when `--config-dir` is explicitly specified for self-hosted deployments).
  - **Device Browser Tier (`localStorage`)**: Stores screen-specific appearance overrides (`theme`, `fontPreset`, `uiScale`) per device so desktop 4K monitors, tablets, and phones maintain independent zoom and dark/light themes.
- **Browser Audio Streaming, Notifications & URL Deep-Link Routing**:
  - Virtual `mpv` JSON-IPC & one-shot audio daemon (`scripts/egaf-web-mpv`) proxying local and remote audio via HTTP `206 Partial Content` byte ranges into browser HTML5 `<audio>` + WebAudio vocal boost + `MediaSession` hardware media keys.
  - Web `Notification` API + synthesized WebAudio alert chimes + background tab unread badges.
  - Schema-typed `#key=val` URL deep-link hash synchronization with Browser Back / Forward navigation.
- **Standalone PWA, Open-Source WebFonts & Mobile Touch**: Installable W3C Web App Manifest + Service Worker (`display: standalone`), open-source `@font-face` serving, two-finger pinch-to-zoom, long-press context menus, and `visualViewport` mobile virtual keyboard avoidance.

## Usage

### Interactive Emacs Companion

```elisp
(require 'egaf-web)

;; Serve all registered EGAF apps locally at http://127.0.0.1:8765/:
(egaf-web-serve :port 8765)

;; Serve a single app with token authentication:
(egaf-web-serve :app 'egaf-monitor :host "0.0.0.0" :port 8765 :auth-token "change-me")

;; Inspect status or stop:
(egaf-web-status)
(egaf-web-stop)
```

### Headless CLI & Docker Self-Hosting (Emacs 29.1+ + Node.js 18+)

```sh
./scripts/egaf-serve --host 0.0.0.0 --port 8765 --auth-token change-me --config-dir ./egaf-config
```
