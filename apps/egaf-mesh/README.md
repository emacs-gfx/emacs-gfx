# egaf-mesh

Minimalist 120 FPS Multi-Machine Workspace Sidebar (`M-x egaf-mesh-sidebar`) and full-window Workbench (`M-x egaf-mesh`) built declaratively on `egaf` and `egfx-mesh`.

- **Host Theme Default & Dockable Left/Right Sidebar**: Follows the active Emacs theme (`'emacs`) by default and docks cleanly on the Left or Right (`egaf-mesh-sidebar-side`, or flip live with `⇄` / `L` / `M-x egaf-mesh-sidebar-flip`) with zero horizontal scrolling (`240px–2560px`) even across 10–50+ connected hosts.
- **Three Crisp Core Actions (`+ Terminal` / `Dired` / `+ Web`)**: Spawn 120 FPS EGFX GPU persistent terminals with native OS IME (`+ Terminal`), open native zero-freeze `/mesh:<host>:<path>` Emacs `Dired` (`Dired`), or open 120 FPS in-Emacs `egfx-browser` synced to the selected machine (`+ Web`).
- **Three `1:1` Live-Synced Lists (`Terminals` / `Services` / `Pages`)**: Unified persistent `Terminals` auto-displaying foreground CLI AI processes (`pi` / `claude` / `codex`) and quiet attention indicators, verified HTTP `Services` with 1-click local `127.0.0.1` P2P port forwarding, and `1:1` live browser `Pages`.
