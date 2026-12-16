# Evoke

Unified GPU-accelerated floating search, live-preview, completion, and action hub for GNU Emacs 29.1+, powered by [EGAF](../egaf) and [EGFX](../egfx).

## Architecture: One Kernel, Three Frontdoors

A single category-typed object kernel (`evoke-item` + 5 declarative registries: `Source`, `Previewer`, `Action`, `Exporter`, `Profile`) drives all three workflows with one shared UI and OS-IME-safe input pipeline:

1. **Global & Domain Hubs**: `M-x evoke`, `evoke-buffers`, `evoke-files`, `evoke-recentf`, `evoke-bookmarks`, `evoke-org`, `evoke-kill-ring`, `evoke-ripgrep`, `evoke-lines`, `evoke-git`, `evoke-symbols`, `evoke-commands`.
2. **Transparent `completing-read`**: `M-x evoke-completing-read-mode` routes standard Emacs `completing-read` (`M-x`, `C-x C-f`, `C-x b`, `consult-*`, `org-roam`, etc.) through the same GPU surface, respecting `completion-metadata`, switching between two-pane `rich` and single-pane `compact` layouts, and supporting `find-file` directory-segment completion (`TAB`, `DEL`, `~/`, `//`, `C-RET`).
3. **Actions at Point**: `M-x evoke-act` detects the target at point (region, URL, file path, symbol, or buffer) and opens a compact cursor-anchored preview and single-key action card.

## Keybindings

| Key | Action |
| :--- | :--- |
| `↑/↓`, `C-n/C-p`, `PgUp/PgDn` | Navigate list or Action Palette |
| `TAB` / `S-TAB` | Cycle section tabs (or complete path in `find-file`) |
| `b ` / `f ` / `r ` / `m ` / `o ` / `y ` / `/ ` / `l ` / `g ` / `s ` / `> ` | Narrow to source with Scope Pill |
| `#` (in async search) | Split external query from secondary in-Emacs filter |
| `RET` / `C-RET` | Execute primary action or select / force submit raw input |
| `C-j` / `M-w` / `M-d` | Quick actions (Split / Copy / Kill or Delete) |
| `C-.` | Flip right pane to single-key Action Palette (bridges `embark-*-map`) |
| `C-SPC` / `M-m` | Multi-mark items for batch actions |
| `M-e` | Promote filtered items to a native Emacs buffer (`dired` / `ibuffer` / `grep-mode`) |
| `M-r` | Cycle profile query history |
| `M-j` / `M-k` | Scroll right preview pane |
| `M-p` | Toggle preview on narrow screens |
| `ESC` / `C-g` | Back out of Action Palette or close |

## Development

```sh
PATH=/opt/homebrew/bin:$PATH make -C packages/evoke check
```
