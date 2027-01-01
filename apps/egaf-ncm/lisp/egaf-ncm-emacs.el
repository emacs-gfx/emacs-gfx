;;; egaf-ncm-emacs.el --- Programmable Elisp API & Emacs bridges for egaf-ncm -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;;; Commentary:
;; Complete programmable Elisp domain API and Emacs ecosystem integration for
;; `egaf-ncm':
;; - Headless-capable background controller (`egaf-ncm-app' / `:headless t')
;;   driving `mpv.sock' and persistent Keep-Alive NetEase workers without
;;   requiring a GUI window, upgrading seamlessly when `M-x egaf-ncm' opens.
;; - Pure-data queries (`current-song', `current-lyric', `queue', `playlists').
;; - Transport, EQ, speed, quality, repeat, sleep-timer, and direct content
;;   commands (`play-song', `play-playlist', `play-daily', `play-liked', `play-fm').
;; - Magit-style `transient' control panel (`M-x egaf-ncm-dispatch' / `?').
;; - Interactive clickable `*NetEase Lyrics*' buffer (`RET' seeks timestamp),
;;   `egaf-ncm-mode-line-mode', `org-mode' `netease:' links, and `bookmark.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-ncm-api)

(declare-function egaf-ncm "egaf-ncm" ())
(declare-function egaf-ncm-sidebar "egaf-ncm" ())
(declare-function egaf-ncm--cycle-theme "egaf-ncm" (app))
(declare-function egaf-ncm--cycle-font "egaf-ncm" (app))
(declare-function egaf-ncm-ui-apply-style "egaf-ncm-ui" (app &optional theme font-preset))
(declare-function egaf-ncm-ui-toggle-settings "egaf-ncm-ui" (app))
(declare-function egaf-ncm-ui--open-playlist "egaf-ncm-ui" (app pl))
(declare-function egaf-ncm-ui--select-nav "egaf-ncm-ui" (app target))
(declare-function egaf-ncm-ui--open-comments "egaf-ncm-ui" (app song))
(declare-function org-link-set-parameters "ol" (type &rest parameters))

(defcustom egaf-ncm-mode-line-max-width 44
  "Maximum character width of the `egaf-ncm-mode-line-mode' indicator."
  :type 'integer
  :group 'egaf-ncm)

(defcustom egaf-ncm-mode-line-show-lyric t
  "When non-nil, show the active lyric line inside `egaf-ncm-mode-line-mode'."
  :type 'boolean
  :group 'egaf-ncm)

(defvar egaf-ncm--mode-line-string ""
  "Cached propertized mode-line string rendered by `egaf-ncm-mode-line-mode'.")
(put 'egaf-ncm--mode-line-string 'risky-local-variable t)

(defvar egaf-ncm--quitting nil
  "Non-nil while `egaf-ncm-quit' is tearing down all client buffers and `mpv'.")

(defvar-keymap egaf-ncm-map
  :doc "User-customizable sparse keymap for `egaf-ncm' buffers.
Bindings added here via `keymap-set' take precedence over built-in shortcuts."
  "?" #'egaf-ncm-dispatch
  "a" #'egaf-ncm-set-quality
  "e" #'egaf-ncm-set-eq
  "v" #'egaf-ncm-set-speed
  "z" #'egaf-ncm-set-sleep-timer
  "P" #'egaf-ncm-quick-playlist
  "J" #'egaf-ncm-quick-queue
  "S" #'egaf-ncm-play-song
  "o" #'egaf-ncm
  "s" #'egaf-ncm-sidebar
  "L" #'egaf-ncm-lyrics-buffer
  "w" #'egaf-ncm-copy-lyric
  "O" #'egaf-ncm-org-insert-link
  "M" #'egaf-ncm-mode-line-mode)

;;;; Headless & GUI Instance Resolution

(defun egaf-ncm-app (&optional ensure)
  "Return live `egaf-ncm' `egaf-app' instance, or nil when inactive.
When ENSURE is `'gui' or `:gui', opens or promotes the GUI window.
When ENSURE is any other non-nil value (such as t), silently starts
`egaf-ncm' in headless background mode if not already running."
  (let ((active (or (egaf-app-find 'egaf-ncm)
                    (egaf-app-find 'egaf-ncm-sidebar))))
    (cond
     ((memq ensure '(gui :gui))
      (egaf-app-ensure 'egaf-ncm))
     (active
      active)
     (ensure
      (egaf-app-ensure 'egaf-ncm :headless t))
     (t nil))))

(defun egaf-ncm--client (app)
  "Return `egaf-ncm-client' attached to APP."
  (and app (egaf-untracked (egaf-get app :client))))

(defun egaf-ncm--norm-sym (val)
  "Normalize keyword, string, or symbol VAL to a plain lowercase symbol."
  (cond
   ((keywordp val) (intern (downcase (substring (symbol-name val) 1))))
   ((symbolp val) (intern (downcase (symbol-name val))))
   ((stringp val) (intern (downcase (string-remove-prefix ":" (string-trim val)))))
   (t val)))

(defun egaf-ncm--live-lyric-info (app)
  "Return active lyric plist for APP's current playback timestamp, or nil."
  (when (and app (egaf-live-p app))
    (let* ((song (egaf-untracked (egaf-get app :current-song)))
           (lines (egaf-untracked (egaf-get app :lyric-lines)))
           (trans (egaf-untracked (egaf-get app :lyric-trans)))
           (off (float (or (egaf-untracked (egaf-get app :lyric-offset)) 0.0)))
           (pos (+ (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)) off))
           (idx (egaf-ncm-api-active-lyric-index lines pos)))
      (when (and (>= idx 0) (< idx (length lines)))
        (let* ((entry (nth idx lines))
               (sec (car entry))
               (txt (cdr entry))
               (tr (and (consp trans) (egaf-ncm-api-lyric-trans-at trans sec))))
          (list :lyric txt
                :trans tr
                :index idx
                :sec sec
                :offset off
                :song-id (and song (plist-get song :id))
                :song-name (and song (plist-get song :name))))))))

