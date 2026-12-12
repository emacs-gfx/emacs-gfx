;;; egaf-netease.el --- NetEase Cloud Music 3.x GUI client for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <kinneyzhang666@gmail.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.2.0") (egaf "0.1.0"))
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
;; Variable: egaf-netease-theme
;; Default visual theme (`emacs' following Emacs theme, `netease-light', or `netease-dark').
;;
;; Variable: egaf-netease-poll-interval
;; Polling interval in seconds for syncing live `mpv' playback status.
;;
;; Variable: egaf-netease-skill-dir
;; Directory containing the local `netease-music' skill scripts.
;;
;; Variable: egaf-netease-mode-line-max-width
;; Maximum character width for `egaf-netease-mode-line-mode'.
;;
;; Variable: egaf-netease-mode-line-show-lyric
;; Show active lyric snippet inside `egaf-netease-mode-line-mode'.
;;
;; Variable: egaf-netease-map
;; User-customizable sparse keymap for `egaf-netease' buffers.
;;
;; Variable: egaf-netease-dom-confirm-destructive
;; Non-nil prompts before deleting local audio files or user playlists.
;;
;; Hook: egaf-netease-state-change-hook
;; Run with `(APP)' when track, play state, or active lyric changes.
;;
;; Hook: egaf-netease-track-change-hook
;; Run with `(SONG-PLIST)' whenever the active NetEase track changes.
;;
;; Function: egaf-netease ()
;; Open the NetEase Cloud Music 3.x GPU desktop client inside Emacs.
;;;###autoload (autoload 'egaf-netease "egaf-netease" nil t)
;;
;; Function: egaf-netease-sidebar ()
;; Toggle the compact docked NetEase Cloud Music mini-player sidebar.
;;;###autoload (autoload 'egaf-netease-sidebar "egaf-netease" nil t)
;;
;; Function: egaf-netease-dispatch ()
;; Open the Magit-style `transient' NetEase control panel from any buffer.
;;;###autoload (autoload 'egaf-netease-dispatch "egaf-netease" nil t)
;;
;; Function: egaf-netease-app (&optional ensure)
;; Return live `egaf-netease' `egaf-app' (or start headlessly when ENSURE is t).
;;;###autoload (autoload 'egaf-netease-app "egaf-netease" nil nil)
;;
;; Function: egaf-netease-current-song (&optional app)
;; Return pure-data plist snapshot of the active NetEase track, or nil.
;;;###autoload (autoload 'egaf-netease-current-song "egaf-netease" nil nil)
;;
;; Function: egaf-netease-current-lyric (&optional app)
;; Return pure-data plist for the currently active lyric line, or nil.
;;;###autoload (autoload 'egaf-netease-current-lyric "egaf-netease" nil nil)
;;
;; Function: egaf-netease-queue (&optional app)
;; Return list of song plists in the active NetEase playback queue.
;;;###autoload (autoload 'egaf-netease-queue "egaf-netease" nil nil)
;;
;; Function: egaf-netease-playlists (&optional app)
;; Return deduplicated list of personal, recommended, and chart playlists.
;;;###autoload (autoload 'egaf-netease-playlists "egaf-netease" nil nil)
;;
;; Function: egaf-netease-mode-line-mode (&optional arg)
;; Toggle live clickable playback status and lyrics in `mode-line'.
;;;###autoload (autoload 'egaf-netease-mode-line-mode "egaf-netease" nil t)
;;
;; Function: egaf-netease-copy-lyric (&optional full)
;; Copy current lyric line (or full bilingual lyrics with `C-u') to `kill-ring'.
;;;###autoload (autoload 'egaf-netease-copy-lyric "egaf-netease" nil t)
;;
;; Function: egaf-netease-lyrics-buffer ()
;; Open timestamped bilingual lyrics in `*NetEase Lyrics*' (`RET' seeks line).
;;;###autoload (autoload 'egaf-netease-lyrics-buffer "egaf-netease" nil t)
;;
;; Function: egaf-netease-org-insert-link (&optional no-lyric)
;; Insert an Org `netease:' song link at the current playback timestamp.
;;;###autoload (autoload 'egaf-netease-org-insert-link "egaf-netease" nil t)
;;
;; Function: egaf-netease-org-open-link (path)
;; Follow an Org `netease:' link PATH to play and seek in `egaf-netease'.
;;
;; Function: egaf-netease-play-pause ()
;; Toggle NetEase playback globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-netease-play-pause "egaf-netease" nil t)
;;
;; Function: egaf-netease-play ()
;; Start or resume NetEase playback idempotently.
;;;###autoload (autoload 'egaf-netease-play "egaf-netease" nil t)
;;
;; Function: egaf-netease-pause ()
;; Pause NetEase playback idempotently if currently playing.
;;;###autoload (autoload 'egaf-netease-pause "egaf-netease" nil t)
;;
;; Function: egaf-netease-next ()
;; Skip to the next NetEase track globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-netease-next "egaf-netease" nil t)
;;
;; Function: egaf-netease-prev ()
;; Return to the previous NetEase track globally from any Emacs buffer.
;;;###autoload (autoload 'egaf-netease-prev "egaf-netease" nil t)
;;
;; Function: egaf-netease-seek (seconds &optional relative)
;; Seek NetEase playback to SECONDS (or by delta when RELATIVE is non-nil).
;;;###autoload (autoload 'egaf-netease-seek "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-volume (percent)
;; Set NetEase playback volume to PERCENT (`0..100').
;;;###autoload (autoload 'egaf-netease-set-volume "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-speed (speed)
;; Set NetEase playback speed multiplier SPEED (`0.5..2.0').
;;;###autoload (autoload 'egaf-netease-set-speed "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-eq (preset)
;; Apply equalizer PRESET (`flat', `pop', `rock', `vocal', `bass', `classic').
;;;###autoload (autoload 'egaf-netease-set-eq "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-quality (level)
;; Set preferred audio quality LEVEL (`standard', `exhigh', `lossless', `hires').
;;;###autoload (autoload 'egaf-netease-set-quality "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-repeat (mode)
;; Set repeat/shuffle MODE (`list', `single', `shuffle', or `off').
;;;###autoload (autoload 'egaf-netease-set-repeat "egaf-netease" nil t)
;;
;; Function: egaf-netease-set-sleep-timer (&optional mode)
;; Configure sleep timer MODE (`nil', `after-track', or minutes integer).
;;;###autoload (autoload 'egaf-netease-set-sleep-timer "egaf-netease" nil t)
;;
;; Function: egaf-netease-like-current ()
;; Toggle red-heart like status on the currently active NetEase track.
;;;###autoload (autoload 'egaf-netease-like-current "egaf-netease" nil t)
;;
;; Function: egaf-netease-play-song (id-or-query)
;; Play NetEase song directly by numeric ID or search keyword ID-OR-QUERY.
;;;###autoload (autoload 'egaf-netease-play-song "egaf-netease" nil t)
;;
;; Function: egaf-netease-play-playlist (id-or-name)
;; Play NetEase playlist directly by numeric ID or substring name ID-OR-NAME.
;;;###autoload (autoload 'egaf-netease-play-playlist "egaf-netease" nil t)
;;
;; Function: egaf-netease-play-daily ()
;; Load and play today's NetEase Daily Recommendations (`每日推荐').
;;;###autoload (autoload 'egaf-netease-play-daily "egaf-netease" nil t)
;;
;; Function: egaf-netease-play-liked ()
;; Load and play the user's Liked Music (`我喜欢的音乐').
;;;###autoload (autoload 'egaf-netease-play-liked "egaf-netease" nil t)
;;
;; Function: egaf-netease-play-fm ()
;; Load and play Private Roaming FM (`私人漫游').
;;;###autoload (autoload 'egaf-netease-play-fm "egaf-netease" nil t)
;;
;; Function: egaf-netease-goto (view)
;; Open or focus `egaf-netease' GUI at VIEW (`home', `liked', `lyrics', etc.).
;;;###autoload (autoload 'egaf-netease-goto "egaf-netease" nil t)
;;
;; Function: egaf-netease-goto-lyrics ()
;; Open `egaf-netease' GUI directly on the full-screen black-vinyl lyrics view.
;;;###autoload (autoload 'egaf-netease-goto-lyrics "egaf-netease" nil t)
;;
;; Function: egaf-netease-goto-comments ()
;; Open `egaf-netease' GUI with the current track's comments drawer open.
;;;###autoload (autoload 'egaf-netease-goto-comments "egaf-netease" nil t)
;;
;; Function: egaf-netease-quick-queue ()
;; Jump to any song in the current play queue via `completing-read'.
;;;###autoload (autoload 'egaf-netease-quick-queue "egaf-netease" nil t)
;;
;; Function: egaf-netease-quick-playlist ()
;; Open and play a NetEase playlist via `completing-read'.
;;;###autoload (autoload 'egaf-netease-quick-playlist "egaf-netease" nil t)
;;
;; Function: egaf-netease-quick-search (query)
;; Search NetEase Cloud Music from the minibuffer and open results.
;;;###autoload (autoload 'egaf-netease-quick-search "egaf-netease" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (file-truename load-file-name))
                               (locate-library "egaf-netease")))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-netease-api)
