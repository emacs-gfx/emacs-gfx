;;; egaf-ncm.el --- NetEase Cloud Music 3.x GUI client for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <kinneyzhang666@gmail.com>
;; Version: 0.1.12
;; Package-Requires: ((emacs "29.1") (egfx "0.2.28") (egaf "0.1.22"))
;; Keywords: multimedia, applications, ui, egaf

;;; Commentary:
;; NetEase Cloud Music 3.x desktop GUI client built on `egaf' and `egfx'.
;; Reproduces the macOS NetEase 3.1 workspace (left sidebar, top search bar,
;; home bento & editorial posters, featured tabs & charts, podcast tuner,
;; playlist/liked/recent track tables, slide-over play queue drawer, bottom
;; 76px vinyl player bar, and full-screen black vinyl synced lyrics) backed
;; by live NetEase APIs and non-blocking `mpv' lossless playback.
;;
;; Public API:
;;
;; Variable: egaf-ncm-theme
;; Default visual theme (`emacs' following Emacs theme, `netease-light', or `netease-dark').
;;
;; Variable: egaf-ncm-font-presets
;; Curated CJK x Latin typography presets available in `egaf-ncm'.
;;
;; Variable: egaf-ncm-default-font
;; Default typography preset symbol from `egaf-ncm-font-presets'.
;;
;; Variable: egaf-ncm-poll-interval
;; Polling interval in seconds for syncing live `mpv' playback status.
;;
;; Variable: egaf-ncm-state-dir
;; Local directory storing NetEase session config, playback queue, and search history.
;;
;; Variable: egaf-ncm-download-dir
;; Default directory for local lossless audio downloads.
;;
;; Variable: egaf-ncm-node-program
;; Node.js 18+ executable name or path used for the built-in NetEase worker.
;;
;; Variable: egaf-ncm-mpv-program
;; `mpv' executable name or path used for background lossless audio playback.
;;
;; Variable: egaf-ncm-mode-line-max-width
;; Maximum character width for `egaf-ncm-mode-line-mode'.
;;
;; Variable: egaf-ncm-mode-line-show-lyric
;; Show active lyric snippet inside `egaf-ncm-mode-line-mode'.
;;
;; Variable: egaf-ncm-map
;; User-customizable sparse keymap for `egaf-ncm' buffers.
;;
;; Variable: egaf-ncm-dom-confirm-destructive
;; Non-nil prompts before deleting local audio files or user playlists.
;;
;; Hook: egaf-ncm-state-change-hook
;; Run with `(APP)' when track, play state, or active lyric changes.
;;
;; Hook: egaf-ncm-track-change-hook
;; Run with `(SONG-PLIST)' whenever the active NetEase track changes.
;;
;; Function: egaf-ncm ()
;; Open the NetEase Cloud Music 3.x GPU desktop client inside Emacs.
;;;###autoload (autoload 'egaf-ncm "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-sidebar ()
;; Toggle the compact docked NetEase Cloud Music mini-player sidebar.
;;;###autoload (autoload 'egaf-ncm-sidebar "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-dispatch ()
;; Open the Magit-style `transient' NetEase control panel from any buffer.
;;;###autoload (autoload 'egaf-ncm-dispatch "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-app (&optional ensure)
;; Return live `egaf-ncm' `egaf-app' (or start headlessly when ENSURE is t).
;;;###autoload (autoload 'egaf-ncm-app "egaf-ncm" nil nil)
;;
;; Function: egaf-ncm-current-song (&optional app)
;; Return pure-data plist snapshot of the active NetEase track, or nil.
;;;###autoload (autoload 'egaf-ncm-current-song "egaf-ncm" nil nil)
;;
;; Function: egaf-ncm-current-lyric (&optional app)
;; Return pure-data plist for the currently active lyric line, or nil.
;;;###autoload (autoload 'egaf-ncm-current-lyric "egaf-ncm" nil nil)
;;
;; Function: egaf-ncm-queue (&optional app)
;; Return list of song plists in the active NetEase playback queue.
;;;###autoload (autoload 'egaf-ncm-queue "egaf-ncm" nil nil)
;;
;; Function: egaf-ncm-playlists (&optional app)
;; Return deduplicated list of personal, recommended, and chart playlists.
;;;###autoload (autoload 'egaf-ncm-playlists "egaf-ncm" nil nil)
;;
;; Function: egaf-ncm-mode-line-mode (&optional arg)
;; Toggle live clickable playback status and lyrics in `mode-line'.
;;;###autoload (autoload 'egaf-ncm-mode-line-mode "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-copy-lyric (&optional full)
;; Copy current lyric line (or full bilingual lyrics with `C-u') to `kill-ring'.
;;;###autoload (autoload 'egaf-ncm-copy-lyric "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-lyrics-buffer ()
;; Open timestamped bilingual lyrics in `*NetEase Lyrics*' (`RET' seeks line).
;;;###autoload (autoload 'egaf-ncm-lyrics-buffer "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-org-insert-link (&optional no-lyric)
;; Insert an Org `netease:' song link at the current playback timestamp.
;;;###autoload (autoload 'egaf-ncm-org-insert-link "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-org-open-link (path)
;; Follow an Org `netease:' link PATH to play and seek in `egaf-ncm'.
;;
;; Function: egaf-ncm-play-pause ()
;; Toggle NetEase playback globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-ncm-play-pause "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play ()
;; Start or resume NetEase playback idempotently.
;;;###autoload (autoload 'egaf-ncm-play "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-pause ()
;; Pause NetEase playback idempotently if currently playing.
;;;###autoload (autoload 'egaf-ncm-pause "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-quit ()
;; Stop playback, exit the background `mpv' process, and close `egaf-ncm'.
;;;###autoload (autoload 'egaf-ncm-quit "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-next ()
;; Skip to the next NetEase track globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-ncm-next "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-prev ()
;; Return to the previous NetEase track globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-ncm-prev "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-seek (seconds &optional relative)
;; Seek NetEase playback to SECONDS (or by delta when RELATIVE is non-nil).
;;;###autoload (autoload 'egaf-ncm-seek "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-volume (percent)
;; Set NetEase playback volume to PERCENT (`0..100').
;;;###autoload (autoload 'egaf-ncm-set-volume "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-speed (speed)
;; Set NetEase playback speed multiplier SPEED (`0.5..2.0').
;;;###autoload (autoload 'egaf-ncm-set-speed "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-eq (preset)
;; Apply equalizer PRESET (`flat', `pop', `rock', `vocal', `bass', `classic').
;;;###autoload (autoload 'egaf-ncm-set-eq "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-quality (level)
;; Set preferred audio quality LEVEL (`standard', `exhigh', `lossless', `hires').
;;;###autoload (autoload 'egaf-ncm-set-quality "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-font (preset)
;; Switch `egaf-ncm' typography to font combination PRESET.
;;;###autoload (autoload 'egaf-ncm-set-font "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-repeat (mode)
;; Set repeat/shuffle MODE (`list', `single', `shuffle', or `off').
;;;###autoload (autoload 'egaf-ncm-set-repeat "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-set-sleep-timer (&optional mode)
;; Configure sleep timer MODE (`nil', `after-track', or minutes integer).
;;;###autoload (autoload 'egaf-ncm-set-sleep-timer "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-like-current ()
;; Toggle red-heart like status on the currently active NetEase track.
;;;###autoload (autoload 'egaf-ncm-like-current "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play-song (id-or-query)
;; Play NetEase song directly by numeric ID or search keyword ID-OR-QUERY.
;;;###autoload (autoload 'egaf-ncm-play-song "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play-playlist (id-or-name)
;; Play NetEase playlist directly by numeric ID or substring name ID-OR-NAME.
;;;###autoload (autoload 'egaf-ncm-play-playlist "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play-daily ()
;; Load and play today's NetEase Daily Recommendations (`每日推荐').
;;;###autoload (autoload 'egaf-ncm-play-daily "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play-liked ()
;; Load and play the user's Liked Music (`我喜欢的音乐').
;;;###autoload (autoload 'egaf-ncm-play-liked "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-play-fm ()
;; Load and play Private Roaming FM (`私人漫游').
;;;###autoload (autoload 'egaf-ncm-play-fm "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-goto (view)
;; Open or focus `egaf-ncm' GUI at VIEW (`home', `liked', `settings', `lyrics', etc.).
;;;###autoload (autoload 'egaf-ncm-goto "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-settings ()
;; Open the `egaf-ncm' graphical preferences view.
;;;###autoload (autoload 'egaf-ncm-settings "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-goto-lyrics ()
;; Open `egaf-ncm' GUI directly on the full-screen black-vinyl lyrics view.
;;;###autoload (autoload 'egaf-ncm-goto-lyrics "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-goto-comments ()
;; Open `egaf-ncm' GUI with the current track's comments drawer open.
;;;###autoload (autoload 'egaf-ncm-goto-comments "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-quick-queue ()
;; Jump to any song in the current play queue via `completing-read'.
;;;###autoload (autoload 'egaf-ncm-quick-queue "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-quick-playlist ()
;; Open and play a NetEase playlist via `completing-read'.
;;;###autoload (autoload 'egaf-ncm-quick-playlist "egaf-ncm" nil t)
;;
;; Function: egaf-ncm-quick-search (query)
;; Search NetEase Cloud Music from the minibuffer and open results.
;;;###autoload (autoload 'egaf-ncm-quick-search "egaf-ncm" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (file-truename load-file-name))
                               (locate-library "egaf-ncm")))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-ncm-api)
(require 'egaf-ncm-dom)
(require 'egaf-ncm-ui)
(require 'egaf-ncm-emacs)

(defgroup egaf-ncm nil
  "NetEase Cloud Music 3.x GUI client on EGAF."
  :group 'egaf
  :prefix "egaf-ncm-")

(defcustom egaf-ncm-theme 'emacs
  "Initial visual theme for `egaf-ncm'.
