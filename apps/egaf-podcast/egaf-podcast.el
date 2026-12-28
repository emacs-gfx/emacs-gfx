;;; egaf-podcast.el --- Account-free open-protocol GPU podcast client -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Package-Requires: ((emacs "29.1") (egfx "0.2.29") (egaf "0.1.23"))
;; Keywords: multimedia, applications, podcast, rss, ui, egaf
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Account-free, open-protocol native GPU desktop podcast client built
;; declaratively on `egaf' and `egfx' for stock GNU Emacs 29.1+.
;;
;; Powered entirely by standard Podcast RSS / Atom XML feeds, Podcasting 2.0
;; `<podcast:transcript>' & Podlove chapters, bilingual (`中文' / `Global')
;; public podcast directory search & genre charts, OPML 2.0 subscription
;; import/export, and direct public share-link playback (including Apple
;; Podcasts and public `xiaoyuzhoufm.com' episode/podcast pages) with zero
;; account login, zero device token spoofing, and zero account-ban risk.
;;
;; Includes local RSS subscription inbox, per-podcast speed & intro/outro skip
;; preferences, local per-podcast listening statistics (`累计' / `近 30 天' / `近 7 天'),
;; variable-speed `mpv' background playback with Trim Silence and Voice Boost
;; DSP filters, 52px hover-preview waveform scrubber, cross-episode timestamp
;; bookmarks hub, clickable `[MM:SS]' & URL Shownotes, searchable auto-follow
;; transcripts, `C-x C-q' Spatial Text-DOM queue/favorites/subscriptions
;; editing, and 1-key `org-mode' timestamp clip capture & full episode Org
;; note export.
;;
;; Public API
;;
;; Load this package with (require 'egaf-podcast).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-podcast-default-theme
;; Default visual theme (`emacs' following Emacs theme, `daylight', or `cosmos').
;;
;; Variable: egaf-podcast-default-font
;; Default typography preset (`wenkai', `editorial', `modern-round', `classic-kai', `sarasa-geek', or `system').
;;
;; Variable: egaf-podcast-font-presets
;; Alist of built-in and user-extensible CJK/Latin font combinations for `egaf-podcast'.
;;
;; Variable: egaf-podcast-subscription-icon-size
;; Cover icon size spec (`auto' default = 48.0 dp) for the subscription strip.
;;
;; Variable: egaf-podcast-poll-interval
;; Polling interval in seconds for synchronizing live `mpv' playback state.
;;
;; Variable: egaf-podcast-state-dir
;; Local directory storing SQLite WAL podcast store, subscriptions, stats, queue, and cache.
;;
;; Variable: egaf-podcast-download-dir
;; Default directory for local offline podcast episode downloads.
;;
;; Variable: egaf-podcast-notes-file
;; Default Org file receiving 1-key `egaf-podcast-capture-clip' timestamp notes.
;;
;; Variable: egaf-podcast-node-program
;; Node.js 18+ executable name or path used for the built-in RSS worker.
;;
;; Variable: egaf-podcast-mpv-program
;; `mpv' executable name or path used for background podcast playback.
;;
;; Variable: egaf-podcast-seek-backward-seconds
;; Seconds rewound by `egaf-podcast-seek-backward' (default 15).
;;
;; Variable: egaf-podcast-seek-forward-seconds
;; Seconds advanced by `egaf-podcast-seek-forward' (default 30).
;;
;; Variable: egaf-podcast-transcribe-command
;; Optional external Whisper command list or function generating `.md'/`.vtt'/`.srt' transcripts.
;;
;; Variable: egaf-podcast-summarize-function
;; Optional user function `(lambda (episode transcript-lines))' invoked by `egaf-podcast-summarize-current'.
;;
;; Variable: egaf-podcast-mode-line-max-width
;; Maximum character width of the `egaf-podcast-mode-line-mode' indicator.
;;
;; Variable: egaf-podcast-mode-line-show-transcript
;; Show active transcript snippet inside `egaf-podcast-mode-line-mode'.
;;
;; Variable: egaf-podcast-map
;; User-customizable sparse keymap for `egaf-podcast' buffers.
;;
;; Hook: egaf-podcast-state-change-hook
;; Normal hook run with `(APP)' when episode, play state, or transcript changes.
;;
;; Hook: egaf-podcast-episode-change-hook
;; Abnormal hook run with `(EPISODE-PLIST)' whenever the active episode changes.
;;
;; Hook: egaf-podcast-capture-hook
;; Abnormal hook run with clip plist `(:episode :sec :time :link :excerpt :org)' on `egaf-podcast-capture-clip'.
;;
;; Function: egaf-podcast ()
;; Open the account-free open-protocol GPU podcast client inside Emacs.
;;;###autoload (autoload 'egaf-podcast "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-sidebar ()
;; Toggle the compact docked podcast mini-player sidebar.
;;;###autoload (autoload 'egaf-podcast-sidebar "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-dispatch ()
;; Open the centered GPU podcast control panel from any buffer.
;;;###autoload (autoload 'egaf-podcast-dispatch "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-quick-jump ()
;; Open centered GPU Omnibox across podcasts, episodes, bookmarks, and chapters.
;;;###autoload (autoload 'egaf-podcast-quick-jump "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-app (&optional ensure)
;; Return live `egaf-podcast' `egaf-app' (or start headlessly when ENSURE is t).
;;;###autoload (autoload 'egaf-podcast-app "egaf-podcast" nil nil)
;;
;; Function: egaf-podcast-current-episode (&optional app)
;; Return pure-data plist snapshot of the active podcast episode, or nil.
;;;###autoload (autoload 'egaf-podcast-current-episode "egaf-podcast" nil nil)
;;
;; Function: egaf-podcast-current-transcript-line (&optional app)
;; Return pure-data plist for the active transcript segment, or nil.
;;;###autoload (autoload 'egaf-podcast-current-transcript-line "egaf-podcast" nil nil)
;;
;; Function: egaf-podcast-queue (&optional app)
;; Return list of episode plists in the active podcast playback queue.
;;;###autoload (autoload 'egaf-podcast-queue "egaf-podcast" nil nil)
;;
;; Function: egaf-podcast-subscriptions (&optional app)
;; Return list of subscribed open-RSS podcast plists loaded in `egaf-podcast'.
;;;###autoload (autoload 'egaf-podcast-subscriptions "egaf-podcast" nil nil)
;;
;; Function: egaf-podcast-mode-line-mode (&optional arg)
;; Toggle live clickable podcast progress in `global-mode-string'.
;;;###autoload (autoload 'egaf-podcast-mode-line-mode "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-shownotes-buffer ()
;; Project current episode Shownotes into native `*Podcast Shownotes*' (`RET' seeks).
;;;###autoload (autoload 'egaf-podcast-shownotes-buffer "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-transcript-buffer ()
;; Project timestamped transcript into native `*Podcast Transcript*' (`RET' seeks).
;;;###autoload (autoload 'egaf-podcast-transcript-buffer "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-export-notes (&optional file)
;; Export active episode chapters, bookmarks, Shownotes, and transcript to Org.
;;;###autoload (autoload 'egaf-podcast-export-notes "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-summarize-current ()
;; Invoke `egaf-podcast-summarize-function' on active episode and transcript.
;;;###autoload (autoload 'egaf-podcast-summarize-current "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-copy-timestamp ()
;; Copy current episode URL/timestamp reference to `kill-ring'.
;;;###autoload (autoload 'egaf-podcast-copy-timestamp "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-copy-org-link (&optional sec quote-text ep-override)
;; Copy Org `[[podcast:episode:<eid>@<sec>][...]]' timestamp link to `kill-ring'.
;;;###autoload (autoload 'egaf-podcast-copy-org-link "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-org-insert-link (&optional no-quote)
;; Insert an Org `podcast:' episode timestamp link at point.
;;;###autoload (autoload 'egaf-podcast-org-insert-link "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-org-store-link ()
;; Store an Org `podcast:' link for `org-store-link' from podcast buffers.
;;
;; Function: egaf-podcast-org-open-link (path)
;; Follow an Org `podcast:' link PATH (`episode:<eid>@<sec>' or `podcast:<pid>').
;;
;; Function: egaf-podcast-capture-clip (&optional sec quote-text)
;; Append active episode timestamp link and ±20s quote to `egaf-podcast-notes-file'.
;;;###autoload (autoload 'egaf-podcast-capture-clip "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-add-feed (&optional url)
;; Subscribe to an open RSS feed URL (or open the GUI subscription modal).
;;;###autoload (autoload 'egaf-podcast-add-feed "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-import-opml (&optional file)
;; Import podcast subscriptions from standard OPML 2.0 FILE.
;;;###autoload (autoload 'egaf-podcast-import-opml "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-export-opml (&optional file)
;; Export local RSS podcast subscriptions to standard OPML 2.0 FILE.
;;;###autoload (autoload 'egaf-podcast-export-opml "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-play-pause ()
;; Toggle podcast playback globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-podcast-play-pause "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-play ()
;; Start or resume podcast playback idempotently.
;;;###autoload (autoload 'egaf-podcast-play "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-pause ()
;; Pause podcast playback idempotently if currently playing.
;;;###autoload (autoload 'egaf-podcast-pause "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-next ()
;; Skip to the next episode in the podcast queue.
;;;###autoload (autoload 'egaf-podcast-next "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-prev ()
;; Return to the previous episode in the podcast queue.
;;;###autoload (autoload 'egaf-podcast-prev "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-seek (seconds &optional relative)
;; Seek podcast playback to SECONDS (or by delta when RELATIVE is non-nil).
;;;###autoload (autoload 'egaf-podcast-seek "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-seek-backward ()
;; Rewind playback by `egaf-podcast-seek-backward-seconds' (default 15s).
;;;###autoload (autoload 'egaf-podcast-seek-backward "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-seek-forward ()
;; Advance playback by `egaf-podcast-seek-forward-seconds' (default 30s).
;;;###autoload (autoload 'egaf-podcast-seek-forward "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-prev-chapter ()
;; Seek to the previous Shownotes chapter of the active episode.
;;;###autoload (autoload 'egaf-podcast-prev-chapter "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-next-chapter ()
;; Seek to the next Shownotes chapter of the active episode.
;;;###autoload (autoload 'egaf-podcast-next-chapter "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-toggle-mute ()
;; Toggle podcast audio mute state globally.
;;;###autoload (autoload 'egaf-podcast-toggle-mute "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-toggle-trim-silence ()
;; Toggle native `mpv' silence-trimming DSP filter.
;;;###autoload (autoload 'egaf-podcast-toggle-trim-silence "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-toggle-voice-boost ()
;; Toggle native `mpv' podcast vocal compressor & presence boost filter.
;;;###autoload (autoload 'egaf-podcast-toggle-voice-boost "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-set-volume (percent)
;; Set podcast playback volume to PERCENT (`0..100').
;;;###autoload (autoload 'egaf-podcast-set-volume "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-set-speed (speed)
;; Set podcast playback speed multiplier SPEED (`0.5..3.0').
;;;###autoload (autoload 'egaf-podcast-set-speed "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-set-font (preset)
;; Switch `egaf-podcast' typography to font combination PRESET.
;;;###autoload (autoload 'egaf-podcast-set-font "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-set-sleep-timer (&optional mode)
;; Configure sleep timer MODE (`nil', `after-episode', or minutes integer).
;;;###autoload (autoload 'egaf-podcast-set-sleep-timer "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-favorite-current ()
;; Toggle local favorite bookmark status on the currently active episode.
;;;###autoload (autoload 'egaf-podcast-favorite-current "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-bookmark-current ()
;; Mark the current playback timestamp as a local episode bookmark.
;;;###autoload (autoload 'egaf-podcast-bookmark-current "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-mark-current-finished ()
;; Toggle finished status on the currently active episode.
;;;###autoload (autoload 'egaf-podcast-mark-current-finished "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-play-url (url-or-eid)
;; Play any public audio URL, RSS feed, or public episode share URL directly.
;;;###autoload (autoload 'egaf-podcast-play-url "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-play-inbox ()
;; Play the newest episode from the local open-RSS subscription inbox.
;;;###autoload (autoload 'egaf-podcast-play-inbox "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-goto (view)
;; Open or focus `egaf-podcast' GUI at VIEW (`discover', `subscriptions', `profile', etc.).
;;;###autoload (autoload 'egaf-podcast-goto "egaf-podcast" nil t)
;;
;; Function: egaf-podcast-quit ()
;; Save playback progress, stop background `mpv', and close `egaf-podcast' buffers.
;;;###autoload (autoload 'egaf-podcast-quit "egaf-podcast" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    (file-truename load-file-name))
                               (locate-library "egaf-podcast")
                               buffer-file-name))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-podcast-db)
