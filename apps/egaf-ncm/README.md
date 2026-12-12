# egaf-ncm

NetEase Cloud Music 3.x Metal GPU desktop client **and** headless-capable programmable Elisp music engine for GNU Emacs 29.1+, built on `egaf` and `egfx`.

## Features

- **1:1 NetEase 3.1 Desktop Chrome**: Responsive left navigation rail (`egaf-sidebar-nav`, auto-collapsing to a `60px` icon rail in split windows and bottom nav on ultra-narrow viewports), autocomplete search popover, 76px vinyl player bar, and three themes (`emacs` pure OKLCH host-theme sync with unified `:surface-chrome` player bar and Emacs `:accent`, plus authentic `#FC3D49` `netease-light` and `netease-dark`).
- **Full Discovery & Personal Library**: Home banners, daily picks, mood & editorial posters, official playlists, top charts, artists (with biography & album tabs), podcast FM tuner, personal roaming FM, liked songs, subscribed albums/artists/podcasts, weekly/all-time listening rank, multi-select batch actions, and local lossless FLAC downloads.
- **Immersive 60 FPS Compositor Playback**: O(1) GPU-patched grooved black vinyl turntable and 3-bar playing equalizer, YRC word-timed karaoke & bilingual LRC lyrics, slide-over song comments & draggable play queue drawers, equalizer presets, variable playback speed, sleep timer, and persistent HTTP/1.1 Keep-Alive worker + `mpv.sock` IPC.
- **First-Class Emacs Programmability & Ecosystem Fusion**:
  - **Spatial Text-Canvas Isomorphism & In-GUI Live Visual Editing (`C-x C-q`)**: Underlying `*egaf-ncm*` buffer holds live propertized 2D UI text (`'egaf-object` song/playlist/lyric/comment plists) across full virtualized tables while compositing Emacs `point` (`egaf-visual-caret`), `C-SPC` / mouse drag `region`, and standard overlays (`isearch`, `swiper`, `consult-line`, `avy`) directly onto the 60 FPS GPU canvas. Arrow keys, `C-b/f/p/n/a/e`, `C-v/M-v`, `C-l`, and `TAB`/`S-TAB` operate 1:1 with native Emacs text windows; `M-w` copies substrings or `'egaf-object` songs and `C-y` yanks them into the play queue, owned playlists, liked music, or local downloads; `C-x C-q` edits in place without hiding the GPU canvas (`flush-lines`, `sort-lines`, `reverse-region`, `C-/` undo, `+ 歌名`) and `C-c C-c` reconciles gaplessly to `mpv.sock`, `queue.json`, and NetEase APIs.
  - **Headless Background Engine**: Call any `egaf-ncm-*` Elisp function or enable `egaf-ncm-mode-line-mode` without opening `*egaf-ncm*`; opening `M-x egaf-ncm` later promotes the headless session into a Metal GPU window with zero state loss.
  - **Magit-Style `transient` Control Panel**: `M-x egaf-ncm-dispatch` (or `?` inside `*egaf-ncm*`) controls transport, EQ, speed, quality, repeat, sleep timer, one-key daily/liked/FM/playlist playback, and Emacs exports from any buffer.
  - **Interactive Native `*NetEase Lyrics*` Buffer**: `M-x egaf-ncm-lyrics-buffer` (`L`) projects full bilingual `[MM:SS]` lyrics into a native Emacs buffer where `RET` seeks `mpv` to any line, `o` copies an Org timestamp link, and `isearch` / `avy` work natively.
  - **Org-Mode, Bookmarks & `mode-line`**: `M-x egaf-ncm-mode-line-mode` live status + synced lyric bar, `[[netease:song:<id>@<sec>]]` Org links (`M-x egaf-ncm-org-insert-link`), and standard Emacs `C-x r m` / `C-x r b` bookmarks.

## Interactive Commands & Keys

```elisp
;; Interactive commands:
;; M-x egaf-ncm                ;; Open full GPU desktop client
;; M-x egaf-ncm-sidebar        ;; Toggle docked mini-player side window
;; M-x egaf-ncm-dispatch       ;; Magit-style transient panel (from any buffer)
;; M-x egaf-ncm-mode-line-mode ;; Live clickable song + synced lyric in mode-line
;; M-x egaf-ncm-lyrics-buffer  ;; Native Emacs lyrics buffer (RET seeks line)
```