(require 'egaf-netease-dom)
(require 'egaf-netease-ui)
(require 'egaf-netease-emacs)

(defgroup egaf-netease nil
  "NetEase Cloud Music 3.x GUI client on EGAF."
  :group 'egaf
  :prefix "egaf-netease-")

(defcustom egaf-netease-theme 'emacs
  "Initial visual theme for `egaf-netease'.
Defaults to `emacs' (follow active Emacs theme); also supports
`netease-light' (1:1 macOS NetEase 3.1) and `netease-dark'."
  :type '(choice (const :tag "Emacs Host Theme" emacs)
                 (const :tag "NetEase Light (3.1)" netease-light)
                 (const :tag "NetEase Dark Studio" netease-dark))
  :group 'egaf-netease)

(defcustom egaf-netease-poll-interval 2.0
  "Polling interval in seconds for synchronizing live `mpv' playback state."
  :type 'number
  :group 'egaf-netease)

(defcustom egaf-netease-skill-dir "~/.pi/agent/shared/skills/netease-music"
  "Directory containing `scripts/netease-api.mjs' from the `netease-music' skill."
  :type 'directory
  :group 'egaf-netease)

(defun egaf-netease--initial-state ()
  "Construct initial reactive state plist for `egaf-netease'."
  (list :client (egaf-netease-client-create)
        :theme egaf-netease-theme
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
        :search-history (egaf-netease-api-read-search-history)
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
        :login-status nil
        :login-qr-path nil
        :login-qr-key nil
        :sms-cooldown 0
        :selected-song-id nil
        :loading t))

(defun egaf-netease--on-mount (app)
  "Hydrate live NetEase home data and playback status after APP mounts."
  (egaf-set-style app :palette (egaf-netease-ui-palette egaf-netease-theme))
  (egaf-netease-api-load-home (egaf-untracked (egaf-get app :client)) app))

(defun egaf-netease--on-unmount (app)
  "Cancel all in-flight subprocesses when APP unmounts."
  (egaf-netease-api-cancel-all (egaf-untracked (egaf-get app :client))))

(defun egaf-netease--poll (app done)
  "Visibility-aware async poller for `mpv' playback progress."
  (egaf-netease-api-poll-status (egaf-untracked (egaf-get app :client)) app done))

(defun egaf-netease--cycle-theme (app)
  "Cycle theme across `netease-light', `netease-dark', and `emacs'."
  (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                ('netease-light 'netease-dark)
                ('netease-dark  'emacs)
                (_              'netease-light))))
    (egaf-set app :theme next)
    (egaf-set-style app :palette (egaf-netease-ui-palette next))))

(defun egaf-netease--on-escape (app)
  "Dismiss topmost NetEase popover, drawer, lyrics overlay, or multi-select."
  (cond
   ((egaf-untracked (egaf-get app :search-popover-open))
    (egaf-set app :search-popover-open nil) t)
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
   (t nil)))

(defun egaf-netease--shortcuts ()
  "Return keyboard shortcuts alist for `egaf-netease'."
  (list
   (cons "SPC" (lambda (a) (egaf-netease-api-toggle-play (egaf-untracked (egaf-get a :client)) a)))
   (cons "["   (lambda (a) (egaf-netease-api-seek-relative (egaf-untracked (egaf-get a :client)) a -5.0)))
   (cons "]"   (lambda (a) (egaf-netease-api-seek-relative (egaf-untracked (egaf-get a :client)) a 5.0)))
   (cons "-"   (lambda (a) (egaf-netease-api-adjust-volume (egaf-untracked (egaf-get a :client)) a -5)))
   (cons "="   (lambda (a) (egaf-netease-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "+"   (lambda (a) (egaf-netease-api-adjust-volume (egaf-untracked (egaf-get a :client)) a 5)))
   (cons "n"   (lambda (a) (egaf-netease-api-step (egaf-untracked (egaf-get a :client)) a 1)))
   (cons "p"   (lambda (a) (egaf-netease-api-step (egaf-untracked (egaf-get a :client)) a -1)))
   (cons "l"   (lambda (a)
                 (egaf-update a :lyrics-open #'not)
                 (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
                   (egaf-netease-api-load-lyric (egaf-untracked (egaf-get a :client))
                                                a (plist-get s :id)))))
   (cons "c"   (lambda (a)
                 (if (egaf-untracked (egaf-get a :comments-open))
                     (egaf-set a :comments-open nil)
                   (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
                     (egaf-netease-api-load-comments
                      (egaf-untracked (egaf-get a :client)) a s)))))
   (cons "u"   (lambda (a) (egaf-update a :queue-open #'not)))
   (cons "/"   (lambda (a)
                 (egaf-set a :search-popover-open t)
                 (egaf-focus a 'ncm-search-input)))
   (cons "t"   #'egaf-netease--cycle-theme)
   (cons "g"   (lambda (a)
                 (let ((cl (egaf-untracked (egaf-get a :client))))
                   (egaf-netease-api-clear-cache cl)
                   (egaf-netease-api-load-home cl a))))
   (cons "1"   (lambda (a) (egaf-netease-ui--select-nav a 'home)))
   (cons "2"   (lambda (a) (egaf-netease-ui--select-nav a 'featured)))
   (cons "3"   (lambda (a) (egaf-netease-ui--select-nav a 'podcast)))
   (cons "4"   (lambda (a) (egaf-netease-ui--select-nav a 'fm)))
   (cons "5"   (lambda (a) (egaf-netease-ui--select-nav a 'daily)))
   (cons "6"   (lambda (a) (egaf-netease-ui--select-nav a 'liked)))
   (cons "7"   (lambda (a) (egaf-netease-ui--select-nav a 'collections)))
   (cons "8"   (lambda (a) (egaf-netease-ui--select-nav a 'downloads)))))

(egaf-defapp egaf-netease
  :doc "Open the NetEase Cloud Music 3.x GPU desktop client inside Emacs."
  :buffer "*egaf-netease*"
  :width 1280 :height 820
  :palette (egaf-netease-ui-palette egaf-netease-theme)
  :keymap egaf-netease-map
  :actions (egaf-netease--actions)
  :queries (egaf-netease--queries)
  :bookmark-make #'egaf-netease--bookmark-make
  :bookmark-jump #'egaf-netease--bookmark-jump
  :state #'egaf-netease--initial-state
  :render #'egaf-netease-ui-render
  :on-mount #'egaf-netease--on-mount
  :on-unmount #'egaf-netease--on-unmount
  :on-escape #'egaf-netease--on-escape
  :poll (list :interval egaf-netease-poll-interval
              :immediate t :background t
              :fn #'egaf-netease--poll)
  :shortcuts (egaf-netease--shortcuts))

(egaf-defapp egaf-netease-sidebar
  :doc "Toggle the compact docked NetEase Cloud Music mini-player sidebar."
  :buffer "*egaf-netease-sidebar*"
  :side 'right :side-width 36 :toggle t
  :palette (egaf-netease-ui-palette egaf-netease-theme)
  :state #'egaf-netease--initial-state
  :render #'egaf-netease-ui-render-sidebar
  :on-mount #'egaf-netease--on-mount
  :on-unmount #'egaf-netease--on-unmount
  :on-escape #'egaf-netease--on-escape
  :poll (list :interval egaf-netease-poll-interval :immediate nil :fn #'egaf-netease--poll))

(provide 'egaf-netease)
;;; egaf-netease.el ends here
