;;; egaf-netease-emacs.el --- Programmable Elisp API & Emacs bridges for egaf-netease -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;;; Commentary:
;; Complete programmable Elisp domain API and Emacs ecosystem integration for
;; `egaf-netease':
;; - Headless-capable background controller (`egaf-netease-app' / `:headless t')
;;   driving `mpv.sock' and persistent Keep-Alive NetEase workers without
;;   requiring a GUI window, upgrading seamlessly when `M-x egaf-netease' opens.
;; - Pure-data queries (`current-song', `current-lyric', `queue', `playlists').
;; - Transport, EQ, speed, quality, repeat, sleep-timer, and direct content
;;   commands (`play-song', `play-playlist', `play-daily', `play-liked', `play-fm').
;; - Magit-style `transient' control panel (`M-x egaf-netease-dispatch' / `?').
;; - Interactive clickable `*NetEase Lyrics*' buffer (`RET' seeks timestamp),
;;   `egaf-netease-mode-line-mode', `org-mode' `netease:' links, and `bookmark.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-netease-api)

(declare-function egaf-netease "egaf-netease" ())
(declare-function egaf-netease-sidebar "egaf-netease" ())
(declare-function egaf-netease-ui--open-playlist "egaf-netease-ui" (app pl))
(declare-function egaf-netease-ui--select-nav "egaf-netease-ui" (app target))
(declare-function egaf-netease-ui--open-comments "egaf-netease-ui" (app song))
(declare-function org-link-set-parameters "ol" (type &rest parameters))

(defcustom egaf-netease-mode-line-max-width 44
  "Maximum character width of the `egaf-netease-mode-line-mode' indicator."
  :type 'integer
  :group 'egaf-netease)

(defcustom egaf-netease-mode-line-show-lyric t
  "When non-nil, show the active lyric line inside `egaf-netease-mode-line-mode'."
  :type 'boolean
  :group 'egaf-netease)

(defvar egaf-netease--mode-line-string ""
  "Cached propertized mode-line string rendered by `egaf-netease-mode-line-mode'.")
(put 'egaf-netease--mode-line-string 'risky-local-variable t)

(defvar-keymap egaf-netease-map
  :doc "User-customizable sparse keymap for `egaf-netease' buffers.
Bindings added here via `keymap-set' take precedence over built-in shortcuts."
  "?" #'egaf-netease-dispatch
  "L" #'egaf-netease-lyrics-buffer
  "w" #'egaf-netease-copy-lyric
  "f" #'egaf-netease-like-current)

;;;; Headless & GUI Instance Resolution

(defun egaf-netease-app (&optional ensure)
  "Return live `egaf-netease' `egaf-app' instance, or nil when inactive.
When ENSURE is `'gui' or `:gui', opens or promotes the GUI window.
When ENSURE is any other non-nil value (such as t), silently starts
`egaf-netease' in headless background mode if not already running."
  (let ((active (or (egaf-app-find 'egaf-netease)
                    (egaf-app-find 'egaf-netease-sidebar))))
    (cond
     ((memq ensure '(gui :gui))
      (egaf-app-ensure 'egaf-netease))
     (active
      active)
     (ensure
      (egaf-app-ensure 'egaf-netease :headless t))
     (t nil))))

(defun egaf-netease--client (app)
  "Return `egaf-netease-client' attached to APP."
  (and app (egaf-untracked (egaf-get app :client))))

(defun egaf-netease--norm-sym (val)
  "Normalize keyword, string, or symbol VAL to a plain lowercase symbol."
  (cond
   ((keywordp val) (intern (downcase (substring (symbol-name val) 1))))
   ((symbolp val) (intern (downcase (symbol-name val))))
   ((stringp val) (intern (downcase (string-remove-prefix ":" (string-trim val)))))
   (t val)))

(defun egaf-netease--live-lyric-info (app)
  "Return active lyric plist for APP's current playback timestamp, or nil."
  (when (and app (egaf-live-p app))
    (let* ((song (egaf-untracked (egaf-get app :current-song)))
           (lines (egaf-untracked (egaf-get app :lyric-lines)))
           (trans (egaf-untracked (egaf-get app :lyric-trans)))
           (off (float (or (egaf-untracked (egaf-get app :lyric-offset)) 0.0)))
           (pos (+ (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)) off))
           (idx (egaf-netease-api-active-lyric-index lines pos)))
      (when (and (>= idx 0) (< idx (length lines)))
        (let* ((entry (nth idx lines))
               (sec (car entry))
               (txt (cdr entry))
               (tr (and (consp trans) (egaf-netease-api-lyric-trans-at trans sec))))
          (list :lyric txt
                :trans tr
                :index idx
                :sec sec
                :offset off
                :song-id (and song (plist-get song :id))
                :song-name (and song (plist-get song :name))))))))