(defun egaf-ncm--truncate-str (str max-len)
  "Truncate STR cleanly to MAX-LEN characters with ellipsis."
  (let ((s (string-trim (or str ""))))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

;;;; 1. Pure-Data Domain Queries (Elisp Scripting & Introspection)

(defun egaf-ncm-current-song (&optional app)
  "Return pure-data plist snapshot of the active NetEase track, or nil."
  (when-let* ((a (or app (egaf-ncm-app t)))
              (song (egaf-untracked (egaf-get a :current-song))))
    (let* ((sid (plist-get song :id))
           (liked-ids (egaf-untracked (egaf-get a :liked-ids)))
           (liked (not (null (cl-member sid liked-ids
                                        :test #'egaf-ncm-api--id-equal)))))
      (list :id sid
            :name (or (plist-get song :name) "")
            :artist (or (plist-get song :artist) "")
            :album (or (plist-get song :album) "")
            :play-state (egaf-untracked (egaf-get a :play-state))
            :pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))
            :duration (float (or (egaf-untracked (egaf-get a :dur-sec)) 0.0))
            :volume (float (or (egaf-untracked (egaf-get a :volume)) 70.0))
            :liked liked
            :quality (or (egaf-untracked (egaf-get a :audio-quality)) "lossless")
            :eq (or (egaf-untracked (egaf-get a :eq-preset)) 'flat)
            :speed (float (or (egaf-untracked (egaf-get a :playback-speed)) 1.0))
            :repeat (or (egaf-untracked (egaf-get a :repeat-mode)) 'list)
            :shuffle (not (null (egaf-untracked (egaf-get a :shuffle))))
            :cover (or (plist-get song :cover-lg) (plist-get song :cover))))))

(defun egaf-ncm-current-lyric (&optional app)
  "Return pure-data plist for the currently active lyric line, or nil."
  (egaf-ncm--live-lyric-info (or app (egaf-ncm-app t))))

(defun egaf-ncm-queue (&optional app)
  "Return list of song plists in the active NetEase playback queue."
  (when-let* ((a (or app (egaf-ncm-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :queue)))))

(defun egaf-ncm-playlists (&optional app)
  "Return deduplicated list of personal, recommended, and chart playlists."
  (when-let* ((a (or app (egaf-ncm-app t))))
    (let ((seen (make-hash-table :test #'equal))
          (out nil))
      (dolist (p (append (egaf-untracked (egaf-get a :my-playlists))
                         (egaf-untracked (egaf-get a :playlists))
                         (egaf-untracked (egaf-get a :charts))))
        (let ((pid (and (listp p) (plist-get p :id))))
          (when (and pid (not (gethash (format "%s" pid) seen)))
            (puthash (format "%s" pid) t seen)
            (push p out))))
      (nreverse out))))

;;;; 2. Global Mode-Line Live Indicator (Headless-Capable)

(defvar egaf-ncm--mode-line-map
  (let ((m (make-sparse-keymap)))
    (define-key m [mode-line mouse-1]
      (lambda (_ev) (interactive "e") (egaf-ncm-play-pause)))
    (define-key m [mode-line mouse-2]
      (lambda (_ev) (interactive "e") (egaf-ncm)))
    (define-key m [mode-line mouse-3]
      (lambda (_ev) (interactive "e") (egaf-ncm-next)))
    m)
  "Mouse keymap for clickable `egaf-ncm-mode-line-mode' segment.")

(defun egaf-ncm--format-mode-line (&optional app)
  "Format propertized mode-line status segment from APP (or active app)."
  (let* ((a (or app (egaf-ncm-app nil)))
         (song (and a (egaf-live-p a) (egaf-untracked (egaf-get a :current-song))))
         (st (and a (egaf-live-p a) (egaf-untracked (egaf-get a :play-state)))))
    (if (null song)
        ""
      (let* ((playing (eq st 'playing))
             (glyph (if playing "♪" "⏸"))
             (name (or (plist-get song :name) ""))
             (artist (or (plist-get song :artist) ""))
             (linfo (and egaf-ncm-mode-line-show-lyric
                         (egaf-ncm--live-lyric-info a)))
             (ltxt (plist-get linfo :lyric))
             (body (if (and (stringp ltxt) (not (string-empty-p ltxt)))
                       (format "%s · %s" name ltxt)
                     (if (string-empty-p artist)
                         name
                       (format "%s - %s" name artist))))
             (clipped (egaf-ncm--truncate-str
                       body (max 12 (or egaf-ncm-mode-line-max-width 44))))
             (raw (format " %s %s " glyph clipped)))
        (let ((ml-col (if (eq (egaf-untracked (egaf-get a :theme)) 'emacs)
                          (or (egaf-style-get (egaf-app-style a) :accent) "#FC3D49")
                        "#FC3D49")))
          (propertize
           raw
           'face (if playing (list :foreground ml-col :weight 'semi-bold) 'shadow)
           'mouse-face 'mode-line-highlight
           'help-echo (format "%s - %s\nmouse-1: 播放/暂停 | mouse-2: 打开界面 | mouse-3: 下一首"
                              name artist)
           'local-map egaf-ncm--mode-line-map))))))

(defun egaf-ncm--refresh-mode-line (&optional app)
  "Refresh cached mode-line status text for APP and trigger redisplay."
  (when (bound-and-true-p egaf-ncm-mode-line-mode)
    (let ((next (egaf-ncm--format-mode-line app)))
      (unless (equal next egaf-ncm--mode-line-string)
        (setq egaf-ncm--mode-line-string next)
        (force-mode-line-update t)))))

(define-minor-mode egaf-ncm-mode-line-mode
  "Show live NetEase Cloud Music playback status and lyrics in `mode-line'.
Automatically starts a zero-window headless `egaf-ncm' session if needed."
  :global t
  :group 'egaf-ncm
  (if egaf-ncm-mode-line-mode
      (progn
        (add-hook 'egaf-ncm-state-change-hook #'egaf-ncm--refresh-mode-line)
        (unless (member '(:eval egaf-ncm--mode-line-string) global-mode-string)
          (setq global-mode-string
                (append global-mode-string (list '(:eval egaf-ncm--mode-line-string)))))
        (let* ((a (egaf-ncm-app t))
               (cl (egaf-ncm--client a)))
          (egaf-ncm--refresh-mode-line a)
          (when (and a cl)
            (when-let* ((song (egaf-untracked (egaf-get a :current-song)))
                        (sid (plist-get song :id)))
              (unless (egaf-untracked (egaf-get a :lyric-lines))
                (egaf-ncm-api-load-lyric cl a sid)))
            (egaf-ncm-api-poll-status cl a nil t)
            (egaf-ncm-api--sync-clock cl a))))
    (remove-hook 'egaf-ncm-state-change-hook #'egaf-ncm--refresh-mode-line)
    (setq global-mode-string
          (delete '(:eval egaf-ncm--mode-line-string) global-mode-string))
    (setq egaf-ncm--mode-line-string "")
    (force-mode-line-update t))
  (when-let* ((gui (egaf-app-find 'egaf-ncm)))
    (when (egaf-has-view-p gui)
      (egaf-update gui :cover-ambient-tick #'1+))))

;;;; 3. Transport, Audio, EQ, Speed, Quality, Repeat & Like Commands

(defun egaf-ncm-play-pause ()
  "Toggle NetEase playback globally (headless-capable, zero window popup)."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-toggle-play cl app)))

(defun egaf-ncm-play ()
  "Start or resume NetEase playback idempotently."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (st (egaf-untracked (egaf-get app :play-state))))
    (unless (eq st 'playing)
      (egaf-ncm-api-toggle-play cl app))
    'playing))

(defun egaf-ncm-pause ()
  "Pause NetEase playback idempotently if currently playing."
  (interactive)
  (let* ((app (egaf-ncm-app nil))
         (cl (egaf-ncm--client app)))
    (if (and app (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
        (egaf-ncm-api-toggle-play cl app)
      (egaf-ncm-api--mpv-send ["set_property" "pause" t]))
    'paused))

(defun egaf-ncm-quit ()
  "Stop playback, exit the background `mpv' process, and close `egaf-ncm'."
  (interactive)
  (let ((egaf-ncm--quitting t)
        (clients nil))
    (when (bound-and-true-p egaf-ncm-mode-line-mode)
      (egaf-ncm-mode-line-mode -1))
    (when-let* ((lbuf (get-buffer "*NetEase Lyrics*")))
      (when (buffer-live-p lbuf)
        (kill-buffer lbuf)))
    (dolist (name '(egaf-ncm-sidebar egaf-ncm))
      (when-let* ((app (egaf-app-find name)))
        (when-let* ((cl (egaf-ncm--client app)))
          (push cl clients))
        (let ((buf (egaf-app-buffer app)))
          (egaf-unmount app)
          (when (and buf (buffer-live-p buf))
            (kill-buffer buf)))))
    (dolist (bname '("*egaf-ncm-sidebar*" "*egaf-ncm*"))
      (when-let* ((buf (get-buffer bname)))
        (when (buffer-live-p buf)
          (kill-buffer buf))))
    (if clients
        (progn
          (dolist (cl (cdr clients))
            (egaf-ncm-api-cancel-all cl))
          (egaf-ncm-api-quit-mpv (car clients)))
      (egaf-ncm-api-quit-mpv nil))
    'quit))

(defun egaf-ncm-next ()
  "Skip to the next track globally from any Emacs buffer."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-step cl app 1)))

(defun egaf-ncm-prev ()
  "Return to the previous track globally from any Emacs buffer."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-step cl app -1)))

(defun egaf-ncm-seek (seconds &optional relative)
  "Seek NetEase playback to SECONDS (or by delta SECONDS when RELATIVE is t)."
  (interactive "nSeek seconds: \nP")
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (if relative
        (egaf-ncm-api-seek-relative cl app seconds)
      (egaf-ncm-api-seek cl app seconds))))

(defun egaf-ncm-set-volume (percent)
  "Set NetEase playback volume to PERCENT (0..100)."
  (interactive "nVolume (0-100): ")
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-set-volume cl app percent)))

(defun egaf-ncm-set-speed (speed)
  "Set NetEase playback speed multiplier SPEED (0.5..2.0)."
  (interactive "nPlayback speed (0.5-2.0): ")
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-set-speed cl app speed)))

(defun egaf-ncm-set-eq (preset)
  "Apply equalizer PRESET (`flat', `pop', `rock', `vocal', `bass', `classic')."
  (interactive
   (list (intern
          (completing-read
           "音效均衡器 (EQ): "
           '("flat" "pop" "rock" "vocal" "bass" "classic") nil t))))
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (sym (egaf-ncm--norm-sym preset)))
    (egaf-ncm-api-set-eq cl app sym)))

(defun egaf-ncm-set-quality (level)
  "Set preferred audio quality LEVEL (`standard', `exhigh', `lossless', `hires')."
  (interactive
   (list (completing-read
          "音频音质: " '("lossless" "hires" "exhigh" "standard") nil t)))
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (str (downcase (string-remove-prefix ":" (format "%s" level)))))
    (egaf-ncm-api-set-quality cl app str)))

(defun egaf-ncm-set-font (preset)
  "Switch `egaf-ncm' typography to font combination PRESET."
  (interactive
   (let* ((entries (or (and (boundp 'egaf-ncm-font-presets) egaf-ncm-font-presets)
                       egaf-typography-presets))
          (items (mapcar (lambda (e)
                           (let ((pl (cdr e)))
                             (cons (format "%s — %s"
                                           (or (plist-get pl :label) (car e))
                                           (or (plist-get pl :hint) ""))
                                   (car e))))
                         entries))
          (choice (completing-read "排版字体组合: " items nil t)))
     (list (or (cdr (assoc choice items)) 'wenkai))))
  (let* ((app (egaf-ncm-app t))
         (norm (if (and (consp preset) (keywordp (car preset)))
                   preset
                 (egaf-normalize-typography-id preset)))
         (meta (egaf-typography-preset norm)))
    (when app
      (egaf-ncm-ui-apply-style app nil norm)
      (egaf-ncm-api-notify
       app (format "排版字体：%s" (or (plist-get meta :label) norm))
       'info 1.8))
    norm))

(defun egaf-ncm-set-repeat (mode)
  "Set repeat/shuffle MODE (`list', `single', `shuffle', or `off')."
  (interactive
   (list (intern
          (completing-read
           "播放模式: " '("list" "single" "shuffle" "off") nil t))))
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (sym (egaf-ncm--norm-sym mode)))
    (egaf-ncm-api-set-repeat cl app sym)))

(defun egaf-ncm-set-sleep-timer (&optional mode)
  "Configure sleep timer MODE: nil (`off'), `'after-track', or minutes integer."
  (interactive
   (let ((c (completing-read
             "定时关闭: "
             '("off (取消)" "after-track (播完当前曲目)" "15" "30" "45" "60")
             nil t)))
     (list (cond
            ((string-prefix-p "off" c) nil)
            ((string-prefix-p "after" c) 'after-track)
            (t (string-to-number c))))))
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (norm (if (memq mode '(off :off)) nil mode)))
    (egaf-ncm-api-set-sleep cl app norm)))

(defun egaf-ncm-like-current ()
  "Toggle red-heart like status on the currently active NetEase track."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (song (egaf-untracked (egaf-get app :current-song))))
    (unless (and song (plist-get song :id))
      (user-error "当前没有正在播放或选中的曲目"))
    (egaf-ncm-api-toggle-like cl app (plist-get song :id))))

;;;; 4. Direct Headless / GUI Content Playing & View Navigation

(defun egaf-ncm-play-song (id-or-query)
  "Play NetEase song by numeric ID or search keyword ID-OR-QUERY."
  (interactive "s点播歌曲 (ID 或关键词): ")
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-play-query cl app id-or-query)))

(defun egaf-ncm-play-playlist (id-or-name)
  "Play NetEase playlist by numeric ID or exact/substring name ID-OR-NAME."
  (interactive "s播放歌单 (ID 或歌单名): ")
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (raw (string-trim (format "%s" (or id-or-name ""))))
         (num-p (string-match-p "\\`[0-9]+\\'" raw)))
    (when (string-empty-p raw)
      (user-error "Playlist ID or name must not be empty"))
    (if num-p
        (egaf-ncm-api-play-playlist-id
         cl app (string-to-number raw) (format "歌单 #%s" raw))
      (let* ((needle (downcase raw))
             (pls (egaf-ncm-playlists app))
             (hit (or (cl-find-if (lambda (p)
                                    (string= (downcase (or (plist-get p :name) "")) needle))
                                  pls)
                      (cl-find-if (lambda (p)
                                    (string-search needle (downcase (or (plist-get p :name) ""))))
                                  pls))))
        (if hit
            (egaf-ncm-api-play-playlist-id
             cl app (plist-get hit :id) (plist-get hit :name))
          (egaf-ncm-api--run-node
           cl (list "raw" "cloudsearch/pc"
                    (json-encode `((s . ,raw) (type . 1000) (limit . 5) (offset . 0))))
           (lambda (data err)
             (when (egaf-live-p app)
               (let* ((res (and (null err) (plist-get data :result)))
                      (p0 (car (and (listp res) (plist-get res :playlists)))))
                 (if (and (listp p0) (plist-get p0 :id))
                     (egaf-ncm-api-play-playlist-id
                      cl app (plist-get p0 :id) (or (plist-get p0 :name) raw))
                   (egaf-ncm-api-notify
                    app (format "未找到歌单「%s」" raw) 'warning 2.4)))))))))))

(defun egaf-ncm-play-daily ()
  "Load and play today's NetEase Daily Recommendations (`每日推荐')."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-play-collection-kind cl app 'daily "每日推荐")))

(defun egaf-ncm-play-liked ()
  "Load and play the user's Liked Music (`我喜欢的音乐')."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-play-collection-kind cl app 'liked "我喜欢的音乐")))

(defun egaf-ncm-play-fm ()
  "Load and play Private Roaming FM (`私人漫游')."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app)))
    (egaf-ncm-api-play-collection-kind cl app 'fm "私人漫游 FM")))

(defun egaf-ncm-goto (view)
  "Open or focus `egaf-ncm' GUI at VIEW.
Supported VIEWs: `home', `featured', `podcast', `fm', `daily', `liked',
`collections', `rank', `recent', `downloads', `settings', `lyrics',
`comments', `queue'."
  (interactive
   (list (intern
          (completing-read
           "跳转视图: "
           '("home" "featured" "podcast" "fm" "daily" "liked"
             "collections" "rank" "recent" "downloads" "settings"
             "lyrics" "comments" "queue")
           nil t))))
  (let* ((app (egaf-ncm-app 'gui))
         (cl (egaf-ncm--client app))
         (v (egaf-ncm--norm-sym view)))
    (pcase v
      ('lyrics
       (egaf-set app :lyrics-open t)
       (when-let* ((s (egaf-untracked (egaf-get app :current-song))))
         (egaf-ncm-api-load-lyric cl app (plist-get s :id))))
      ('comments
       (when-let* ((s (egaf-untracked (egaf-get app :current-song))))
         (egaf-ncm-ui--open-comments app s)))
      ('queue
       (egaf-set app :queue-open t))
      (_
       (egaf-batch
         (egaf-set app :lyrics-open nil)
         (egaf-set app :queue-open nil))
       (egaf-ncm-ui--select-nav app v)))
    v))

(defun egaf-ncm-settings ()
  "Open the `egaf-ncm' graphical preferences view."
  (interactive)
  (egaf-ncm-goto 'settings))

;;;; 5. Native Emacs Lyrics Buffer, Copy Lyric, Org Links & Bookmarks

(defun egaf-ncm-copy-lyric (&optional full)
  "Copy current lyric line (or full lyrics when FULL / `C-u') to `kill-ring'."
  (interactive "P")
  (let* ((app (egaf-ncm-app t))
         (song (egaf-untracked (egaf-get app :current-song)))
         (lines (egaf-untracked (egaf-get app :lyric-lines)))
         (trans (egaf-untracked (egaf-get app :lyric-trans))))
    (unless song
      (user-error "当前没有活跃曲目"))
    (let ((text
           (if full
               (let ((header (format "%s - %s"
                                     (or (plist-get song :name) "")
                                     (or (plist-get song :artist) "")))
                     (body
                      (mapcar
                       (lambda (ln)
                         (let* ((sec (car ln))
                                (txt (cdr ln))
                                (tr (and (consp trans)
                                         (egaf-ncm-api-lyric-trans-at trans sec))))
                           (if (and (stringp tr) (not (string-empty-p tr)))
                               (format "[%s] %s\n        %s"
                                       (egaf-ncm-api-format-sec sec) txt tr)
                             (format "[%s] %s"
                                     (egaf-ncm-api-format-sec sec) txt))))
                       lines)))
                 (string-join (cons header (cons "" body)) "\n"))
             (let ((info (egaf-ncm--live-lyric-info app)))
               (cond
                ((and info (plist-get info :lyric))
                 (if-let* ((tr (plist-get info :trans)))
                     (format "%s / %s" (plist-get info :lyric) tr)
                   (plist-get info :lyric)))
                (t
                 (format "♪ %s - %s"
                         (or (plist-get song :name) "")
                         (or (plist-get song :artist) ""))))))))
      (kill-new text)
      (unless noninteractive
        (message "[NetEase] 已复制歌词：%s"
                 (egaf-ncm--truncate-str (replace-regexp-in-string "\n+" " / " text) 56)))
      text)))

(defvar egaf-ncm--lyrics-buffer-map
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "RET")
                (lambda ()
                  (interactive)
                  (when-let* ((sec (get-text-property (point) 'egaf-ncm-sec)))
                    (egaf-ncm-seek sec)
                    (message "[NetEase] 已跳转至 [%s]"
                             (egaf-ncm-api-format-sec sec)))))
    (define-key km (kbd "SPC") #'egaf-ncm-play-pause)
    (define-key km (kbd "n")   #'egaf-ncm-next)
    (define-key km (kbd "p")   #'egaf-ncm-prev)
    (define-key km (kbd "f")   #'egaf-ncm-like-current)
    (define-key km (kbd "w")   #'egaf-ncm-copy-lyric)
    (define-key km (kbd "g")   #'egaf-ncm-lyrics-buffer)
    (define-key km (kbd "?")   #'egaf-ncm-dispatch)
    (define-key km (kbd "O")   #'egaf-ncm-org-insert-link)
    (define-key km (kbd "o")
                (lambda ()
                  (interactive)
                  (let* ((app (egaf-ncm-app t))
                         (song (and app (egaf-untracked (egaf-get app :current-song))))
                         (sec (round (float (or (get-text-property (point) 'egaf-ncm-sec)
                                                (and app (egaf-untracked (egaf-get app :pos-sec)))
                                                0.0)))))
                    (when song
                      (let ((lnk (format "[[netease:song:%s@%d][♪ %s - %s (%s)]]"
                                         (plist-get song :id) sec
                                         (or (plist-get song :name) "")
                                         (or (plist-get song :artist) "")
                                         (egaf-ncm-api-format-sec sec))))
                        (kill-new lnk)
                        (message "[NetEase] 已复制 Org 链接：%s" lnk))))))
    km)
  "Interactive keymap for `*NetEase Lyrics*' native Emacs buffer.")

(defun egaf-ncm-lyrics-buffer ()
  "Project active song's timestamped bilingual lyrics into `*NetEase Lyrics*'.
Press `RET' on any line to seek playback to that timestamp, `SPC' to pause,
`n'/`p' to skip tracks, `o' to copy an Org link, or `q' to quit."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (song (egaf-untracked (egaf-get app :current-song)))
         (lines (egaf-untracked (egaf-get app :lyric-lines)))
         (trans (egaf-untracked (egaf-get app :lyric-trans)))
         (info (egaf-ncm--live-lyric-info app))
         (act-idx (or (plist-get info :index) -1))
         (target-line 1))
    (unless song
      (user-error "当前没有活跃曲目"))
    (when (and (null lines) cl (plist-get song :id))
      (egaf-ncm-api-load-lyric cl app (plist-get song :id)))
    (let ((buf
           (egaf-open-text-view
            "*NetEase Lyrics*"
            (lambda ()
              (insert " "
                      (propertize (format "♪ %s" (or (plist-get song :name) "未知歌曲"))
                                  'face '(:height 1.15 :weight bold))
                      "\n ")
              (insert (propertize
                       (string-join
                        (delq nil
                              (list (when-let* ((ar (plist-get song :artist)))
                                      (unless (string-empty-p ar) (format "歌手：%s" ar)))
                                    (when-let* ((al (plist-get song :album)))
                                      (unless (string-empty-p al) (format "专辑：%s" al)))))
                        "   ·   ")
                       'face 'shadow)
                      "\n\n")
              (if (null lines)
                  (insert (propertize " （正在加载歌词，按 g 刷新…）\n" 'face 'shadow))
                (cl-loop
                 for entry in lines
                 for idx from 0
                 for sec = (car entry)
                 for txt = (cdr entry)
                 for tr = (and (consp trans)
                               (egaf-ncm-api-lyric-trans-at trans sec))
                 for active = (= idx act-idx)
                 do
                 (when active
                   (setq target-line (line-number-at-pos)))
                 (let ((start (point))
                       (active-face (list :inherit 'font-lock-keyword-face :weight 'bold)))
                   (insert " "
                           (propertize (format "[%s] " (egaf-ncm-api-format-sec sec))
                                       'face (if active active-face 'shadow))
                           (propertize (if active (concat "▶ " txt) (concat "  " txt))
                                       'face (if active active-face 'default))
                           "\n")
                   (when (and (stringp tr) (not (string-empty-p tr)))
                     (insert (propertize (format "          %s\n" tr)
                                         'face (if active 'italic 'shadow))))
                   (put-text-property start (point) 'egaf-ncm-sec sec)))))
            :keymap egaf-ncm--lyrics-buffer-map
            :header-line
            " NetEase Lyrics — RET 跳播该句 · SPC 播放/暂停 · n/p 切歌 · o 复制 Org 链接 · g 刷新 · q 关闭"
            :pop (called-interactively-p 'interactive))))
      (with-current-buffer buf
        (goto-char (point-min))
        (when (> target-line 1)
          (forward-line (1- target-line))))
      buf)))

(defun egaf-ncm-org-open-link (path)
  "Follow an Org `netease:' link PATH such as `song:316109@35'."
  (cond
   ((string-match "\\`song:\\([0-9]+\\)\\(?:@\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\)?\\'" path)
    (let* ((sid (string-to-number (match-string 1 path)))
           (sec (when (match-string 2 path)
                  (float (string-to-number (match-string 2 path)))))
           (app (egaf-ncm-app t))
           (cl (egaf-ncm--client app)))
      (when (and app cl)
        (let* ((q (egaf-untracked (egaf-get app :queue)))
               (idx (cl-position sid q
                                 :key (lambda (s) (plist-get s :id))
                                 :test #'egaf-ncm-api--id-equal)))
          (if idx
              (egaf-ncm-api-queue-jump cl app idx)
            (egaf-ncm-api-play-query cl app sid))
          (when (and sec (> sec 0.0))
            (if (egaf-ncm-api--mock-p)
                (egaf-ncm-api-seek cl app sec)
              (run-at-time 0.8 nil
                           (lambda ()
                             (when (egaf-live-p app)
                               (egaf-ncm-api-seek cl app sec))))))))))
   ((string-match "\\`playlist:\\([0-9]+\\)\\'" path)
    (let* ((pid (string-to-number (match-string 1 path)))
           (app (egaf-ncm-app 'gui)))
      (when app
        (egaf-ncm-ui--open-playlist app (list :id pid :name (format "歌单 #%d" pid))))))
   (t
    (user-error "Unsupported netease link: %s" path))))

(defun egaf-ncm-org-insert-link (&optional no-lyric)
  "Insert an Org link to the currently playing NetEase song & timestamp.
Format: `[[netease:song:<ID>@<SEC>][♪ <NAME> - <ARTIST> (<MM:SS>)]]'.
Also inserts the active lyric quote when available unless NO-LYRIC is non-nil."
  (interactive "P")
  (let* ((app (egaf-ncm-app t))
         (song (and app (egaf-untracked (egaf-get app :current-song)))))
    (unless song
      (user-error "No active song in egaf-ncm"))
    (let* ((sid (plist-get song :id))
           (name (or (plist-get song :name) "未知歌曲"))
           (artist (or (plist-get song :artist) ""))
           (pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
           (ts (egaf-ncm-api-format-sec pos))
           (label (if (string-empty-p artist)
                      (format "♪ %s (%s)" name ts)
                    (format "♪ %s - %s (%s)" name artist ts)))
           (link (format "[[netease:song:%s@%d][%s]]" sid pos label))
           (linfo (and (not no-lyric) (egaf-ncm--live-lyric-info app)))
           (ltxt (plist-get linfo :lyric))
           (full (if (and (stringp ltxt) (not (string-empty-p ltxt)))
                     (format "%s — \"%s\"" link ltxt)
                   link)))
      (if (or buffer-read-only (derived-mode-p 'egaf-mode))
          (progn
            (kill-new full)
            (when app
              (egaf-ncm-api-notify
               app "已复制 Org 时间戳链接，可直接 C-y 粘贴" 'success 2.0))
            (unless noninteractive
              (message "[NetEase] 已复制 Org 链接：%s" full)))
        (insert full))
      link)))

(with-eval-after-load 'ol
  (org-link-set-parameters "netease" :follow #'egaf-ncm-org-open-link))

(defun egaf-ncm--bookmark-make (app)
  "Construct an Emacs `bookmark.el' record for APP (`C-x r m')."
  (let ((nav (egaf-untracked (egaf-get app :nav)))
        (det (egaf-untracked (egaf-get app :detail)))
        (lrc-open (egaf-untracked (egaf-get app :lyrics-open)))
        (song (egaf-untracked (egaf-get app :current-song)))
        (pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))))
    (cond
     ((and (not lrc-open) (eq nav 'detail) det (plist-get det :id))
      (cons (format "NetEase: %s" (or (plist-get det :title) "歌单详情"))
            (list (cons 'kind (or (plist-get det :kind) 'playlist))
                  (cons 'collection-id (plist-get det :id))
                  (cons 'title (or (plist-get det :title) "歌单")))))
     ((and song (plist-get song :id))
      (cons (format "NetEase: ♪ %s - %s (%s)"
                    (or (plist-get song :name) "")
                    (or (plist-get song :artist) "")
                    (egaf-ncm-api-format-sec pos))
            (list (cons 'kind 'song)
                  (cons 'song-id (plist-get song :id))
                  (cons 'pos pos)
                  (cons 'lyrics lrc-open)
                  (cons 'nav nav))))
     (t
      (cons (format "NetEase: %s" nav)
            (list (cons 'kind 'view) (cons 'nav nav)))))))

(defun egaf-ncm--bookmark-jump (app rec)
  "Restore `egaf-ncm' state on APP from Emacs bookmark REC (`C-x r b')."
  (let ((cl (egaf-ncm--client app))
        (kind (alist-get 'kind rec)))
    (pcase kind
      ((or 'playlist 'album 'artist 'podcast)
       (egaf-set app :lyrics-open nil)
       (egaf-set app :nav 'detail)
       (egaf-ncm-api-load-collection
        cl app kind (alist-get 'collection-id rec)
        (or (alist-get 'title rec) "收藏")))
      ('song
       (let ((sid (alist-get 'song-id rec))
             (pos (float (or (alist-get 'pos rec) 0.0))))
         (when (alist-get 'nav rec)
           (egaf-ncm-ui--select-nav app (alist-get 'nav rec)))
         (egaf-set app :lyrics-open (not (null (alist-get 'lyrics rec))))
         (egaf-ncm-org-open-link (format "song:%s@%.1f" sid pos))))
      (_
       (when-let* ((nav (alist-get 'nav rec)))
         (egaf-ncm-ui--select-nav app nav))))))

;;;; 6. Interactive Minibuffer Pickers (`completing-read')

(defun egaf-ncm-quick-queue ()
  "Jump to any song in the current NetEase play queue via `completing-read'."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (q (and app (egaf-untracked (egaf-get app :queue)))))
    (unless (consp q)
      (user-error "Current play queue is empty"))
    (let* ((items (cl-loop for s in q for i from 0
                           collect (cons (format "%02d. %s - %s (%s)"
                                                 (1+ i)
                                                 (or (plist-get s :name) "")
                                                 (or (plist-get s :artist) "")
                                                 (or (plist-get s :duration-str) ""))
                                         i)))
           (choice (completing-read "播放队列跳播: " items nil t))
           (idx (cdr (assoc choice items))))
      (when idx
        (egaf-ncm-api-queue-jump cl app idx)))))

(defun egaf-ncm-quick-playlist ()
  "Choose and play any personal or recommended NetEase playlist via minibuffer."
  (interactive)
  (let* ((app (egaf-ncm-app t))
         (cl (egaf-ncm--client app))
         (pls (egaf-ncm-playlists app)))
    (unless (consp pls)
      (user-error "No playlists loaded yet"))
    (let* ((items (mapcar (lambda (p)
                            (cons (format "%s (%d 首)"
                                          (or (plist-get p :name) "")
                                          (or (plist-get p :track-count) 0))
                                  p))
                          pls))
           (choice (completing-read "切换歌单: " items nil t))
           (pl (cdr (assoc choice items))))
      (when pl
        (when (egaf-has-view-p app)
          (egaf-ncm-ui--open-playlist app pl))
        (egaf-ncm-api-play-playlist-id
         cl app (plist-get pl :id) (plist-get pl :name))))))

(defun egaf-ncm-quick-search (query)
  "Search NetEase Cloud Music for QUERY from minibuffer and open results."
  (interactive "s网易云搜索: ")
  (let ((q (string-trim (or query ""))))
    (unless (string-empty-p q)
      (let* ((app (egaf-ncm-app 'gui))
             (cl (egaf-ncm--client app)))
        (when (and app cl)
          (egaf-batch
            (egaf-set app :search-draft q)
            (egaf-set app :search-query q)
            (egaf-set app :search-popover-open nil)
            (egaf-set app :lyrics-open nil)
            (egaf-set app :nav 'search))
          (egaf-ncm-api-search cl app q))))))

;;;; 7. Declarative EGAF Action/Query Tables & Magit-Style `transient' Panel

(defun egaf-ncm--actions ()
  "Return declarative programmable `:actions' table for `egaf-ncm'."
  (list
   (list :play-pause
         (lambda (a) (egaf-ncm-api-toggle-play (egaf-ncm--client a) a))
         :doc "播放 / 暂停切换" :keys "SPC")
   (list :play
         (lambda (a)
           (unless (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
             (egaf-ncm-api-toggle-play (egaf-ncm--client a) a)))
         :doc "开始或继续播放")
   (list :pause
         (lambda (a)
           (when (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
             (egaf-ncm-api-toggle-play (egaf-ncm--client a) a)))
         :doc "暂停播放")
   (list :next
         (lambda (a) (egaf-ncm-api-step (egaf-ncm--client a) a 1))
         :doc "下一首曲目" :keys "n")
   (list :prev
         (lambda (a) (egaf-ncm-api-step (egaf-ncm--client a) a -1))
         :doc "上一首曲目" :keys "p")
   (list :seek
         (lambda (a sec &optional rel)
           (if rel
               (egaf-ncm-api-seek-relative (egaf-ncm--client a) a sec)
             (egaf-ncm-api-seek (egaf-ncm--client a) a sec)))
         :doc "跳转播放进度 `(SEC &optional RELATIVE)'")
   (list :set-volume
         (lambda (a vol) (egaf-ncm-api-set-volume (egaf-ncm--client a) a vol))
         :doc "设置音量 `(0..100)'")
   (list :adjust-volume
         (lambda (a delta) (egaf-ncm-api-adjust-volume (egaf-ncm--client a) a delta))
         :doc "增减音量百分比")
   (list :set-speed
         (lambda (a spd) (egaf-ncm-api-set-speed (egaf-ncm--client a) a spd))
         :doc "设置播放倍速 `(0.5..2.0)'")
   (list :set-eq
         (lambda (a preset)
           (egaf-ncm-api-set-eq (egaf-ncm--client a) a
                                    (egaf-ncm--norm-sym preset)))
         :doc "切换均衡器音效 (`flat'/`pop'/`rock'/`vocal'/`bass'/`classic')")
   (list :set-quality
         (lambda (a level)
           (egaf-ncm-api-set-quality
            (egaf-ncm--client a) a
            (downcase (string-remove-prefix ":" (format "%s" level)))))
         :doc "切换音质档位 (`standard'/`exhigh'/`lossless'/`hires')")
   (list :set-font
         (lambda (a preset)
           (egaf-ncm-ui-apply-style
            a nil (if (and (consp preset) (keywordp (car preset)))
                      preset
                    (egaf-normalize-typography-id preset))))
         :doc "切换中英文排版字体组合 (`wenkai'/`source-sans'/`source-serif'/`sarasa'/`emacs'/`system')")
   (list :cycle-theme
         #'egaf-ncm--cycle-theme
         :doc "循环切换原生 / 亮色 / 黑胶暗夜主题" :keys "t")
   (list :cycle-font
         #'egaf-ncm--cycle-font
         :doc "循环切换中英文排版字体组合" :keys "F")
   (list :refresh
         (lambda (a)
           (let ((cl (egaf-ncm--client a)))
             (egaf-ncm-api-clear-cache cl)
             (egaf-ncm-api-load-home cl a)))
         :doc "刷新推荐首页与歌单缓存" :keys "g")
   (list :search
         (lambda (a &optional query)
           (cond
            ((and (stringp query) (not (string-empty-p (string-trim query))))
             (egaf-ncm-quick-search query))
            ((egaf-has-view-p a)
             (egaf-batch
               (when (egaf-untracked (egaf-get a :lyrics-open))
                 (egaf-set a :lyrics-open nil))
               (egaf-set a :search-popover-open t))
             (egaf-focus a 'ncm-search-input))
            (t
             (call-interactively #'egaf-ncm-quick-search))))
         :doc "聚焦曲库搜索框（无窗口时从 minibuffer 搜索）" :keys "/")
   (list :settings
         (lambda (a)
           (if (egaf-has-view-p a)
               (egaf-ncm-ui-toggle-settings a)
             (egaf-ncm-settings)))
         :doc "打开或关闭偏好设置页" :keys ",")
   (list :set-repeat
         (lambda (a mode)
           (egaf-ncm-api-set-repeat (egaf-ncm--client a) a
                                        (egaf-ncm--norm-sym mode)))
         :doc "切换播放循环模式 (`list'/`single'/`shuffle'/`off')")
   (list :cycle-repeat
         (lambda (a) (egaf-ncm-api-cycle-repeat (egaf-ncm--client a) a))
         :doc "轮换列表循环 / 单曲循环 / 随机播放" :keys "r")
   (list :set-sleep
         (lambda (a mode)
           (egaf-ncm-api-set-sleep
            (egaf-ncm--client a) a (if (memq mode '(off :off)) nil mode)))
         :doc "设定定时关闭 (`nil', `after-track', 或分钟数)")
   (list :like-current
         (lambda (a)
           (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
             (egaf-ncm-api-toggle-like (egaf-ncm--client a) a (plist-get s :id))))
         :doc "红心喜欢 / 取消喜欢当前歌曲" :keys "f")
   (list :play-song
         (lambda (a id-or-q)
           (egaf-ncm-api-play-query (egaf-ncm--client a) a id-or-q))
         :doc "按歌曲 ID 或关键词直接点播")
   (list :play-playlist
         (lambda (_a id-or-name) (egaf-ncm-play-playlist id-or-name))
         :doc "按歌单 ID 或名称模糊匹配直接播放")
   (list :play-daily
         (lambda (a)
           (egaf-ncm-api-play-collection-kind
            (egaf-ncm--client a) a 'daily "每日推荐"))
         :doc "一键播放今日每日推荐" :keys "d")
   (list :play-liked
         (lambda (a)
           (egaf-ncm-api-play-collection-kind
            (egaf-ncm--client a) a 'liked "我喜欢的音乐"))
         :doc "一键播放我喜欢的音乐" :keys "K")
   (list :play-fm
         (lambda (a)
           (egaf-ncm-api-play-collection-kind
            (egaf-ncm--client a) a 'fm "私人漫游 FM"))
         :doc "一键开启私人漫游 FM" :keys "m")
   (list :goto
         (lambda (_a view) (egaf-ncm-goto view))
         :doc "跳转指定 GUI 视图")
   (list :toggle-lyrics
         (lambda (a)
           (if (not (egaf-has-view-p a))
               (egaf-ncm-goto-lyrics)
             (egaf-update a :lyrics-open #'not)
             (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
               (egaf-ncm-api-load-lyric (egaf-ncm--client a) a (plist-get s :id)))))
         :doc "开关全屏黑胶同步歌词" :keys "l")
   (list :toggle-comments
         (lambda (a)
           (if (not (egaf-has-view-p a))
               (egaf-ncm-goto-comments)
             (if (egaf-untracked (egaf-get a :comments-open))
                 (egaf-batch
                   (egaf-set a :comments-open nil)
                   (egaf-set a :comment-reply-target nil))
               (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
                 (egaf-set a :queue-open nil)
                 (egaf-ncm-api-load-comments (egaf-ncm--client a) a s)))))
         :doc "开关当前歌曲评论抽屉" :keys "c")
   (list :toggle-queue
         (lambda (a)
           (if (not (egaf-has-view-p a))
               (egaf-ncm-goto 'queue)
             (let ((open (not (egaf-untracked (egaf-get a :queue-open)))))
               (egaf-batch
                 (when open
                   (egaf-set a :comments-open nil)
                   (egaf-set a :comment-reply-target nil))
                 (egaf-set a :queue-open open)))))
         :doc "开关右侧播放列表抽屉" :keys "u")
   (list :copy-lyric
         (lambda (_a &optional full) (egaf-ncm-copy-lyric full))
         :doc "复制当前句或整首歌词到 kill-ring")
   (list :lyrics-buffer
         (lambda (_a) (egaf-ncm-lyrics-buffer))
         :doc "在 Emacs 原生 `*NetEase Lyrics*' Buffer 中打开可点击跳播歌词")
   (list :quit
         (lambda (_a) (egaf-ncm-quit))
         :doc "退出客户端并停止后台 mpv 播放" :keys "Q")))

(defun egaf-ncm--queries ()
  "Return declarative domain `:queries' table for `egaf-ncm'."
  (list
   (list :current-song #'egaf-ncm-current-song
         :doc "当前曲目快照 `(:id :name :artist :pos :duration :play-state :liked ...)'")
   (list :current-lyric #'egaf-ncm-current-lyric
         :doc "当前时间戳同步歌词 `(:lyric :trans :index :sec)'")
   (list :queue #'egaf-ncm-queue
         :doc "当前播放队列全部曲目列表")
   (list :playlists #'egaf-ncm-playlists
         :doc "已加载的个人与推荐歌单列表")))

(defun egaf-ncm--transient-banner (app)
  "Render live Now-Playing + Active-Lyric header string for `transient'."
  (let* ((a (or app (egaf-ncm-app nil)))
         (s (and a (egaf-ncm-current-song a)))
         (l (and a (egaf-ncm-current-lyric a))))
    (if (null s)
        "网易云音乐 (NetEase Cloud Music) — 就绪（尚未播放，可直接点播或打开界面）"
      (let* ((playing (eq (plist-get s :play-state) 'playing))
             (icon (if playing "▶" "⏸"))
             (heart (if (plist-get s :liked) " ♥" ""))
             (pos (egaf-ncm-api-format-sec (plist-get s :pos)))
             (dur (egaf-ncm-api-format-sec (plist-get s :duration)))
             (eq-lbl (egaf-ncm-api-eq-label (plist-get s :eq)))
             (ltxt (plist-get l :lyric)))
        (concat
         (format "%s %s - %s%s   [%s / %s · 音量 %.0f%% · %s · %.3gx]"
                 icon
                 (plist-get s :name)
                 (plist-get s :artist)
                 heart pos dur
                 (plist-get s :volume)
                 eq-lbl
                 (plist-get s :speed))
         (if (and (stringp ltxt) (not (string-empty-p ltxt)))
             (format "   ♪ %s" (egaf-ncm--truncate-str ltxt 34))
           ""))))))

(egaf-ui-define-transient egaf-ncm-dispatch egaf-ncm
  "Open the Magit-style NetEase Cloud Music control panel from any buffer."
  :banner #'egaf-ncm--transient-banner
  (("播放控制"
    ("SPC" "播放 / 暂停"  :action :play-pause :transient t)
    ("n"   "下一首曲目"   :action :next :transient t)
    ("p"   "上一首曲目"   :action :prev :transient t)
    ("["   "快退 5 秒"    :action :seek :args (-5.0 t) :transient t)
    ("]"   "快进 5 秒"    :action :seek :args (5.0 t) :transient t)
    ("-"   "音量 -5%"     :action :adjust-volume :args (-5) :transient t)
    ("="   "音量 +5%"     :action :adjust-volume :args (5) :transient t)
    ("f"   "红心喜欢切换" :action :like-current :transient t))
   ("音效与模式"
    ("a" "切换音质档位"  #'egaf-ncm-set-quality)
    ("e" "切换均衡器 EQ" #'egaf-ncm-set-eq)
    ("v" "设置播放倍速"  #'egaf-ncm-set-speed)
    ("r" "轮换循环/随机" :action :cycle-repeat :transient t)
    ("z" "定时自动暂停"  #'egaf-ncm-set-sleep-timer))
   ("一键点播"
    ("d" "播放每日推荐"   :action :play-daily)
    ("K" "播放我喜欢的歌" :action :play-liked)
    ("m" "开启私人漫游"   :action :play-fm)
    ("P" "选歌单播放"     #'egaf-ncm-quick-playlist)
    ("J" "当前队列跳播"   #'egaf-ncm-quick-queue)
    ("S" "关键词直接点播" #'egaf-ncm-play-song)
    ("/" "搜索 / 聚焦搜索框" :action :search)))
  (("界面导航"
    ("o" "打开网易云主窗口" #'egaf-ncm)
    ("s" "迷你侧边栏开关"   #'egaf-ncm-sidebar)
    ("l" "全屏黑胶歌词页"   :action :toggle-lyrics)
    ("c" "歌曲评论区抽屉"   :action :toggle-comments)
    ("u" "播放队列抽屉"     :action :toggle-queue)
    ("1" "推荐首页"         :action :goto :args (home))
    ("2" "精选广场 / 排行"  :action :goto :args (featured))
    ("3" "播客电台"         :action :goto :args (podcast))
    ("4" "私人漫游视图"     :action :goto :args (fm))
    ("5" "每日推荐视图"     :action :goto :args (daily))
    ("6" "我喜欢的音乐视图" :action :goto :args (liked))
    ("7" "我的收藏夹"       :action :goto :args (collections))
    ("8" "本地无损下载"     :action :goto :args (downloads)))
   ("外观与 Emacs 生态"
    ("t"       "切换外观主题"       :action :cycle-theme :transient t)
    ("F"       "切换中英排版字体"   :action :cycle-font :transient t)
    (","       "外观与偏好设置"     :action :settings)
    ("g"       "刷新推荐与歌单"     :action :refresh :transient t)
    ("M"       "开关底栏 Mode-Line 歌词" #'egaf-ncm-mode-line-mode :transient t)
    ("L"       "歌词 Buffer (RET 跳播)" #'egaf-ncm-lyrics-buffer)
    ("w"       "复制当前句歌词"     #'egaf-ncm-copy-lyric)
    ("O"       "插入/复制 Org 时间戳链接" #'egaf-ncm-org-insert-link)
    ("C-x C-q" "原位可视化编辑"     #'egaf-dom-toggle-edit)
    ("C-c C-j" "跳转列表区块"       #'egaf-dom-goto-collection)
    ("Q"       "退出客户端 (停音乐)" :action :quit))))

(defun egaf-ncm-goto-lyrics ()
  "Open `egaf-ncm' GUI directly on the full-screen black-vinyl lyrics view."
  (interactive)
  (egaf-ncm-goto 'lyrics))

(defun egaf-ncm-goto-comments ()
  "Open `egaf-ncm' GUI with the current track's comments drawer open."
  (interactive)
  (egaf-ncm-goto 'comments))

(provide 'egaf-ncm-emacs)
;;; egaf-ncm-emacs.el ends here