(require 'egaf-podcast-api)
(require 'egaf-podcast-dom)
(require 'egaf-podcast-ui)
(require 'egaf-podcast-emacs)

(defgroup egaf-podcast nil
  "Account-free open-protocol GPU podcast client on EGAF."
  :group 'egaf
  :prefix "egaf-podcast-")

(defcustom egaf-podcast-default-theme 'emacs
  "Default visual theme for `egaf-podcast'.
Defaults to `emacs' (OKLCH single-hue host theme); also supports
`daylight' and `cosmos' palettes."
  :type '(choice (const :tag "Emacs Host Theme" emacs)
                 (const :tag "Editorial Daylight" daylight)
                 (const :tag "Deep Cosmos" cosmos))
  :group 'egaf-podcast)

(defcustom egaf-podcast-font-presets
  '((system
     :label "系统原生"
     :short "系统"
     :desc "跟随系统默认 UI 字体"
     :sans nil
     :num "tabular"
     :mono nil)
    (wenkai
     :label "霞鹜文楷"
     :short "文楷"
     :desc "PragmataPro × 霞鹜文楷"
     :sans "PragmataPro,Avenir Next,Segoe UI,LXGW WenKai@1.05,PingFang SC,Microsoft YaHei UI,Noto Sans CJK SC"
     :num "PragmataPro,JetBrains Mono,Consolas,LXGW WenKai Mono@1.04,LXGW WenKai@1.05,PingFang SC,Microsoft YaHei UI,Noto Sans CJK SC"
     :mono "PragmataPro,LXGW WenKai Mono,JetBrains Mono,Menlo,Consolas,DejaVu Sans Mono")
    (editorial
     :label "人文宋体"
     :short "人文宋"
     :desc "Georgia × 思源宋体"
     :sans "Georgia,Baskerville,Source Han Serif SC,Noto Serif CJK SC,Songti SC,SimSun"
     :num "Georgia,Source Han Serif SC,Noto Serif CJK SC,Songti SC,SimSun"
     :mono "JetBrains Mono,Sarasa Mono Slab SC,Menlo,Consolas,DejaVu Sans Mono")
    (modern-round
     :label "现代几何"
     :short "几何黑"
     :desc "Avenir Next × 思源黑体"
     :sans "Avenir Next,Segoe UI,Inter,Hiragino Maru Gothic ProN,Source Han Sans SC VF,PingFang SC,Microsoft YaHei UI,Noto Sans CJK SC"
     :num "Avenir Next,Segoe UI,Inter,Source Han Sans SC VF,PingFang SC,Microsoft YaHei UI,Noto Sans CJK SC"
     :mono "JetBrains Mono,Sarasa Mono SC,Menlo,Consolas,DejaVu Sans Mono")
    (classic-kai
     :label "书卷雅楷"
     :short "书卷楷"
     :desc "Baskerville × 传统楷体"
     :sans "Baskerville, Georgia, Kaiti SC, STKaiti, KaiTi, LXGW WenKai@1.05, Songti SC, SimSun"
     :num "Baskerville, Georgia, Kaiti SC, STKaiti, KaiTi, LXGW WenKai@1.05, SimSun"
     :mono "PragmataPro, LXGW WenKai Mono, Menlo, Consolas, DejaVu Sans Mono")
    (sarasa-geek
     :label "极客更纱"
     :short "更纱黑"
     :desc "JetBrains Mono × 更纱黑体"
     :sans "JetBrains Mono, PragmataPro, Consolas, Sarasa UI SC, Sarasa Gothic SC, PingFang SC, Microsoft YaHei UI, Noto Sans CJK SC"
     :num "JetBrains Mono, PragmataPro, Consolas, Sarasa Mono SC, Sarasa Fixed SC, Microsoft YaHei UI, Noto Sans CJK SC"
     :mono "JetBrains Mono, Sarasa Mono SC, PragmataPro, Menlo, Consolas, DejaVu Sans Mono"))
  "Curated CJK/Latin typography combinations available in `egaf-podcast'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf-podcast)

(defcustom egaf-podcast-default-font 'wenkai
  "Default typography preset symbol from `egaf-podcast-font-presets'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "人文宋体 (Georgia × 思源宋体)" editorial)
                 (const :tag "现代几何 (Avenir Next × 思源黑体)" modern-round)
                 (const :tag "书卷雅楷 (Baskerville × 楷体)" classic-kai)
                 (const :tag "极客更纱 (JetBrains Mono × 更纱黑体)" sarasa-geek)
                 (const :tag "系统原生 (跟随系统默认 UI 字体)" system)
                 symbol)
  :group 'egaf-podcast)

(defcustom egaf-podcast-subscription-icon-size 'auto
  "Cover icon size specification (`auto' default = `48.0' dp) on `订阅'."
  :type '(choice (const :tag "Auto (48dp)" auto)
                 number
                 (cons (const dp) number)
                 (cons (const px) number))
  :group 'egaf-podcast)

(defcustom egaf-podcast-poll-interval 2.0
  "Polling interval in seconds for synchronizing live `mpv' playback state."
  :type 'number
  :group 'egaf-podcast)

(defcustom egaf-podcast-state-dir (locate-user-emacs-file "egaf-podcast")
  "Local directory storing SQLite WAL podcast database, queue, and cache."
  :type 'directory
  :group 'egaf-podcast)

(defcustom egaf-podcast-download-dir "~/Music/Podcasts"
  "Default directory for local offline podcast episode downloads."
  :type 'directory
  :group 'egaf-podcast)

(defcustom egaf-podcast-notes-file
  (expand-file-name "notes.org" (locate-user-emacs-file "egaf-podcast"))
  "Default Org file receiving `egaf-podcast-capture-clip' timestamp notes."
  :type 'file
  :group 'egaf-podcast)

(defcustom egaf-podcast-node-program "node"
  "Optional Node.js 18+ executable path (e.g. `node.exe' or `node').
Leave as `\"node\"' for zero-config discovery or EGAF's managed portable
runtime (`M-x egaf-nodejs-install')."
  :type 'string
  :group 'egaf-podcast)

(defcustom egaf-podcast-mpv-program "mpv"
  "`mpv' executable name or path for background podcast playback."
  :type 'string
  :group 'egaf-podcast)

(defcustom egaf-podcast-seek-backward-seconds 15
  "Seconds rewound by `egaf-podcast-seek-backward' and `-15s' button."
  :type 'integer
  :group 'egaf-podcast)

(defcustom egaf-podcast-seek-forward-seconds 30
  "Seconds advanced by `egaf-podcast-seek-forward' and `+30s' button."
  :type 'integer
  :group 'egaf-podcast)

(defcustom egaf-podcast-transcribe-command nil
  "Optional Whisper command template or function for local transcription.
May be nil, a list of strings where `{audio}', `{eid}', and `{out}' are
substituted, or a function `(lambda (audio-src out-dir episode-plist) -> cmd)'."
  :type '(choice (const :tag "Unconfigured" nil)
                 (repeat string)
                 function)
  :group 'egaf-podcast)

(defcustom egaf-podcast-summarize-function nil
  "Optional function `(lambda (episode transcript-lines))' for AI summaries."
  :type '(choice (const :tag "Unconfigured" nil)
                 function)
  :group 'egaf-podcast)

(defun egaf-podcast--initial-state ()
  "Construct initial reactive state plist for `egaf-podcast'."
  (list :client (egaf-podcast-client-create)
        :theme egaf-podcast-default-theme
        :font-preset egaf-podcast-default-font
        :directory-country "CN"
        :local-hydrated nil
        :home-requested nil
        :home-error nil
        :user-stats nil
        :mileage-tab 'total
        :mileage-total nil
        :mileage-30d nil
        :mileage-7d nil
        :mileage-expanded nil
        :categories nil
        :cat-strip-expanded nil
        :nav 'discover
        :nav-history nil
        :history nil
        :discover-sub 'picks
        :discover-cat "全部"
        :discover-cat-id nil
        :category-tab 'hot
        :category-podcasts nil
        :category-episodes nil
        :category-loading nil
        :sub-filter 'all
        :sub-sort 'updated
        :sub-sort-loading nil
        :sub-shelf-expanded nil
        :sub-query ""
        :seen-podcasts nil
        :podcast-prefs nil
        :profile-tab 'history
        :chart-tab 'hot
        :search-draft ""
        :search-query ""
        :search-tab 'episodes
        :search-presets nil
        :search-suggest-podcasts nil
        :search-episodes nil
        :search-podcasts nil
        :search-history nil
        :search-loading nil
        :inbox nil
        :inbox-limit 16
        :discover-episodes nil
        :discover-podcasts nil
        :discover-tech-podcasts nil
        :editor-picks nil
        :chart-hot nil
        :chart-trending nil
        :chart-new-star nil
        :subscriptions nil
        :favorites nil
        :history-limit 16
        :all-bookmarks nil
        :downloads nil
        :downloading-eid nil
        :download-progress nil
        :podcast-detail nil
        :detail-limit 16
        :detail-loading nil
        :detail-query ""
        :detail-only-unplayed nil
        :detail-search-episodes nil
        :detail-search-loading nil
        :queue nil
        :current-episode nil
        :current-eid nil
        :selected-eid nil
        :play-state 'idle
        :pos-sec 0.0
        :dur-sec 0.0
        :playback-speed 1.0
        :volume 75.0
        :muted nil
        :trim-silence nil
        :voice-boost nil
        :audio-popover-open nil
        :sleep-mode nil
        :bookmarks nil
        :waveform-bins nil
        :current-chapters nil
        :active-ch-idx -1
        :transcript-lines nil
        :active-tx-idx -1
        :transcript-status 'idle
        :tx-query ""
        :tx-auto-follow t
        :tx-hide-music nil
        :tx-window-start nil
        :player-open nil
        :player-tab 'shownotes
        :queue-open nil
        :add-feed-open nil
        :add-feed-draft ""
        :loading t))

(defun egaf-podcast--ensure-home-on-gui (app)
  "Trigger `egaf-podcast-api-load-home' when APP mounts or promotes to GUI."
  (when (and (egaf-live-p app)
             (eq (egaf-app-name app) 'egaf-podcast)
             (not (egaf-headless-p app))
             (not (egaf-untracked (egaf-get app :home-requested))))
    (egaf-set app :home-requested t)
    (egaf-podcast-api-load-home (egaf-untracked (egaf-get app :client)) app)))

(add-hook 'egaf-app-mount-hook #'egaf-podcast--ensure-home-on-gui)

(defun egaf-podcast--on-mount (app)
  "Hydrate open-RSS state after APP mounts (lightweight when headless)."
  (egaf-podcast-ui-apply-style app nil nil)
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (if (egaf-headless-p app)
        (egaf-podcast-api-hydrate-local cl app)
      (egaf-set app :home-requested t)
      (egaf-podcast-api-load-home cl app))))

(defun egaf-podcast--on-mount-sidebar (app)
  "Hydrate sidebar APP, sharing live `:client' with main `egaf-podcast'."
  (if-let* ((main (egaf-app-find 'egaf-podcast)))
      (progn
        (egaf-set app :client (egaf-untracked (egaf-get main :client)))
        (egaf-podcast-api--mirror-sibling main)
        (egaf-podcast-ui-apply-style app nil nil))
    (egaf-podcast-ui-apply-style app nil nil)
    (egaf-podcast-api-hydrate-local (egaf-untracked (egaf-get app :client)) app)))

(defun egaf-podcast--on-unmount (app)
  "Flush progress, cancel workers, and stop `mpv' when no session remains."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (other (or (egaf-app-find 'egaf-podcast)
                    (egaf-app-find 'egaf-podcast-sidebar)))
         (shared-p (and other (eq cl (egaf-untracked (egaf-get other :client))))))
    (egaf-podcast-api--record-progress cl app t)
    (unless shared-p
      (egaf-podcast-api-cancel-all cl))
    (when (and (not (bound-and-true-p egaf-podcast--quitting))
               (not (bound-and-true-p egaf-podcast-mode-line-mode))
               (null other))
      (egaf-podcast-api-quit-mpv cl))))

(defun egaf-podcast--kill-emacs-cleanup ()
  "Stop any background `mpv' daemon when Emacs exits."
  (let ((stopped nil))
    (dolist (sym '(egaf-podcast egaf-podcast-sidebar))
      (when-let* ((a (egaf-app-find sym))
                  (cl (egaf-untracked (egaf-get a :client))))
        (egaf-podcast-api--record-progress cl a t)
        (unless stopped
          (egaf-podcast-api-quit-mpv-sync cl)
          (setq stopped t))))))

(add-hook 'kill-emacs-hook #'egaf-podcast--kill-emacs-cleanup)

(defun egaf-podcast--poll (app done)
  "Visibility-aware async poller for `mpv' podcast playback progress."
  (if (and (eq (egaf-app-name app) 'egaf-podcast-sidebar)
           (egaf-app-find 'egaf-podcast))
      (funcall done nil)
    (egaf-podcast-api-poll-status
     (egaf-untracked (egaf-get app :client)) app done)))

(defun egaf-podcast--cycle-theme (app)
  "Cycle theme across `emacs', `daylight', and `cosmos'."
  (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                ('emacs    'daylight)
                ('daylight 'cosmos)
                (_         'emacs))))
    (egaf-podcast-ui-apply-style app next nil)
    (egaf-podcast-api-save-local-queue app)))

(defun egaf-podcast--cycle-font (app)
  "Cycle typography across `egaf-podcast-font-presets'."
  (let* ((keys (mapcar #'car egaf-podcast-font-presets))
         (cur (egaf-untracked (egaf-get app :font-preset)))
         (pos (or (cl-position cur keys :test #'eq) 0))
         (next (nth (mod (1+ pos) (max 1 (length keys))) keys))
         (meta (alist-get next egaf-podcast-font-presets)))
    (egaf-podcast-ui-apply-style app nil next)
    (egaf-podcast-api-save-local-queue app)
    (egaf-podcast-api-notify
     app (format "字体组合：%s（%s）"
                 (or (plist-get meta :label) next)
                 (or (plist-get meta :desc) ""))
     'info 1.8)))

(defun egaf-podcast--on-escape (app)
  "Dismiss topmost modal, drawer, or full-screen episode player."
  (cond
   ((egaf-untracked (egaf-get app :add-feed-open))
    (egaf-set app :add-feed-open nil)
    t)
   ((egaf-untracked (egaf-get app :audio-popover-open))
    (egaf-set app :audio-popover-open nil)
    t)
   ((egaf-untracked (egaf-get app :queue-open))
    (egaf-set app :queue-open nil)
    t)
   ((egaf-untracked (egaf-get app :player-open))
    (egaf-set app :player-open nil)
    t)
   ((and (memq (egaf-untracked (egaf-get app :nav)) '(podcast-detail search))
         (egaf-untracked (egaf-get app :nav-history)))
    (egaf-podcast-ui--go-back app)
    t)
   ((memq (egaf-untracked (egaf-get app :nav)) '(podcast-detail search))
    (egaf-set app :nav 'discover)
    t)
   (t nil)))

(defun egaf-podcast--open-player-tab (app tab)
  "Open full-screen episode player on TAB (or collapse if already active)."
  (let ((open (egaf-untracked (egaf-get app :player-open)))
        (cur-tab (egaf-untracked (egaf-get app :player-tab)))
        (cl (egaf-untracked (egaf-get app :client)))
        (ep (egaf-untracked (egaf-get app :current-episode))))
    (if (and open (eq cur-tab tab))
        (egaf-set app :player-open nil)
      (when ep
        (egaf-podcast-api-load-episode-extras cl app ep))
      (egaf-batch
        (egaf-set app :queue-open nil)
        (egaf-set app :player-tab tab)
        (egaf-set app :player-open t)))))

(defun egaf-podcast--shortcuts ()
  "Return keyboard shortcuts alist for `egaf-podcast' buffers."
  (list
   (cons "SPC" (lambda (a)
                 (egaf-podcast-api-toggle-play
                  (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a)
                 (egaf-podcast-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (- (float egaf-podcast-seek-backward-seconds)))))
   (cons "]"   (lambda (a)
                 (egaf-podcast-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (float egaf-podcast-seek-forward-seconds))))
   (cons "-"   (lambda (a)
                 (egaf-podcast-api-adjust-volume
                  (egaf-untracked (egaf-get a :client)) a -5)))
   (cons "="   (lambda (a)
                 (egaf-podcast-api-adjust-volume
                  (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "+"   (lambda (a)
                 (egaf-podcast-api-adjust-volume
                  (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "{"   (lambda (a)
                 (egaf-podcast-api-step-chapter
                  (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "}"   (lambda (a)
                 (egaf-podcast-api-step-chapter
                  (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "A"   (lambda (a)
                 (egaf-update a :audio-popover-open #'not)))
   (cons "n"   (lambda (a)
                 (egaf-podcast-api-step
                  (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a)
                 (egaf-podcast-api-step
                  (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "v"   (lambda (a)
                 (egaf-podcast-api-cycle-speed
                  (egaf-untracked (egaf-get a :client)) a)))
   (cons "e"   (lambda (a)
                 (let ((open (not (egaf-untracked (egaf-get a :player-open)))))
                   (when open
                     (when-let* ((ep (egaf-untracked
                                      (egaf-get a :current-episode))))
                       (egaf-podcast-api-load-episode-extras
                        (egaf-untracked (egaf-get a :client)) a ep)))
                   (egaf-set a :player-open open))))
   (cons "s"   (lambda (a) (egaf-podcast--open-player-tab a 'shownotes)))
   (cons "l"   (lambda (a) (egaf-podcast--open-player-tab a 'transcript)))
   (cons "u"   (lambda (a)
                 (egaf-update a :queue-open #'not)))
   (cons "/"   (lambda (a) (egaf-focus a 'pod-search-input)))
   (cons "t"   #'egaf-podcast--cycle-theme)
   (cons "F"   #'egaf-podcast--cycle-font)
   (cons "g"   (lambda (a)
                 (let ((cl (egaf-untracked (egaf-get a :client))))
                   (egaf-podcast-api-clear-cache cl)
                   (egaf-podcast-api-load-home cl a t))))
   (cons "1"   (lambda (a) (egaf-podcast-ui--select-nav a 'discover)))
   (cons "2"   (lambda (a) (egaf-podcast-ui--select-nav a 'subscriptions)))
   (cons "3"   (lambda (a) (egaf-podcast-ui--select-nav a 'profile)))))

(egaf-defapp egaf-podcast
  :doc "Open the account-free open-protocol GPU podcast client inside Emacs."
  :buffer "*egaf-podcast*"
  :width 1240 :height 800
  :palette (egaf-podcast-ui-palette egaf-podcast-default-theme)
  :typography :font-preset
  :persist (list :keys '(:theme :font-preset :directory-country :sub-sort
                         :playback-speed :volume :muted :trim-silence
                         :voice-boost :tx-auto-follow :podcast-prefs)
                 :file (lambda ()
                         (unless (or noninteractive
                                     (and (boundp 'egfx-default-backend)
                                          (eq egfx-default-backend 'mock)))
                           (expand-file-name "state.el" egaf-podcast-state-dir))))
  :keymap egaf-podcast-map
  :actions (egaf-podcast--actions)
  :queries (egaf-podcast--queries)
  :bookmark-make #'egaf-podcast--bookmark-make
  :bookmark-jump #'egaf-podcast--bookmark-jump
  :state #'egaf-podcast--initial-state
  :render #'egaf-podcast-ui-render
  :on-mount #'egaf-podcast--on-mount
  :on-unmount #'egaf-podcast--on-unmount
  :on-escape #'egaf-podcast--on-escape
  :poll (list :interval egaf-podcast-poll-interval
              :immediate t :background t
              :fn #'egaf-podcast--poll)
  :shortcuts (egaf-podcast--shortcuts))

(defun egaf-podcast--sidebar-shortcuts ()
  "Return compact keyboard shortcuts alist for `egaf-podcast-sidebar'."
  (list
   (cons "SPC" (lambda (a)
                 (egaf-podcast-api-toggle-play
                  (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a)
                 (egaf-podcast-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (- (float egaf-podcast-seek-backward-seconds)))))
   (cons "]"   (lambda (a)
                 (egaf-podcast-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (float egaf-podcast-seek-forward-seconds))))
   (cons "n"   (lambda (a)
                 (egaf-podcast-api-step
                  (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a)
                 (egaf-podcast-api-step
                  (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "v"   (lambda (a)
                 (egaf-podcast-api-cycle-speed
                  (egaf-untracked (egaf-get a :client)) a)))
   (cons "A"   (lambda (a)
                 (egaf-update a :audio-popover-open #'not)))
   (cons "t"   #'egaf-podcast--cycle-theme)
   (cons "F"   #'egaf-podcast--cycle-font)))

(egaf-defapp egaf-podcast-sidebar
  :doc "Toggle the compact docked podcast mini-player sidebar."
  :buffer "*egaf-podcast-sidebar*"
  :side 'right :side-width 36 :toggle t
  :palette (egaf-podcast-ui-palette egaf-podcast-default-theme)
  :typography :font-preset
  :keymap egaf-podcast-map
  :state #'egaf-podcast--initial-state
  :render #'egaf-podcast-ui-render-sidebar
  :on-mount #'egaf-podcast--on-mount-sidebar
  :on-unmount #'egaf-podcast--on-unmount
  :on-escape #'egaf-podcast--on-escape
  :poll (list :interval egaf-podcast-poll-interval
              :immediate nil :fn #'egaf-podcast--poll)
  :shortcuts (egaf-podcast--sidebar-shortcuts))

(provide 'egaf-podcast)
;;; egaf-podcast.el ends here