Defaults to `emacs' (follow active Emacs theme); also supports
`netease-light' (1:1 macOS NetEase 3.1) and `netease-dark'."
  :type '(choice (const :tag "原生（跟随 Emacs 主题）" emacs)
                 (const :tag "浅色（网易云亮色）" netease-light)
                 (const :tag "深色（黑胶暗夜）" netease-dark))
  :group 'egaf-ncm)

(defcustom egaf-ncm-font-presets egaf-typography-presets
  "Curated CJK x Latin typography presets available in `egaf-ncm'.
Defaults to `egaf-typography-presets' so all EGAF applications share a unified
high-aesthetic font matrix."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf-ncm)

(defcustom egaf-ncm-default-font 'wenkai
  "Default typography preset symbol from `egaf-ncm-font-presets'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (同步当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 symbol
                 plist)
  :group 'egaf-ncm)

(defcustom egaf-ncm-poll-interval 2.0
  "Polling interval in seconds for synchronizing live `mpv' playback state."
  :type 'number
  :group 'egaf-ncm)

(defcustom egaf-ncm-state-dir (locate-user-emacs-file "egaf-ncm")
  "Local directory storing NetEase session config, queue, and search history."
  :type 'directory
  :group 'egaf-ncm)

(defcustom egaf-ncm-download-dir "~/Music/网易云音乐"
  "Default directory for local lossless audio downloads."
  :type 'directory
  :group 'egaf-ncm)

(defcustom egaf-ncm-node-program "node"
  "Optional Node.js 18+ executable path (e.g. `node.exe' or `node').
Leave as `\"node\"' for zero-config discovery or EGAF's managed portable
runtime (`M-x egaf-nodejs-install')."
  :type 'string
  :group 'egaf-ncm)

(defcustom egaf-ncm-mpv-program "mpv"
  "`mpv' executable name or path for background lossless audio playback."
  :type 'string
  :group 'egaf-ncm)

(defun egaf-ncm--initial-state ()
  "Construct initial reactive state plist for `egaf-ncm'."
  (list :client (egaf-ncm-client-create)
        :theme egaf-ncm-theme
        :font-preset egaf-ncm-default-font
        :nav 'home
        :history nil
        :forward-history nil
        :featured-tab 'pick
        :podcast-cat "全部"
        :pod-fm-idx 1
        :search-draft ""
        :search-query ""
        :search-tab 'songs
        :search-songs nil
        :search-playlists nil
        :search-artists nil
        :search-albums nil
        :search-podcasts nil
        :search-lyrics nil
        :search-offsets nil
        :search-loading nil
        :search-popover-open nil
        :search-history (egaf-ncm-api-read-search-history)
        :hot-searches nil
        :search-suggest nil
        :detail nil
        :detail-tab 'songs
        :detail-filter ""
        :detail-scrolled nil
        :multi-select-on nil
        :selected-song-ids nil
        :artist-albums nil
        :artist-desc nil
        :artist-followed nil
        :my-albums nil
        :my-artists nil
        :my-podcasts nil
        :collections-tab 'albums
        :collections-loading nil
        :rank-tab 'week
        :rank-week nil
        :rank-all nil
        :rank-loading nil
        :comments-open nil
        :comments-song nil
        :comments-hot nil
        :comments-list nil
        :comments-total 0
        :comments-offset 0
        :comments-more nil
        :comments-loading nil
        :comments-error nil
        :comment-draft ""
        :comment-reply-target nil
        :create-pl-open nil
        :create-pl-name ""
        :edit-pl-open nil
        :edit-pl-id nil
        :edit-pl-name ""
        :edit-pl-desc ""
        :collect-song nil
        :collect-batch-songs nil
        :download-progress nil
        :playback-speed 1.0
        :eq-preset 'flat
        :sleep-mode nil
        :banner-idx 0
        :mood-idx 0
        :banners nil
        :playlists nil
        :my-playlists nil
        :charts nil
        :new-songs nil
        :podcasts nil
        :artists nil
        :downloads nil
        :fm-songs nil
        :fm-idx 0
        :account nil
        :liked-ids nil
        :queue nil
        :current-song nil
        :play-state 'idle
        :pos-sec 0.0
        :mpv-pos-sec 0.0
        :dur-sec 206.0
        :volume 70.0
        :audio-quality "lossless"
        :repeat-mode 'list
        :shuffle nil
        :lyric-lines nil
        :lyric-trans nil
        :lyric-roma nil
        :lyric-yrc nil
        :show-lyric-trans t
        :show-lyric-roma nil
        :lyric-offset 0.0
        :lyrics-mode 'vinyl
        :last-lyric-scroll-idx -1
        :cover-ambient-tick 0
        :queue-open nil
        :mobile-nav-open nil
        :lyrics-open nil
        :login-open nil
        :login-tab 'sms
        :login-phone ""
        :login-code ""
        :login-cookie ""
        :login-status nil
        :login-qr-path nil
        :login-qr-key nil
        :sms-cooldown 0
        :selected-song-id nil
        :loading t))

(defun egaf-ncm--on-mount (app)
  "Hydrate live NetEase home data and playback status after APP mounts."
  (egaf-ncm-ui-apply-style app nil nil)
  (egaf-ncm-api-load-home (egaf-untracked (egaf-get app :client)) app))

(defun egaf-ncm--on-mount-sidebar (app)
  "Hydrate lightweight local queue and live playback status for sidebar APP."
  (when-let* ((main (egaf-app-find 'egaf-ncm)))
    (egaf-batch
      (egaf-set app :theme (egaf-untracked (egaf-get main :theme)))
      (egaf-set app :font-preset (egaf-untracked (egaf-get main :font-preset)))))
  (egaf-ncm-ui-apply-style app nil nil)
  (egaf-ncm-api-hydrate-local (egaf-untracked (egaf-get app :client)) app))

(defun egaf-ncm--on-unmount (app)
  "Cancel subprocesses on unmount, and exit `mpv' when no session remains."
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (egaf-ncm-api-cancel-all cl)
    (when (and (not (bound-and-true-p egaf-ncm--quitting))
               (not (bound-and-true-p egaf-ncm-mode-line-mode))
               (null (egaf-app-find 'egaf-ncm))
               (null (egaf-app-find 'egaf-ncm-sidebar)))
      (egaf-ncm-api-quit-mpv cl))))

(defun egaf-ncm--poll (app done)
  "Visibility-aware async poller for `mpv' playback progress."
  (egaf-ncm-api-poll-status (egaf-untracked (egaf-get app :client)) app done))

(defun egaf-ncm--cycle-theme (app)
  "Cycle theme across `netease-light', `netease-dark', and `emacs'."
  (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                ('netease-light 'netease-dark)
                ('netease-dark  'emacs)
                (_              'netease-light))))
    (egaf-ncm-ui-apply-style app next nil)))

(defun egaf-ncm--cycle-font (app)
  "Cycle typography across `egaf-ncm-font-presets'."
  (let* ((entries (or egaf-ncm-font-presets egaf-typography-presets))
         (keys (mapcar #'car entries))
         (raw-cur (egaf-untracked (egaf-get app :font-preset)))
         (cur (if (symbolp raw-cur)
                  (egaf-normalize-typography-id raw-cur)
                nil))
         (pos (cl-position cur keys :test #'eq))
         (next (if pos
                   (nth (mod (1+ pos) (max 1 (length keys))) keys)
                 (car keys)))
         (meta (or (alist-get next entries)
                   (egaf-typography-preset next)))
         (hint (or (plist-get meta :hint) (plist-get meta :desc) "")))
    (egaf-ncm-ui-apply-style app nil next)
    (egaf-ncm-api-notify
     app (if (string-empty-p hint)
             (format "排版字体：%s" (or (plist-get meta :label) next))
           (format "排版字体：%s（%s）"
                   (or (plist-get meta :label) next) hint))
     'info 1.8)))

(defun egaf-ncm--on-escape (app)
  "Dismiss topmost NetEase popover, drawer, lyrics overlay, or preferences."
  (cond
   ((egaf-untracked (egaf-get app :search-popover-open))
    (egaf-set app :search-popover-open nil)
    (egaf-focus app nil)
    t)
   ((egaf-untracked (egaf-get app :comments-open))
    (egaf-batch
      (egaf-set app :comments-open nil)
      (egaf-set app :comment-reply-target nil))
    t)
   ((egaf-untracked (egaf-get app :queue-open))
    (egaf-set app :queue-open nil) t)
   ((egaf-untracked (egaf-get app :mobile-nav-open))
    (egaf-set app :mobile-nav-open nil) t)
   ((egaf-untracked (egaf-get app :lyrics-open))
    (egaf-set app :lyrics-open nil) t)
   ((egaf-untracked (egaf-get app :multi-select-on))
    (egaf-batch
      (egaf-set app :multi-select-on nil)
      (egaf-set app :selected-song-ids nil))
    t)
   ((and (eq (egaf-untracked (egaf-get app :nav)) 'settings)
         (consp (egaf-untracked (egaf-get app :history))))
    (egaf-ncm-ui--go-back app)
    t)
   ((eq (egaf-untracked (egaf-get app :nav)) 'settings)
    (egaf-set app :nav 'home)
    t)
   (t nil)))

(defun egaf-ncm--shortcuts ()
  "Return keyboard shortcuts alist for `egaf-ncm'."
  (list
   (cons "SPC" (lambda (a) (egaf-ncm-api-toggle-play (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a) (egaf-ncm-api-seek-relative (egaf-untracked (egaf-get a :client)) a -5.0)))
   (cons "]"   (lambda (a) (egaf-ncm-api-seek-relative (egaf-untracked (egaf-get a :client)) a 5.0)))
   (cons "-"   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a -5)))
   (cons "="   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "+"   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "n"   (lambda (a) (egaf-ncm-api-step (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a) (egaf-ncm-api-step (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "l"   (lambda (a)
                 (egaf-update a :lyrics-open #'not)
                 (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
                   (egaf-ncm-api-load-lyric (egaf-untracked (egaf-get a :client))
                                                a (plist-get s :id)))))
   (cons "c"   (lambda (a)
                 (if (egaf-untracked (egaf-get a :comments-open))
                     (egaf-batch
                       (egaf-set a :comments-open nil)
                       (egaf-set a :comment-reply-target nil))
                   (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
                     (egaf-set a :queue-open nil)
                     (egaf-ncm-api-load-comments
                      (egaf-untracked (egaf-get a :client)) a s)))))
   (cons "u"   (lambda (a)
                 (let ((open (not (egaf-untracked (egaf-get a :queue-open)))))
                   (egaf-batch
                     (when open
                       (egaf-set a :comments-open nil)
                       (egaf-set a :comment-reply-target nil))
                     (egaf-set a :queue-open open)))))
   (cons "/"   (lambda (a)
                 (egaf-batch
                   (when (egaf-untracked (egaf-get a :lyrics-open))
                     (egaf-set a :lyrics-open nil))
                   (egaf-set a :search-popover-open t))
                 (egaf-focus a 'ncm-search-input)))
   (cons "t"   #'egaf-ncm--cycle-theme)
   (cons "F"   #'egaf-ncm--cycle-font)
   (cons ","   #'egaf-ncm-ui-toggle-settings)
   (cons "g"   (lambda (a)
                 (let ((cl (egaf-untracked (egaf-get a :client))))
                   (egaf-ncm-api-clear-cache cl)
                   (egaf-ncm-api-load-home cl a))))
   (cons "1"   (lambda (a) (egaf-ncm-ui--select-nav a 'home)))
   (cons "2"   (lambda (a) (egaf-ncm-ui--select-nav a 'featured)))
   (cons "3"   (lambda (a) (egaf-ncm-ui--select-nav a 'podcast)))
   (cons "4"   (lambda (a) (egaf-ncm-ui--select-nav a 'fm)))
   (cons "5"   (lambda (a) (egaf-ncm-ui--select-nav a 'daily)))
   (cons "6"   (lambda (a) (egaf-ncm-ui--select-nav a 'liked)))
   (cons "7"   (lambda (a) (egaf-ncm-ui--select-nav a 'collections)))
   (cons "8"   (lambda (a) (egaf-ncm-ui--select-nav a 'downloads)))))

(egaf-defapp egaf-ncm
  :doc "Open the NetEase Cloud Music 3.x GPU desktop client inside Emacs."
  :buffer "*egaf-ncm*"
  :width 1280 :height 820
  :palette (egaf-ncm-ui-palette egaf-ncm-theme)
  :typography :font-preset
  :persist (list :keys '(:theme :font-preset :show-lyric-trans
                         :show-lyric-roma :lyrics-mode)
                 :file (lambda ()
                         (unless (or noninteractive
                                     (and (boundp 'egfx-default-backend)
                                          (eq egfx-default-backend 'mock)))
                           (expand-file-name "ui-prefs.el" egaf-ncm-state-dir))))
  :keymap egaf-ncm-map
  :actions (egaf-ncm--actions)
  :queries (egaf-ncm--queries)
  :bookmark-make #'egaf-ncm--bookmark-make
  :bookmark-jump #'egaf-ncm--bookmark-jump
  :state #'egaf-ncm--initial-state
  :render #'egaf-ncm-ui-render
  :on-mount #'egaf-ncm--on-mount
  :on-unmount #'egaf-ncm--on-unmount
  :on-escape #'egaf-ncm--on-escape
  :poll (list :interval egaf-ncm-poll-interval
              :immediate t :background t
              :fn #'egaf-ncm--poll)
  :shortcuts (egaf-ncm--shortcuts))

(defun egaf-ncm--sidebar-shortcuts ()
  "Return compact keyboard shortcuts alist for `egaf-ncm-sidebar'."
  (list
   (cons "SPC" (lambda (a) (egaf-ncm-api-toggle-play (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a) (egaf-ncm-api-seek-relative (egaf-untracked (egaf-get a :client)) a -5.0)))
   (cons "]"   (lambda (a) (egaf-ncm-api-seek-relative (egaf-untracked (egaf-get a :client)) a 5.0)))
   (cons "-"   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a -5)))
   (cons "="   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "+"   (lambda (a) (egaf-ncm-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "n"   (lambda (a) (egaf-ncm-api-step (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a) (egaf-ncm-api-step (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "t"   #'egaf-ncm--cycle-theme)
   (cons "F"   #'egaf-ncm--cycle-font)))

(egaf-defapp egaf-ncm-sidebar
  :doc "Toggle the compact docked NetEase Cloud Music mini-player sidebar."
  :buffer "*egaf-ncm-sidebar*"
  :side 'right :side-width 36 :toggle t
  :palette (egaf-ncm-ui-palette egaf-ncm-theme)
  :typography :font-preset
  :keymap egaf-ncm-map
  :state #'egaf-ncm--initial-state
  :render #'egaf-ncm-ui-render-sidebar
  :on-mount #'egaf-ncm--on-mount-sidebar
  :on-unmount #'egaf-ncm--on-unmount
  :on-escape #'egaf-ncm--on-escape
  :poll (list :interval egaf-ncm-poll-interval :immediate nil :fn #'egaf-ncm--poll)
  :shortcuts (egaf-ncm--sidebar-shortcuts))

(provide 'egaf-ncm)
;;; egaf-ncm.el ends here