| Key (`*egaf-ncm*`) | Action |
| --- | --- |
| `?` / `C-c C-a` | Open `egaf-ncm-dispatch` `transient` panel / `completing-read` action palette |
| `<left>` / `<right>` / `<up>` / `<down>` | 1:1 native Emacs buffer cursor motion (character & line movement across GPU text) |
| `C-v` / `M-v` / `C-l` / `TAB` / `S-TAB` | GPU viewport page scroll, center/top/bottom recenter, and jump interactive controls |
| `RET` | Activate song row, link, or button at point (or focus search/filter input at point) |
| `SPC` / `n` / `p` | Play / Pause, Next track, Previous track |
| `[` / `]` | Seek `-5s` / `+5s` |
| `-` / `=` | Volume `-5%` / `+5%` |
| `f` | Toggle red-heart Like on current track |
| `l` / `L` | Toggle full-screen GPU vinyl lyrics / Open native `*NetEase Lyrics*` Emacs buffer |
| `w` (`C-u w`) | Copy current active lyric line (or full bilingual lyrics) to `kill-ring` |
| `c` / `u` | Toggle song comments drawer / Toggle right play queue drawer |
| `q` / `ESC` | Dismiss topmost drawer or overlay first; `q` runs `quit-window` when no overlay is open |
| `/` / `t` / `g` | Focus search bar / Cycle theme (`emacs` / `netease-light` / `netease-dark`) / Refresh catalog |
| `1`–`8` | 推荐 / 精选 / 播客 / 漫游 / 每日推荐 / 我喜欢的音乐 / 我的收藏 / 本地与下载 |
| `C-s` / `C-SPC` / `M-w` / `C-y` | Search full virtualized view live / Visual region select / Copy text or `'egaf-object` / Yank into queue or playlist |
| `C-x C-q` | In-GUI live visual edit mode keeping GPU canvas visible (`C-c C-c` commit, `C-c C-k` abort) |
| `C-x r m` / `C-x r b` | Bookmark current playlist, album, artist, or song@timestamp in Emacs |

## Programmable Elisp API & `init.el` Customization Recipes

```elisp
(require 'egaf-ncm)

;; 1. Pure-data queries (auto-starts headless if GUI is not open):
(egaf-ncm-current-song)   ;; => (:id ... :name "理想" :artist "赵雷" :pos 201.4 ...)
(egaf-ncm-current-lyric)  ;; => (:lyric "车窗外已经是一片白雪茫茫" :trans nil :index 11 ...)
(egaf-ncm-queue)          ;; => list of song plists
(egaf-ncm-playlists)      ;; => list of personal & recommended playlist plists

;; 2. Direct headless or GUI playback & audio control:
(egaf-ncm-play-daily)
(egaf-ncm-play-liked)
(egaf-ncm-play-fm)
(egaf-ncm-play-playlist "深夜")
(egaf-ncm-play-song "赵雷 理想")
(egaf-ncm-set-eq 'vocal)          ;; 'flat 'pop 'rock 'vocal 'bass 'classic
(egaf-ncm-set-speed 1.0)
(egaf-ncm-set-volume 55)
(egaf-ncm-set-quality "lossless") ;; "standard" "exhigh" "lossless" "hires"
(egaf-ncm-set-sleep-timer 30)     ;; minutes, 'after-track, or nil

;; 3. Global keybindings & Org / Pomodoro hooks in personal `init.el`:
(keymap-global-set "C-c m m" #'egaf-ncm-dispatch)
(keymap-global-set "C-c m SPC" #'egaf-ncm-play-pause)
(keymap-global-set "C-c m l" #'egaf-ncm-lyrics-buffer)
(keymap-set egaf-ncm-map "o" #'egaf-ncm-org-insert-link)

(add-hook 'egaf-ncm-track-change-hook
          (lambda (song)
            (message "♪ %s - %s" (plist-get song :name) (plist-get song :artist))))

;; 4. Register your own custom action (auto-appears in `C-c C-a` and `?` transient!):
(egaf-register-action 'egaf-ncm :coding-focus
  (lambda (_app)
    (egaf-ncm-set-eq 'classic)
    (egaf-ncm-set-volume 45)
    (egaf-ncm-play-playlist "纯音"))
  :doc "切换写代码纯音乐专注模式"
  :keys "F")

;; 5. Manipulate GUI state using pure Emacs buffer text commands (`egaf-dom-apply-edit'):
(egaf-dom-apply-edit 'egaf-ncm
  (lambda ()
    (flush-lines "Live")
    (reverse-region (point-min) (point-max)))
  'queue)
;; ...
```

## Verification

```sh
PATH=/opt/homebrew/bin:$PATH make -C apps/egaf-ncm check
```