(defun egaf-netease--truncate-str (str max-len)
  "Truncate STR cleanly to MAX-LEN characters with ellipsis."
  (let ((s (string-trim (or str ""))))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

;;;; 1. Pure-Data Domain Queries (Elisp Scripting & Introspection)

(defun egaf-netease-current-song (&optional app)
  "Return pure-data plist snapshot of the active NetEase track, or nil."
  (when-let* ((a (or app (egaf-netease-app t)))
              (song (egaf-untracked (egaf-get a :current-song))))
    (let* ((sid (plist-get song :id))
           (liked-ids (egaf-untracked (egaf-get a :liked-ids)))
           (liked (not (null (cl-member sid liked-ids
                                        :test #'egaf-netease-api--id-equal)))))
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

(defun egaf-netease-current-lyric (&optional app)
  "Return pure-data plist for the currently active lyric line, or nil."
  (egaf-netease--live-lyric-info (or app (egaf-netease-app t))))

(defun egaf-netease-queue (&optional app)
  "Return list of song plists in the active NetEase playback queue."
  (when-let* ((a (or app (egaf-netease-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :queue)))))

(defun egaf-netease-playlists (&optional app)
  "Return deduplicated list of personal, recommended, and chart playlists."
  (when-let* ((a (or app (egaf-netease-app t))))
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

(defvar egaf-netease--mode-line-map
  (let ((m (make-sparse-keymap)))
    (define-key m [mode-line mouse-1]
      (lambda (_ev) (interactive "e") (egaf-netease-play-pause)))
    (define-key m [mode-line mouse-2]
      (lambda (_ev) (interactive "e") (egaf-netease)))
    (define-key m [mode-line mouse-3]
      (lambda (_ev) (interactive "e") (egaf-netease-next)))
    m)
  "Mouse keymap for clickable `egaf-netease-mode-line-mode' segment.")

(defun egaf-netease--format-mode-line (&optional app)
  "Format propertized mode-line status segment from APP (or active app)."
  (let* ((a (or app (egaf-netease-app nil)))
         (song (and a (egaf-live-p a) (egaf-untracked (egaf-get a :current-song))))
         (st (and a (egaf-live-p a) (egaf-untracked (egaf-get a :play-state)))))
    (if (null song)
        ""
      (let* ((playing (eq st 'playing))
             (glyph (if playing "♪" "⏸"))
             (name (or (plist-get song :name) ""))
             (artist (or (plist-get song :artist) ""))
             (linfo (and egaf-netease-mode-line-show-lyric
                         (egaf-netease--live-lyric-info a)))
             (ltxt (plist-get linfo :lyric))
             (body (if (and (stringp ltxt) (not (string-empty-p ltxt)))
                       (format "%s · %s" name ltxt)
                     (if (string-empty-p artist)
                         name
                       (format "%s - %s" name artist))))
             (clipped (egaf-netease--truncate-str
                       body (max 12 (or egaf-netease-mode-line-max-width 44))))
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
           'local-map egaf-netease--mode-line-map))))))

(defun egaf-netease--refresh-mode-line (&optional app)
  "Refresh cached mode-line status text for APP and trigger redisplay."
  (when (bound-and-true-p egaf-netease-mode-line-mode)
    (let ((next (egaf-netease--format-mode-line app)))
      (unless (equal next egaf-netease--mode-line-string)
        (setq egaf-netease--mode-line-string next)
        (force-mode-line-update t)))))

(define-minor-mode egaf-netease-mode-line-mode
  "Show live NetEase Cloud Music playback status and lyrics in `mode-line'.
Automatically starts a zero-window headless `egaf-netease' session if needed."
  :global t
  :group 'egaf-netease
  (if egaf-netease-mode-line-mode
      (progn
        (add-hook 'egaf-netease-state-change-hook #'egaf-netease--refresh-mode-line)
        (unless (member '(:eval egaf-netease--mode-line-string) global-mode-string)
          (setq global-mode-string
                (append global-mode-string (list '(:eval egaf-netease--mode-line-string)))))
        (let* ((a (egaf-netease-app t))
               (cl (egaf-netease--client a)))
          (egaf-netease--refresh-mode-line a)
          (when (and a cl)
            (when-let* ((song (egaf-untracked (egaf-get a :current-song)))
                        (sid (plist-get song :id)))
              (unless (egaf-untracked (egaf-get a :lyric-lines))
                (egaf-netease-api-load-lyric cl a sid)))
            (egaf-netease-api-poll-status cl a nil t)
            (egaf-netease-api--sync-clock cl a))))
    (remove-hook 'egaf-netease-state-change-hook #'egaf-netease--refresh-mode-line)
    (setq global-mode-string
          (delete '(:eval egaf-netease--mode-line-string) global-mode-string))
    (setq egaf-netease--mode-line-string "")
    (force-mode-line-update t)))

;;;; 3. Transport, Audio, EQ, Speed, Quality, Repeat & Like Commands

(defun egaf-netease-play-pause ()
  "Toggle NetEase playback globally (headless-capable, zero window popup)."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-toggle-play cl app)))

(defun egaf-netease-play ()
  "Start or resume NetEase playback idempotently."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (st (egaf-untracked (egaf-get app :play-state))))
    (unless (eq st 'playing)
      (egaf-netease-api-toggle-play cl app))
    'playing))

(defun egaf-netease-pause ()
  "Pause NetEase playback idempotently if currently playing."
  (interactive)
  (let* ((app (egaf-netease-app nil))
         (cl (egaf-netease--client app)))
    (if (and app (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
        (egaf-netease-api-toggle-play cl app)
      (egaf-netease-api--mpv-send ["set_property" "pause" t]))
    'paused))

(defun egaf-netease-next ()
  "Skip to the next track globally from any Emacs buffer."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-step cl app 1)))

(defun egaf-netease-prev ()
  "Return to the previous track globally from any Emacs buffer."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-step cl app -1)))

(defun egaf-netease-seek (seconds &optional relative)
  "Seek NetEase playback to SECONDS (or by delta SECONDS when RELATIVE is t)."
  (interactive "nSeek seconds: \nP")
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (if relative
        (egaf-netease-api-seek-relative cl app seconds)
      (egaf-netease-api-seek cl app seconds))))

(defun egaf-netease-set-volume (percent)
  "Set NetEase playback volume to PERCENT (0..100)."
  (interactive "nVolume (0-100): ")
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-set-volume cl app percent)))

(defun egaf-netease-set-speed (speed)
  "Set NetEase playback speed multiplier SPEED (0.5..2.0)."
  (interactive "nPlayback speed (0.5-2.0): ")
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-set-speed cl app speed)))

(defun egaf-netease-set-eq (preset)
  "Apply equalizer PRESET (`flat', `pop', `rock', `vocal', `bass', `classic')."
  (interactive
   (list (intern
          (completing-read
           "音效均衡器 (EQ): "
           '("flat" "pop" "rock" "vocal" "bass" "classic") nil t))))
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (sym (egaf-netease--norm-sym preset)))
    (egaf-netease-api-set-eq cl app sym)))

(defun egaf-netease-set-quality (level)
  "Set preferred audio quality LEVEL (`standard', `exhigh', `lossless', `hires')."
  (interactive
   (list (completing-read
          "音频音质: " '("lossless" "hires" "exhigh" "standard") nil t)))
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (str (downcase (string-remove-prefix ":" (format "%s" level)))))
    (egaf-netease-api-set-quality cl app str)))

(defun egaf-netease-set-repeat (mode)
  "Set repeat/shuffle MODE (`list', `single', `shuffle', or `off')."
  (interactive
   (list (intern
          (completing-read
           "播放模式: " '("list" "single" "shuffle" "off") nil t))))
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (sym (egaf-netease--norm-sym mode)))
    (egaf-netease-api-set-repeat cl app sym)))

(defun egaf-netease-set-sleep-timer (&optional mode)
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
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (norm (if (memq mode '(off :off)) nil mode)))
    (egaf-netease-api-set-sleep cl app norm)))

(defun egaf-netease-like-current ()
  "Toggle red-heart like status on the currently active NetEase track."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (song (egaf-untracked (egaf-get app :current-song))))
    (unless (and song (plist-get song :id))
      (user-error "当前没有正在播放或选中的曲目"))
    (egaf-netease-api-toggle-like cl app (plist-get song :id))))

;;;; 4. Direct Headless / GUI Content Playing & View Navigation

(defun egaf-netease-play-song (id-or-query)
  "Play NetEase song by numeric ID or search keyword ID-OR-QUERY."
  (interactive "s点播歌曲 (ID 或关键词): ")
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-play-query cl app id-or-query)))

(defun egaf-netease-play-playlist (id-or-name)
  "Play NetEase playlist by numeric ID or exact/substring name ID-OR-NAME."
  (interactive "s播放歌单 (ID 或歌单名): ")
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (raw (string-trim (format "%s" (or id-or-name ""))))
         (num-p (string-match-p "\\`[0-9]+\\'" raw)))
    (when (string-empty-p raw)
      (user-error "Playlist ID or name must not be empty"))
    (if num-p
        (egaf-netease-api-play-playlist-id
         cl app (string-to-number raw) (format "歌单 #%s" raw))
      (let* ((needle (downcase raw))
             (pls (egaf-netease-playlists app))
             (hit (or (cl-find-if (lambda (p)
                                    (string= (downcase (or (plist-get p :name) "")) needle))
                                  pls)
                      (cl-find-if (lambda (p)
                                    (string-search needle (downcase (or (plist-get p :name) ""))))
                                  pls))))
        (if hit
            (egaf-netease-api-play-playlist-id
             cl app (plist-get hit :id) (plist-get hit :name))
          (egaf-netease-api--run-node
           cl (list "raw" "cloudsearch/pc"
                    (json-encode `((s . ,raw) (type . 1000) (limit . 5) (offset . 0))))
           (lambda (data err)
             (when (egaf-live-p app)
               (let* ((res (and (null err) (plist-get data :result)))
                      (p0 (car (and (listp res) (plist-get res :playlists)))))
                 (if (and (listp p0) (plist-get p0 :id))
                     (egaf-netease-api-play-playlist-id
                      cl app (plist-get p0 :id) (or (plist-get p0 :name) raw))
                   (egaf-netease-api-notify
                    app (format "未找到歌单「%s」" raw) 'warning 2.4)))))))))))

(defun egaf-netease-play-daily ()
  "Load and play today's NetEase Daily Recommendations (`每日推荐')."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-play-collection-kind cl app 'daily "每日推荐")))

(defun egaf-netease-play-liked ()
  "Load and play the user's Liked Music (`我喜欢的音乐')."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-play-collection-kind cl app 'liked "我喜欢的音乐")))

(defun egaf-netease-play-fm ()
  "Load and play Private Roaming FM (`私人漫游')."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app)))
    (egaf-netease-api-play-collection-kind cl app 'fm "私人漫游 FM")))

(defun egaf-netease-goto (view)
  "Open or focus `egaf-netease' GUI at VIEW.
Supported VIEWs: `home', `featured', `podcast', `fm', `daily', `liked',
`collections', `rank', `recent', `downloads', `lyrics', `comments', `queue'."
  (interactive
   (list (intern
          (completing-read
           "跳转视图: "
           '("home" "featured" "podcast" "fm" "daily" "liked"
             "collections" "rank" "recent" "downloads"
             "lyrics" "comments" "queue")
           nil t))))
  (let* ((app (egaf-netease-app 'gui))
         (cl (egaf-netease--client app))
         (v (egaf-netease--norm-sym view)))
    (pcase v
      ('lyrics
       (egaf-set app :lyrics-open t)
       (when-let* ((s (egaf-untracked (egaf-get app :current-song))))
         (egaf-netease-api-load-lyric cl app (plist-get s :id))))
      ('comments
       (when-let* ((s (egaf-untracked (egaf-get app :current-song))))
         (egaf-netease-ui--open-comments app s)))
      ('queue
       (egaf-set app :queue-open t))
      (_
       (egaf-batch
         (egaf-set app :lyrics-open nil)
         (egaf-set app :queue-open nil))
       (egaf-netease-ui--select-nav app v)))
    v))

;;;; 5. Native Emacs Lyrics Buffer, Copy Lyric, Org Links & Bookmarks

(defun egaf-netease-copy-lyric (&optional full)
  "Copy current lyric line (or full lyrics when FULL / `C-u') to `kill-ring'."
  (interactive "P")
  (let* ((app (egaf-netease-app t))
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
                                         (egaf-netease-api-lyric-trans-at trans sec))))
                           (if (and (stringp tr) (not (string-empty-p tr)))
                               (format "[%s] %s\n        %s"
                                       (egaf-netease-api-format-sec sec) txt tr)
                             (format "[%s] %s"
                                     (egaf-netease-api-format-sec sec) txt))))
                       lines)))
                 (string-join (cons header (cons "" body)) "\n"))
             (let ((info (egaf-netease--live-lyric-info app)))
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
                 (egaf-netease--truncate-str (replace-regexp-in-string "\n+" " / " text) 56)))
      text)))

(defvar egaf-netease--lyrics-buffer-map
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "RET")
                (lambda ()
                  (interactive)
                  (when-let* ((sec (get-text-property (point) 'egaf-netease-sec)))
                    (egaf-netease-seek sec)
                    (message "[NetEase] 已跳转至 [%s]"
                             (egaf-netease-api-format-sec sec)))))
    (define-key km (kbd "SPC") #'egaf-netease-play-pause)
    (define-key km (kbd "n")   #'egaf-netease-next)
    (define-key km (kbd "p")   #'egaf-netease-prev)
    (define-key km (kbd "f")   #'egaf-netease-like-current)
    (define-key km (kbd "w")   #'egaf-netease-copy-lyric)
    (define-key km (kbd "g")   #'egaf-netease-lyrics-buffer)
    (define-key km (kbd "?")   #'egaf-netease-dispatch)
    (define-key km (kbd "o")
                (lambda ()
                  (interactive)
                  (let* ((app (egaf-netease-app t))
                         (song (and app (egaf-untracked (egaf-get app :current-song))))
                         (sec (round (float (or (get-text-property (point) 'egaf-netease-sec)
                                                (and app (egaf-untracked (egaf-get app :pos-sec)))
                                                0.0)))))
                    (when song
                      (let ((lnk (format "[[netease:song:%s@%d][♪ %s - %s (%s)]]"
                                         (plist-get song :id) sec
                                         (or (plist-get song :name) "")
                                         (or (plist-get song :artist) "")
                                         (egaf-netease-api-format-sec sec))))
                        (kill-new lnk)
                        (message "[NetEase] 已复制 Org 链接：%s" lnk))))))
    km)
  "Interactive keymap for `*NetEase Lyrics*' native Emacs buffer.")

(defun egaf-netease-lyrics-buffer ()
  "Project active song's timestamped bilingual lyrics into `*NetEase Lyrics*'.
Press `RET' on any line to seek playback to that timestamp, `SPC' to pause,
`n'/`p' to skip tracks, `o' to copy an Org link, or `q' to quit."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (song (egaf-untracked (egaf-get app :current-song)))
         (lines (egaf-untracked (egaf-get app :lyric-lines)))
         (trans (egaf-untracked (egaf-get app :lyric-trans)))
         (info (egaf-netease--live-lyric-info app))
         (act-idx (or (plist-get info :index) -1))
         (target-line 1))
    (unless song
      (user-error "当前没有活跃曲目"))
    (when (and (null lines) cl (plist-get song :id))
      (egaf-netease-api-load-lyric cl app (plist-get song :id)))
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
                               (egaf-netease-api-lyric-trans-at trans sec))
                 for active = (= idx act-idx)
                 do
                 (when active
                   (setq target-line (line-number-at-pos)))
                 (let ((start (point)))
                   (insert " "
                           (propertize (format "[%s] " (egaf-netease-api-format-sec sec))
                                       'face (if active
                                                 '(:foreground "#FC3D49" :weight bold)
                                               'shadow))
                           (propertize (if active (concat "▶ " txt) (concat "  " txt))
                                       'face (if active
                                                 '(:foreground "#FC3D49" :weight bold)
                                               'default))
                           "\n")
                   (when (and (stringp tr) (not (string-empty-p tr)))
                     (insert (propertize (format "          %s\n" tr)
                                         'face (if active 'italic 'shadow))))
                   (put-text-property start (point) 'egaf-netease-sec sec)))))
            :keymap egaf-netease--lyrics-buffer-map
            :header-line
            " NetEase Lyrics — RET 跳播该句 · SPC 播放/暂停 · n/p 切歌 · o 复制 Org 链接 · g 刷新 · q 关闭"
            :pop (called-interactively-p 'interactive))))
      (with-current-buffer buf
        (goto-char (point-min))
        (when (> target-line 1)
          (forward-line (1- target-line))))
      buf)))

(defun egaf-netease-org-open-link (path)
  "Follow an Org `netease:' link PATH such as `song:316109@35'."
  (cond
   ((string-match "\\`song:\\([0-9]+\\)\\(?:@\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\)?\\'" path)
    (let* ((sid (string-to-number (match-string 1 path)))
           (sec (when (match-string 2 path)
                  (float (string-to-number (match-string 2 path)))))
           (app (egaf-netease-app t))
           (cl (egaf-netease--client app)))
      (when (and app cl)
        (let* ((q (egaf-untracked (egaf-get app :queue)))
               (idx (cl-position sid q
                                 :key (lambda (s) (plist-get s :id))
                                 :test #'egaf-netease-api--id-equal)))
          (if idx
              (egaf-netease-api-queue-jump cl app idx)
            (egaf-netease-api-play-query cl app sid))
          (when (and sec (> sec 0.0))
            (if (egaf-netease-api--mock-p)
                (egaf-netease-api-seek cl app sec)
              (run-at-time 0.8 nil
                           (lambda ()
                             (when (egaf-live-p app)
                               (egaf-netease-api-seek cl app sec))))))))))
   ((string-match "\\`playlist:\\([0-9]+\\)\\'" path)
    (let* ((pid (string-to-number (match-string 1 path)))
           (app (egaf-netease-app 'gui)))
      (when app
        (egaf-netease-ui--open-playlist app (list :id pid :name (format "歌单 #%d" pid))))))
   (t
    (user-error "Unsupported netease link: %s" path))))

(defun egaf-netease-org-insert-link (&optional no-lyric)
  "Insert an Org link to the currently playing NetEase song & timestamp.
Format: `[[netease:song:<ID>@<SEC>][♪ <NAME> - <ARTIST> (<MM:SS>)]]'.
Also inserts the active lyric quote when available unless NO-LYRIC is non-nil."
  (interactive "P")
  (let* ((app (egaf-netease-app t))
         (song (and app (egaf-untracked (egaf-get app :current-song)))))
    (unless song
      (user-error "No active song in egaf-netease"))
    (let* ((sid (plist-get song :id))
           (name (or (plist-get song :name) "未知歌曲"))
           (artist (or (plist-get song :artist) ""))
           (pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
           (ts (egaf-netease-api-format-sec pos))
           (label (if (string-empty-p artist)
                      (format "♪ %s (%s)" name ts)
                    (format "♪ %s - %s (%s)" name artist ts)))
           (link (format "[[netease:song:%s@%d][%s]]" sid pos label))
           (linfo (and (not no-lyric) (egaf-netease--live-lyric-info app)))
           (ltxt (plist-get linfo :lyric)))
      (insert link)
      (when (and (stringp ltxt) (not (string-empty-p ltxt)))
        (insert (format " — \"%s\"" ltxt)))
      link)))

(with-eval-after-load 'ol
  (org-link-set-parameters "netease" :follow #'egaf-netease-org-open-link))

(defun egaf-netease--bookmark-make (app)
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
                    (egaf-netease-api-format-sec pos))
            (list (cons 'kind 'song)
                  (cons 'song-id (plist-get song :id))
                  (cons 'pos pos)
                  (cons 'lyrics lrc-open)
                  (cons 'nav nav))))
     (t
      (cons (format "NetEase: %s" nav)
            (list (cons 'kind 'view) (cons 'nav nav)))))))

(defun egaf-netease--bookmark-jump (app rec)
  "Restore `egaf-netease' state on APP from Emacs bookmark REC (`C-x r b')."
  (let ((cl (egaf-netease--client app))
        (kind (alist-get 'kind rec)))
    (pcase kind
      ((or 'playlist 'album 'artist 'podcast)
       (egaf-set app :lyrics-open nil)
       (egaf-set app :nav 'detail)
       (egaf-netease-api-load-collection
        cl app kind (alist-get 'collection-id rec)
        (or (alist-get 'title rec) "收藏")))
      ('song
       (let ((sid (alist-get 'song-id rec))
             (pos (float (or (alist-get 'pos rec) 0.0))))
         (when (alist-get 'nav rec)
           (egaf-netease-ui--select-nav app (alist-get 'nav rec)))
         (egaf-set app :lyrics-open (not (null (alist-get 'lyrics rec))))
         (egaf-netease-org-open-link (format "song:%s@%.1f" sid pos))))
      (_
       (when-let* ((nav (alist-get 'nav rec)))
         (egaf-netease-ui--select-nav app nav))))))

;;;; 6. Interactive Minibuffer Pickers (`completing-read')

(defun egaf-netease-quick-queue ()
  "Jump to any song in the current NetEase play queue via `completing-read'."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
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
        (egaf-netease-api-queue-jump cl app idx)))))

(defun egaf-netease-quick-playlist ()
  "Choose and play any personal or recommended NetEase playlist via minibuffer."
  (interactive)
  (let* ((app (egaf-netease-app t))
         (cl (egaf-netease--client app))
         (pls (egaf-netease-playlists app)))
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
        (unless (egaf-headless-p app)
          (egaf-netease-ui--open-playlist app pl))
        (egaf-netease-api-play-playlist-id
         cl app (plist-get pl :id) (plist-get pl :name))))))

(defun egaf-netease-quick-search (query)
  "Search NetEase Cloud Music for QUERY from minibuffer and open results."
  (interactive "s网易云搜索: ")
  (let ((q (string-trim (or query ""))))
    (unless (string-empty-p q)
      (let* ((app (egaf-netease-app 'gui))
             (cl (egaf-netease--client app)))
        (when (and app cl)
          (egaf-batch
            (egaf-set app :search-draft q)
            (egaf-set app :search-query q)
            (egaf-set app :search-popover-open nil)
            (egaf-set app :lyrics-open nil)
            (egaf-set app :nav 'search))
          (egaf-netease-api-search cl app q))))))

;;;; 7. Declarative EGAF Action/Query Tables & Magit-Style `transient' Panel

(defun egaf-netease--actions ()
  "Return declarative programmable `:actions' table for `egaf-netease'."
  (list
   (list :play-pause
         (lambda (a) (egaf-netease-api-toggle-play (egaf-netease--client a) a))
         :doc "播放 / 暂停切换" :keys "SPC")
   (list :play
         (lambda (a)
           (unless (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
             (egaf-netease-api-toggle-play (egaf-netease--client a) a)))
         :doc "开始或继续播放")
   (list :pause
         (lambda (a)
           (when (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
             (egaf-netease-api-toggle-play (egaf-netease--client a) a)))
         :doc "暂停播放")
   (list :next
         (lambda (a) (egaf-netease-api-step (egaf-netease--client a) a 1))
         :doc "下一首曲目" :keys "n")
   (list :prev
         (lambda (a) (egaf-netease-api-step (egaf-netease--client a) a -1))
         :doc "上一首曲目" :keys "p")
   (list :seek
         (lambda (a sec &optional rel)
           (if rel
               (egaf-netease-api-seek-relative (egaf-netease--client a) a sec)
             (egaf-netease-api-seek (egaf-netease--client a) a sec)))
         :doc "跳转播放进度 `(SEC &optional RELATIVE)'")
   (list :set-volume
         (lambda (a vol) (egaf-netease-api-set-volume (egaf-netease--client a) a vol))
         :doc "设置音量 `(0..100)'")
   (list :adjust-volume
         (lambda (a delta) (egaf-netease-api-adjust-volume (egaf-netease--client a) a delta))
         :doc "增减音量百分比")
   (list :set-speed
         (lambda (a spd) (egaf-netease-api-set-speed (egaf-netease--client a) a spd))
         :doc "设置播放倍速 `(0.5..2.0)'")
   (list :set-eq
         (lambda (a preset)
           (egaf-netease-api-set-eq (egaf-netease--client a) a
                                    (egaf-netease--norm-sym preset)))
         :doc "切换均衡器音效 (`flat'/`pop'/`rock'/`vocal'/`bass'/`classic')")
   (list :set-quality
         (lambda (a level)
           (egaf-netease-api-set-quality
            (egaf-netease--client a) a
            (downcase (string-remove-prefix ":" (format "%s" level)))))
         :doc "切换音质档位 (`standard'/`exhigh'/`lossless'/`hires')")
   (list :set-repeat
         (lambda (a mode)
           (egaf-netease-api-set-repeat (egaf-netease--client a) a
                                        (egaf-netease--norm-sym mode)))
         :doc "切换播放循环模式 (`list'/`single'/`shuffle'/`off')")
   (list :cycle-repeat
         (lambda (a) (egaf-netease-api-cycle-repeat (egaf-netease--client a) a))
         :doc "轮换列表循环 / 单曲循环 / 随机播放")
   (list :set-sleep
         (lambda (a mode)
           (egaf-netease-api-set-sleep
            (egaf-netease--client a) a (if (memq mode '(off :off)) nil mode)))
         :doc "设定定时关闭 (`nil', `after-track', 或分钟数)")
   (list :like-current
         (lambda (a)
           (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
             (egaf-netease-api-toggle-like (egaf-netease--client a) a (plist-get s :id))))
         :doc "红心喜欢 / 取消喜欢当前歌曲")
   (list :play-song
         (lambda (a id-or-q)
           (egaf-netease-api-play-query (egaf-netease--client a) a id-or-q))
         :doc "按歌曲 ID 或关键词直接点播")
   (list :play-playlist
         (lambda (_a id-or-name) (egaf-netease-play-playlist id-or-name))
         :doc "按歌单 ID 或名称模糊匹配直接播放")
   (list :play-daily
         (lambda (a)
           (egaf-netease-api-play-collection-kind
            (egaf-netease--client a) a 'daily "每日推荐"))
         :doc "一键播放今日每日推荐")
   (list :play-liked
         (lambda (a)
           (egaf-netease-api-play-collection-kind
            (egaf-netease--client a) a 'liked "我喜欢的音乐"))
         :doc "一键播放我喜欢的音乐")
   (list :play-fm
         (lambda (a)
           (egaf-netease-api-play-collection-kind
            (egaf-netease--client a) a 'fm "私人漫游 FM"))
         :doc "一键开启私人漫游 FM")
   (list :goto
         (lambda (_a view) (egaf-netease-goto view))
         :doc "跳转指定 GUI 视图")
   (list :toggle-lyrics
         (lambda (a)
           (egaf-update a :lyrics-open #'not)
           (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
             (egaf-netease-api-load-lyric (egaf-netease--client a) a (plist-get s :id))))
         :doc "开关全屏黑胶同步歌词" :keys "l")
   (list :toggle-comments
         (lambda (a)
           (if (egaf-untracked (egaf-get a :comments-open))
               (egaf-set a :comments-open nil)
             (when-let* ((s (egaf-untracked (egaf-get a :current-song))))
               (egaf-netease-api-load-comments (egaf-netease--client a) a s))))
         :doc "开关当前歌曲评论抽屉" :keys "c")
   (list :toggle-queue
         (lambda (a) (egaf-update a :queue-open #'not))
         :doc "开关右侧播放列表抽屉" :keys "u")
   (list :copy-lyric
         (lambda (_a &optional full) (egaf-netease-copy-lyric full))
         :doc "复制当前句或整首歌词到 kill-ring")
   (list :lyrics-buffer
         (lambda (_a) (egaf-netease-lyrics-buffer))
         :doc "在 Emacs 原生 `*NetEase Lyrics*' Buffer 中打开可点击跳播歌词")))

(defun egaf-netease--queries ()
  "Return declarative domain `:queries' table for `egaf-netease'."
  (list
   (list :current-song #'egaf-netease-current-song
         :doc "当前曲目快照 `(:id :name :artist :pos :duration :play-state :liked ...)'")
   (list :current-lyric #'egaf-netease-current-lyric
         :doc "当前时间戳同步歌词 `(:lyric :trans :index :sec)'")
   (list :queue #'egaf-netease-queue
         :doc "当前播放队列全部曲目列表")
   (list :playlists #'egaf-netease-playlists
         :doc "已加载的个人与推荐歌单列表")))

(defun egaf-netease--transient-banner (app)
  "Render live Now-Playing + Active-Lyric header string for `transient'."
  (let* ((a (or app (egaf-netease-app nil)))
         (s (and a (egaf-netease-current-song a)))
         (l (and a (egaf-netease-current-lyric a))))
    (if (null s)
        "网易云音乐 (NetEase Cloud Music) — 就绪（尚未播放，可直接点播或打开界面）"
      (let* ((playing (eq (plist-get s :play-state) 'playing))
             (icon (if playing "▶" "⏸"))
             (heart (if (plist-get s :liked) " ♥" ""))
             (pos (egaf-netease-api-format-sec (plist-get s :pos)))
             (dur (egaf-netease-api-format-sec (plist-get s :duration)))
             (eq-lbl (egaf-netease-api-eq-label (plist-get s :eq)))
             (ltxt (plist-get l :lyric)))
        (concat
         (format "%s %s - %s%s   [%s / %s · 音量 %.0f%% · %s · %.2gx]"
                 icon
                 (plist-get s :name)
                 (plist-get s :artist)
                 heart pos dur
                 (plist-get s :volume)
                 eq-lbl
                 (plist-get s :speed))
         (if (and (stringp ltxt) (not (string-empty-p ltxt)))
             (format "   ♪ %s" (egaf-netease--truncate-str ltxt 34))
           ""))))))

(egaf-define-transient egaf-netease-dispatch egaf-netease
  "Open the Magit-style NetEase Cloud Music control panel from any buffer."
  :banner #'egaf-netease--transient-banner
  (("播放控制"
    ("SPC" "播放 / 暂停"  :action :play-pause :transient t)
    ("n"   "下一首曲目"   :action :next :transient t)
    ("p"   "上一首曲目"   :action :prev :transient t)
    ("["   "快退 5 秒"    :action :seek :args (-5.0 t) :transient t)
    ("]"   "快进 5 秒"    :action :seek :args (5.0 t) :transient t)
    ("-"   "音量 -5%"     :action :adjust-volume :args (-5) :transient t)
    ("="   "音量 +5%"     :action :adjust-volume :args (5) :transient t)
    ("h"   "红心喜欢切换" #'egaf-netease-like-current :transient t))
   ("音效与模式"
    ("e" "切换均衡器 EQ" #'egaf-netease-set-eq :transient t)
    ("v" "设置播放倍速"  #'egaf-netease-set-speed :transient t)
    ("Q" "切换音质档位"  #'egaf-netease-set-quality :transient t)
    ("r" "轮换循环/随机" :action :cycle-repeat :transient t)
    ("z" "定时自动暂停"  #'egaf-netease-set-sleep-timer))
   ("一键点播"
    ("d" "每日推荐"       #'egaf-netease-play-daily)
    ("k" "我喜欢的音乐"   #'egaf-netease-play-liked)
    ("m" "私人漫游 FM"    #'egaf-netease-play-fm)
    ("P" "选歌单播放"     #'egaf-netease-quick-playlist)
    ("J" "当前队列跳播"   #'egaf-netease-quick-queue)
    ("S" "关键词直接点播" #'egaf-netease-play-song)
    ("/" "搜索并打开结果" #'egaf-netease-quick-search)))
  (("界面导航"
    ("o" "打开网易云主窗口" #'egaf-netease)
    ("s" "迷你侧边栏开关"   #'egaf-netease-sidebar)
    ("l" "全屏黑胶歌词页"   #'egaf-netease-goto-lyrics)
    ("c" "歌曲评论区抽屉"   #'egaf-netease-goto-comments)
    ("u" "播放队列抽屉"     :action :toggle-queue)
    ("1" "推荐首页"         :action :goto :args (home))
    ("2" "精选广场 / 排行"  :action :goto :args (featured))
    ("3" "播客电台"         :action :goto :args (podcast)))
   ("Emacs 生态"
    ("E" "原位可视化编辑 (C-x C-q)" #'egaf-dom-toggle-edit)
    ("J" "跳转列表区块 (C-c C-j)"   #'egaf-dom-goto-collection)
    ("L" "歌词 Buffer (RET 跳播)" #'egaf-netease-lyrics-buffer)
    ("w" "复制当前句歌词"         #'egaf-netease-copy-lyric)
    ("O" "插入 Org 时间戳链接"    #'egaf-netease-org-insert-link)
    ("M" "开关底栏 Mode-Line 歌词" #'egaf-netease-mode-line-mode :transient t))))

(defun egaf-netease-goto-lyrics ()
  "Open `egaf-netease' GUI directly on the full-screen black-vinyl lyrics view."
  (interactive)
  (egaf-netease-goto 'lyrics))

(defun egaf-netease-goto-comments ()
  "Open `egaf-netease' GUI with the current track's comments drawer open."
  (interactive)
  (egaf-netease-goto 'comments))

(provide 'egaf-netease-emacs)
;;; egaf-netease-emacs.el ends here
