;;; egaf-xyz.el --- Xiaoyuzhou FM podcast desktop GUI client -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.2
;; URL: https://github.com/emacs-gfx/egaf-xyz
;; Package-Requires: ((emacs "29.1") (egfx "0.2.28") (egaf "0.1.22"))
;; Keywords: multimedia, applications, podcast, ui, egaf
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Xiaoyuzhou FM (`小宇宙') native GPU desktop podcast client built declaratively
;; on `egaf' and `egfx' for stock GNU Emacs 29.1+.
;;
;; Combines official Web QR login and one-click macOS Xiaoyuzhou App container
;; credential import with subscription inbox updates, discovery & editor's
;; picks, top charts (`最热榜' / `锋芒榜' / `新星榜'), full paginated podcast
;; histories, cloud playback queue & cross-device second-level resume progress
;; sync, variable-speed `mpv' playback, high-energy clap markers (`精彩时间点'),
;; clickable Shownotes chapter timestamps, official + Whisper timestamped
;; transcripts, and `org-mode' timestamp note links.
;;
;; Public API
;;
;; Load this package with (require 'egaf-xyz).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-xyz-default-theme
;; Default visual theme (`emacs' following Emacs theme, `xyz-light', or `xyz-dark').
;;
;; Variable: egaf-xyz-default-font
;; Default typography preset (`wenkai', `editorial', `modern-round', `classic-kai', `sarasa-geek', or `system').
;;
;; Variable: egaf-xyz-font-presets
;; Alist of built-in and user-extensible CJK/Latin font combinations for `egaf-xyz'.
;;
;; Variable: egaf-xyz-subscription-icon-size
;; Logical `1x dp' cover icon size for the top subscription strip on `订阅' (default 48.0).
;;
;; Variable: egaf-xyz-poll-interval
;; Polling interval in seconds for synchronizing live `mpv' playback state.
;;
;; Variable: egaf-xyz-state-dir
;; Local directory storing Xiaoyuzhou session credentials, queue, and cache index.
;;
;; Variable: egaf-xyz-download-dir
;; Default directory for local offline podcast episode downloads.
;;
;; Variable: egaf-xyz-node-program
;; Node.js 18+ executable name or path used for the built-in Xiaoyuzhou worker.
;;
;; Variable: egaf-xyz-mpv-program
;; `mpv' executable name or path used for background podcast playback.
;;
;; Variable: egaf-xyz-seek-backward-seconds
;; Seconds rewound by `egaf-xyz-seek-backward' (default 15).
;;
;; Variable: egaf-xyz-seek-forward-seconds
;; Seconds advanced by `egaf-xyz-seek-forward' (default 30).
;;
;; Variable: egaf-xyz-transcribe-command
;; Optional external Whisper command list or function generating `.md'/`.srt' transcripts.
;;
;; Variable: egaf-xyz-mode-line-max-width
;; Maximum character width of the `egaf-xyz-mode-line-mode' indicator.
;;
;; Variable: egaf-xyz-mode-line-show-transcript
;; Show active transcript snippet inside `egaf-xyz-mode-line-mode'.
;;
;; Variable: egaf-xyz-map
;; User-customizable sparse keymap for `egaf-xyz' buffers.
;;
;; Hook: egaf-xyz-state-change-hook
;; Normal hook run with `(APP)' when episode, play state, or transcript changes.
;;
;; Hook: egaf-xyz-episode-change-hook
;; Abnormal hook run with `(EPISODE-PLIST)' whenever the active episode changes.
;;
;; Function: egaf-xyz ()
;; Open the Xiaoyuzhou FM GPU desktop podcast client inside Emacs.
;;;###autoload (autoload 'egaf-xyz "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-sidebar ()
;; Toggle the compact docked Xiaoyuzhou FM mini-player sidebar.
;;;###autoload (autoload 'egaf-xyz-sidebar "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-dispatch ()
;; Open the Magit-style `transient' Xiaoyuzhou FM control panel from any buffer.
;;;###autoload (autoload 'egaf-xyz-dispatch "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-app (&optional ensure)
;; Return live `egaf-xyz' `egaf-app' (or start headlessly when ENSURE is t).
;;;###autoload (autoload 'egaf-xyz-app "egaf-xyz" nil nil)
;;
;; Function: egaf-xyz-current-episode (&optional app)
;; Return pure-data plist snapshot of the active Xiaoyuzhou episode, or nil.
;;;###autoload (autoload 'egaf-xyz-current-episode "egaf-xyz" nil nil)
;;
;; Function: egaf-xyz-current-transcript-line (&optional app)
;; Return pure-data plist for the active transcript segment, or nil.
;;;###autoload (autoload 'egaf-xyz-current-transcript-line "egaf-xyz" nil nil)
;;
;; Function: egaf-xyz-queue (&optional app)
;; Return list of episode plists in the active Xiaoyuzhou playback queue.
;;;###autoload (autoload 'egaf-xyz-queue "egaf-xyz" nil nil)
;;
;; Function: egaf-xyz-subscriptions (&optional app)
;; Return list of subscribed podcast plists loaded in `egaf-xyz'.
;;;###autoload (autoload 'egaf-xyz-subscriptions "egaf-xyz" nil nil)
;;
;; Function: egaf-xyz-mode-line-mode (&optional arg)
;; Toggle live clickable Xiaoyuzhou podcast progress in `global-mode-string'.
;;;###autoload (autoload 'egaf-xyz-mode-line-mode "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-shownotes-buffer ()
;; Project current episode Shownotes into native `*Xiaoyuzhou Shownotes*' (`RET' seeks).
;;;###autoload (autoload 'egaf-xyz-shownotes-buffer "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-transcript-buffer ()
;; Project timestamped transcript into native `*Xiaoyuzhou Transcript*' (`RET' seeks).
;;;###autoload (autoload 'egaf-xyz-transcript-buffer "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-copy-timestamp ()
;; Copy current episode URL/timestamp reference to `kill-ring'.
;;;###autoload (autoload 'egaf-xyz-copy-timestamp "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-org-insert-link (&optional no-quote)
;; Insert an Org `xyz:' episode timestamp link at point.
;;;###autoload (autoload 'egaf-xyz-org-insert-link "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-org-open-link (path)
;; Follow an Org `xyz:' link PATH (`episode:<eid>@<sec>' or `podcast:<pid>').
;;
;; Function: egaf-xyz-play-pause ()
;; Toggle Xiaoyuzhou playback globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-xyz-play-pause "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-play ()
;; Start or resume Xiaoyuzhou playback idempotently.
;;;###autoload (autoload 'egaf-xyz-play "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-pause ()
;; Pause Xiaoyuzhou playback idempotently if currently playing.
;;;###autoload (autoload 'egaf-xyz-pause "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-next ()
;; Skip to the next episode in the Xiaoyuzhou queue.
;;;###autoload (autoload 'egaf-xyz-next "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-prev ()
;; Return to the previous episode in the Xiaoyuzhou queue.
;;;###autoload (autoload 'egaf-xyz-prev "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-seek (seconds &optional relative)
;; Seek Xiaoyuzhou playback to SECONDS (or by delta when RELATIVE is non-nil).
;;;###autoload (autoload 'egaf-xyz-seek "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-seek-backward ()
;; Rewind playback by `egaf-xyz-seek-backward-seconds' (default 15s).
;;;###autoload (autoload 'egaf-xyz-seek-backward "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-seek-forward ()
;; Advance playback by `egaf-xyz-seek-forward-seconds' (default 30s).
;;;###autoload (autoload 'egaf-xyz-seek-forward "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-set-volume (percent)
;; Set Xiaoyuzhou playback volume to PERCENT (`0..100').
;;;###autoload (autoload 'egaf-xyz-set-volume "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-set-speed (speed)
;; Set Xiaoyuzhou podcast playback speed multiplier SPEED (`0.5..3.0').
;;;###autoload (autoload 'egaf-xyz-set-speed "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-set-font (preset)
;; Switch `egaf-xyz' typography to font combination PRESET.
;;;###autoload (autoload 'egaf-xyz-set-font "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-set-sleep-timer (&optional mode)
;; Configure sleep timer MODE (`nil', `after-episode', or minutes integer).
;;;###autoload (autoload 'egaf-xyz-set-sleep-timer "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-favorite-current ()
;; Toggle favorite bookmark status on the currently active episode.
;;;###autoload (autoload 'egaf-xyz-favorite-current "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-clap-current ()
;; Mark the current playback timestamp as a high-energy moment (`精彩时间点').
;;;###autoload (autoload 'egaf-xyz-clap-current "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-play-url (url-or-eid)
;; Play any Xiaoyuzhou episode URL or 24-hex EID directly (works without login).
;;;###autoload (autoload 'egaf-xyz-play-url "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-play-inbox ()
;; Play the newest episode from the user's subscription inbox.
;;;###autoload (autoload 'egaf-xyz-play-inbox "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-goto (view)
;; Open or focus `egaf-xyz' GUI at VIEW (`discover', `subscriptions', `profile', etc.).
;;;###autoload (autoload 'egaf-xyz-goto "egaf-xyz" nil t)
;;
;; Function: egaf-xyz-quit ()
;; Flush playback progress, stop background `mpv', and close `egaf-xyz' buffers.
;;;###autoload (autoload 'egaf-xyz-quit "egaf-xyz" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    (file-truename load-file-name))
                               (locate-library "egaf-xyz")
                               buffer-file-name))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-xyz-api)
