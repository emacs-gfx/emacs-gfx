# egfx-webgame

Chromeless, distraction-free WebGL2 / WebGPU / WebAssembly / Godot-Web / PICO-8 game host inside Emacs.

## Features

- **Zero native compilation**: reuses `apps/egfx-browser`'s cross-platform native WebView (`WKWebView` / `WebView2` / `WebKitGTK`) with an isolated `webgames` save profile and dark-mode rewriting disabled so game art stays faithful.
- **Built-in localhost COOP/COEP HTTP server**: serves unzipped HTML5, Godot 4 Web, Unity WebGL, RPG Maker, and itch.io bundles from `127.0.0.1` with `application/wasm` + `Cross-Origin-Opener-Policy`/`Cross-Origin-Embedder-Policy` headers for `SharedArrayBuffer` support.
- **Curated free catalog + local discovery**: launch via `M-x egfx-webgame-play`, `M-x egfx-webgame-open-dir`, or `M-x egfx-webgame-open-url`.
- **Boss Key & global mute**: subscribes to `egfx-audio-mute-hook`; `C-c g b` (`egfx-webgame-boss-key`) silences all games and returns immediately to your previous buffer.