(require 'egaf-xyz-dom)
(require 'egaf-xyz-ui)
(require 'egaf-xyz-emacs)

(defgroup egaf-xyz nil
  "Xiaoyuzhou FM podcast desktop GUI client on EGAF."
  :group 'egaf
  :prefix "egaf-xyz-")

(defcustom egaf-xyz-default-theme 'emacs
  "Default visual theme for `egaf-xyz'.
Defaults to `emacs' (OKLCH single-hue host theme); also supports
`xyz-light' and `xyz-dark' Xiaoyuzhou cyan-blue palettes."
  :type '(choice (const :tag "Emacs Host Theme" emacs)
                 (const :tag "Xiaoyuzhou Daylight" xyz-light)
                 (const :tag "Xiaoyuzhou Deep Cosmos" xyz-dark))
  :group 'egaf-xyz)

(defcustom egaf-xyz-font-presets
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
  "Curated CJK/Latin typography combinations available in `egaf-xyz'.
Each entry is `(SYMBOL :label NAME :short SHORT :desc DESC :sans STACK
:num NUM-STACK :mono MONO-STACK)'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf-xyz)

(defcustom egaf-xyz-default-font 'wenkai
  "Default typography preset symbol from `egaf-xyz-font-presets'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "人文宋体 (Georgia × 思源宋体)" editorial)
                 (const :tag "现代几何 (Avenir Next × 思源黑体)" modern-round)
                 (const :tag "书卷雅楷 (Baskerville × 楷体)" classic-kai)
                 (const :tag "极客更纱 (JetBrains Mono × 更纱黑体)" sarasa-geek)
                 (const :tag "系统原生 (跟随系统默认 UI 字体)" system)
                 symbol)
  :group 'egaf-xyz)

(defcustom egaf-xyz-subscription-icon-size 48.0
  "Logical `1x dp' cover icon size for the top subscription strip on `订阅'."
  :type 'number
  :group 'egaf-xyz)

(defcustom egaf-xyz-poll-interval 2.0
  "Polling interval in seconds for synchronizing live `mpv' playback state."
  :type 'number
  :group 'egaf-xyz)

(defcustom egaf-xyz-state-dir (locate-user-emacs-file "egaf-xyz")
  "Local directory storing Xiaoyuzhou credentials, queue, and cache."
  :type 'directory
  :group 'egaf-xyz)

(defcustom egaf-xyz-download-dir "~/Music/小宇宙"
  "Default directory for local offline podcast episode downloads."
  :type 'directory
  :group 'egaf-xyz)

(defcustom egaf-xyz-node-program "node"
  "Optional Node.js 18+ executable path (e.g. `node.exe' or `node').
Leave as `\"node\"' for zero-config discovery or EGAF's managed portable
runtime (`M-x egaf-nodejs-install')."
  :type 'string
  :group 'egaf-xyz)

(defcustom egaf-xyz-mpv-program "mpv"
  "`mpv' executable name or path for background podcast playback."
  :type 'string
  :group 'egaf-xyz)

(defcustom egaf-xyz-seek-backward-seconds 15
  "Seconds rewound by `egaf-xyz-seek-backward' and `-15s' button."
  :type 'integer
  :group 'egaf-xyz)

(defcustom egaf-xyz-seek-forward-seconds 30
  "Seconds advanced by `egaf-xyz-seek-forward' and `+30s' button."
  :type 'integer
  :group 'egaf-xyz)

(defcustom egaf-xyz-transcribe-command nil
  "Optional Whisper command template or function for episodes lacking text.
May be nil (auto-detect installed transcription runner if available), a list of
strings where `{eid}' and `{out}' are substituted, or a function
`(lambda (eid out-dir episode-plist) -> command-list)'."
  :type '(choice (const :tag "Auto-detect" nil)
                 (repeat string)
                 function)
  :group 'egaf-xyz)

(defun egaf-xyz--initial-state ()
  "Construct initial reactive state plist for `egaf-xyz'."
  (list :client (egaf-xyz-client-create)
        :theme egaf-xyz-default-theme
        :font-preset egaf-xyz-default-font
        :logged-in nil
        :has-mac-container nil
        :account nil
        :user-stats nil
        :mileage-tab 'total
        :mileage-total nil
        :mileage-total-more nil
        :mileage-loading nil
        :mileage-30d nil
        :mileage-7d nil
        :mileage-expanded nil
        :stickers nil
        :stickers-total 0
        :stickers-expanded nil
        :categories nil
        :nav 'discover
        :nav-history nil
        :history nil
        :history-more nil
        :history-loading nil
        :discover-sub 'picks
        :discover-cat "全部"
        :discover-cat-id nil
        :category-tab 'hot
        :category-podcasts nil
        :category-episodes nil
        :category-more nil
        :category-loading nil
        :sub-filter 'all
        :sub-sort 'updated
        :sub-sort-loading nil
        :sub-shelf-expanded nil
        :profile-tab 'history
        :chart-tab 'hot
        :table-filter ""
        :search-draft ""
        :search-query ""
        :search-tab 'episodes
        :search-episodes nil
        :search-podcasts nil
        :search-history nil
        :search-loading nil
        :inbox nil
        :inbox-more nil
        :inbox-loading nil
        :discover-episodes nil
        :discover-podcasts nil
        :editor-picks nil
        :listener-picks nil
        :chart-hot nil
        :chart-trending nil
        :chart-new-star nil
        :subscriptions nil
        :favorites nil
        :favorites-more nil
        :favorites-loading nil
        :history-loaded nil
        :downloads nil
        :downloading-eid nil
        :podcast-detail nil
        :detail-loading nil
        :queue nil
        :current-episode nil
        :selected-eid nil
        :play-state 'idle
        :pos-sec 0.0
        :dur-sec 0.0
        :playback-speed 1.0
        :volume 75.0
        :sleep-mode nil
        :claps nil
        :clap-bins nil
        :transcript-lines nil
        :transcript-status 'idle
        :player-open nil
        :player-tab 'shownotes
        :notes-open nil
        :notes-tab 'notes
        :queue-open nil
        :comments-open nil
        :comments-episode nil
        :comments-order "HOT"
        :comments-list nil
        :comments-total 0
        :comments-more nil
        :comments-loading nil
        :comment-draft ""
        :comment-reply-target nil
        :mobile-nav-open nil
        :login-open nil
        :login-tab 'qr
        :login-token ""
        :login-qr-id nil
        :login-qr-path nil
        :login-status nil
        :loading t))

(defun egaf-xyz--on-mount (app)
  "Hydrate live Xiaoyuzhou home data and playback status after APP mounts."
  (egaf-xyz-ui-apply-style app nil nil)
  (egaf-xyz-api-load-home (egaf-untracked (egaf-get app :client)) app))

(defun egaf-xyz--on-mount-sidebar (app)
  "Hydrate lightweight local queue and live playback status for sidebar APP."
  (egaf-xyz-ui-apply-style app nil nil)
  (egaf-xyz-api-hydrate-local (egaf-untracked (egaf-get app :client)) app))

(defun egaf-xyz--on-unmount (app)
  "Flush progress, cancel workers, and stop `mpv' when no session remains."
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (egaf-xyz-api--record-progress cl app t)
    (egaf-xyz-api-cancel-all cl)
    (when (and (not (bound-and-true-p egaf-xyz--quitting))
               (not (bound-and-true-p egaf-xyz-mode-line-mode))
               (null (egaf-app-find 'egaf-xyz))
               (null (egaf-app-find 'egaf-xyz-sidebar)))
      (egaf-xyz-api-quit-mpv cl))))

(defun egaf-xyz--poll (app done)
  "Visibility-aware async poller for `mpv' podcast playback progress."
  (egaf-xyz-api-poll-status (egaf-untracked (egaf-get app :client)) app done))

(defun egaf-xyz--cycle-theme (app)
  "Cycle theme across `emacs', `xyz-light', and `xyz-dark'."
  (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                ('emacs     'xyz-light)
                ('xyz-light 'xyz-dark)
                (_          'emacs))))
    (egaf-xyz-ui-apply-style app next nil)
    (egaf-xyz-api-save-local-queue app)))

(defun egaf-xyz--cycle-font (app)
  "Cycle typography across `egaf-xyz-font-presets'."
  (let* ((keys (mapcar #'car egaf-xyz-font-presets))
         (cur (egaf-untracked (egaf-get app :font-preset)))
         (pos (or (cl-position cur keys :test #'eq) 0))
         (next (nth (mod (1+ pos) (max 1 (length keys))) keys))
         (meta (alist-get next egaf-xyz-font-presets)))
    (egaf-xyz-ui-apply-style app nil next)
    (egaf-xyz-api-save-local-queue app)
    (egaf-xyz-api-notify
     app (format "字体组合：%s（%s）"
                 (or (plist-get meta :label) next)
                 (or (plist-get meta :desc) ""))
     'info 1.8)))

(defun egaf-xyz--on-escape (app)
  "Dismiss topmost Xiaoyuzhou modal, drawer, or full-screen episode player."
  (cond
   ((egaf-untracked (egaf-get app :login-open))
    (egaf-xyz-api-qr-cancel (egaf-untracked (egaf-get app :client)))
    (egaf-set app :login-open nil)
    t)
   ((egaf-untracked (egaf-get app :comments-open))
    (egaf-batch
      (egaf-set app :comments-open nil)
      (egaf-set app :comment-reply-target nil))
    t)
   ((egaf-untracked (egaf-get app :queue-open))
    (egaf-set app :queue-open nil)
    t)
   ((egaf-untracked (egaf-get app :notes-open))
    (egaf-set app :notes-open nil)
    t)
   ((egaf-untracked (egaf-get app :player-open))
    (egaf-set app :player-open nil)
    t)
   ((egaf-untracked (egaf-get app :mobile-nav-open))
    (egaf-set app :mobile-nav-open nil)
    t)
   ((and (eq (egaf-untracked (egaf-get app :nav)) 'discover)
         (egaf-untracked (egaf-get app :discover-cat-id)))
    (egaf-batch
      (egaf-set app :discover-cat "全部")
      (egaf-set app :discover-cat-id nil))
    t)
   ((and (memq (egaf-untracked (egaf-get app :nav)) '(podcast-detail search))
         (egaf-untracked (egaf-get app :nav-history)))
    (egaf-xyz-ui--go-back app)
    t)
   (t nil)))

(defun egaf-xyz--open-player-tab (app tab)
  "Open full-screen episode player on TAB (or collapse if already active)."
  (let ((open (egaf-untracked (egaf-get app :player-open)))
        (cur-tab (egaf-untracked (egaf-get app :player-tab)))
        (cl (egaf-untracked (egaf-get app :client)))
        (ep (egaf-untracked (egaf-get app :current-episode))))
    (if (and open (eq cur-tab tab))
        (egaf-set app :player-open nil)
      (when ep
        (egaf-xyz-api-load-episode-extras cl app ep)
        (when (eq tab 'comments)
          (egaf-xyz-api-load-comments cl app ep nil t)))
      (egaf-batch
        (egaf-set app :queue-open nil)
        (egaf-set app :player-tab tab)
        (egaf-set app :player-open t)))))

(defun egaf-xyz--shortcuts ()
  "Return keyboard shortcuts alist for `egaf-xyz' buffers."
  (list
   (cons "SPC" (lambda (a)
                 (egaf-xyz-api-toggle-play (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a)
                 (egaf-xyz-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (- (float egaf-xyz-seek-backward-seconds)))))
   (cons "]"   (lambda (a)
                 (egaf-xyz-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (float egaf-xyz-seek-forward-seconds))))
   (cons "-"   (lambda (a)
                 (egaf-xyz-api-adjust-volume (egaf-untracked (egaf-get a :client)) a -5)))
   (cons "="   (lambda (a)
                 (egaf-xyz-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "+"   (lambda (a)
                 (egaf-xyz-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "n"   (lambda (a)
                 (egaf-xyz-api-step (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a)
                 (egaf-xyz-api-step (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "v"   (lambda (a)
                 (egaf-xyz-api-cycle-speed (egaf-untracked (egaf-get a :client)) a)))
   (cons "e"   (lambda (a)
                 (let ((open (not (egaf-untracked (egaf-get a :player-open)))))
                   (when open
                     (when-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
                       (egaf-xyz-api-load-episode-extras
                        (egaf-untracked (egaf-get a :client)) a ep)))
                   (egaf-set a :player-open open))))
   (cons "s"   (lambda (a) (egaf-xyz--open-player-tab a 'shownotes)))
   (cons "l"   (lambda (a) (egaf-xyz--open-player-tab a 'transcript)))
   (cons "c"   (lambda (a) (egaf-xyz--open-player-tab a 'comments)))
   (cons "u"   (lambda (a)
                 (egaf-update a :queue-open #'not)))
   (cons "/"   (lambda (a) (egaf-focus a 'xyz-search-input)))
   (cons "t"   #'egaf-xyz--cycle-theme)
   (cons "F"   #'egaf-xyz--cycle-font)
   (cons "g"   (lambda (a)
                 (let ((cl (egaf-untracked (egaf-get a :client))))
                   (egaf-xyz-api-clear-cache cl)
                   (egaf-xyz-api-load-home cl a))))
   (cons "1"   (lambda (a) (egaf-xyz-ui--select-nav a 'discover)))
   (cons "2"   (lambda (a) (egaf-xyz-ui--select-nav a 'subscriptions)))
   (cons "3"   (lambda (a) (egaf-xyz-ui--select-nav a 'profile)))))

(egaf-defapp egaf-xyz
  :doc "Open the Xiaoyuzhou FM GPU desktop podcast client inside Emacs."
  :buffer "*egaf-xyz*"
  :width 1240 :height 800
  :palette (egaf-xyz-ui-palette egaf-xyz-default-theme)
  :typography :font-preset
  :persist (list :keys '(:theme :font-preset :sub-sort :playback-speed :volume)
                 :file (lambda ()
                         (unless (or noninteractive
                                     (and (boundp 'egfx-default-backend)
                                          (eq egfx-default-backend 'mock)))
                           (expand-file-name "state.el" egaf-xyz-state-dir))))
  :keymap egaf-xyz-map
  :actions (egaf-xyz--actions)
  :queries (egaf-xyz--queries)
  :bookmark-make #'egaf-xyz--bookmark-make
  :bookmark-jump #'egaf-xyz--bookmark-jump
  :state #'egaf-xyz--initial-state
  :render #'egaf-xyz-ui-render
  :on-mount #'egaf-xyz--on-mount
  :on-unmount #'egaf-xyz--on-unmount
  :on-escape #'egaf-xyz--on-escape
  :poll (list :interval egaf-xyz-poll-interval
              :immediate t :background t
              :fn #'egaf-xyz--poll)
  :shortcuts (egaf-xyz--shortcuts))

(defun egaf-xyz--sidebar-shortcuts ()
  "Return compact keyboard shortcuts alist for `egaf-xyz-sidebar'."
  (list
   (cons "SPC" (lambda (a)
                 (egaf-xyz-api-toggle-play (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a)
                 (egaf-xyz-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (- (float egaf-xyz-seek-backward-seconds)))))
   (cons "]"   (lambda (a)
                 (egaf-xyz-api-seek-relative
                  (egaf-untracked (egaf-get a :client)) a
                  (float egaf-xyz-seek-forward-seconds))))
   (cons "n"   (lambda (a)
                 (egaf-xyz-api-step (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a)
                 (egaf-xyz-api-step (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "v"   (lambda (a)
                 (egaf-xyz-api-cycle-speed (egaf-untracked (egaf-get a :client)) a)))
   (cons "t"   #'egaf-xyz--cycle-theme)
   (cons "F"   #'egaf-xyz--cycle-font)))

(egaf-defapp egaf-xyz-sidebar
  :doc "Toggle the compact docked Xiaoyuzhou FM mini-player sidebar."
  :buffer "*egaf-xyz-sidebar*"
  :side 'right :side-width 36 :toggle t
  :palette (egaf-xyz-ui-palette egaf-xyz-default-theme)
  :typography :font-preset
  :keymap egaf-xyz-map
  :state #'egaf-xyz--initial-state
  :render #'egaf-xyz-ui-render-sidebar
  :on-mount #'egaf-xyz--on-mount-sidebar
  :on-unmount #'egaf-xyz--on-unmount
  :on-escape #'egaf-xyz--on-escape
  :poll (list :interval egaf-xyz-poll-interval :immediate nil :fn #'egaf-xyz--poll)
  :shortcuts (egaf-xyz--sidebar-shortcuts))

(provide 'egaf-xyz)
;;; egaf-xyz.el ends here
