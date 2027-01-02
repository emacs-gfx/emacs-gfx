;;; egaf-telegram-api.el --- Async TDLib bridge, video engine & domain actions for egaf-telegram -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Non-blocking TDLib (`scripts/tdlib-worker.py') RPC & O(1) incremental event
;; stream synchronizer, 24 FPS in-window GPU MJPEG video/GIF frame engine
;; (`scripts/video-frame-stream.py' + `mpv'/`ffplay' audio), deterministic
;; offline mock/demo state engine, and `mpv' voice note player for
;; `egaf-telegram'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egaf)

(declare-function egaf-telegram-ui--harvest-heights "egaf-telegram-ui" (app))
(declare-function egaf-telegram-ui--check-timeline-window "egaf-telegram-ui" (app sy))

(defvar egaf-telegram-state-dir)
(defvar egaf-telegram-python-program)
(defvar egaf-telegram-mpv-program)
(defvar egaf-telegram-ffmpeg-program)
(defvar egaf-telegram-tdjson-library)
(defvar egaf-telegram-auto-read)
(defvar egaf-telegram-ret-behavior)
(defvar egaf-telegram-notify-mentions)

(defvar egaf-telegram-state-change-hook nil
  "Normal hook run with `(APP)' when chats, unread counts, or voice update.")

(defvar egaf-telegram-new-message-hook nil
  "Abnormal hook run with `(MESSAGE-PLIST)' when an incoming message arrives.")

(cl-defstruct (egaf-telegram-client (:constructor egaf-telegram-client-create))
  worker
  app
  apps
  mock-p
  demo-p
  (mock-seq 9000)
  mock-chats
  mock-folders
  mock-messages
  mock-topics
  mock-profiles
  (chat-cache (make-hash-table :test #'equal))
  (replaced-ids (make-hash-table :test #'equal))
  mpv-proc
  mpv-sock
  voice-timer
  (voice-anchor-time 0.0)
  (voice-anchor-pos 0.0)
  video-proc
  (video-buf "")
  video-audio-proc
  video-tmp-dir
  video-file-path
  video-pending-fid
  voice-pending-fid
  voice-pending-msg
  (bootstrapped-chat nil)
  (bootstrapped-worker nil)
  (file-save-pending (make-hash-table :test #'eql))
  (mock-scheduled (make-hash-table :test #'eql))
  record-proc
  record-file
  record-target
  (record-start-time 0.0)
  record-timer
  (last-typing-time 0.0)
  (mock-fav-stickers '(901))
  (mock-installed-sets '("egaf_pack"))
  dnd-queue
  dnd-timer
  ui-cache-timer
  settings-timer
  search-timer
  comp-timer
  (loading-more-chats nil)
  draft-timer
  scroll-watch-timer
  (last-scroll-y 1e9))

(defvar egaf-telegram-api--shared-clients (make-hash-table :test #'equal)
  "Process-wide `egaf-telegram-client' map keyed by `(STATE-DIR . MOCK-P)'.")

(defconst egaf-telegram-api--mirrored-keys
  '(:auth-state :auth-error :qr-link :qr-path :password-hint :connection-state
    :demo-mode :me :active-folder :folders :has-folders :chats
    :main-unread :archived-total :archived-unread :category-unreads
    :active-chat-id :active-chat :has-active-chat :active-chat-can-send
    :active-chat-kind :active-chat-muted :active-chat-username
    :active-topic-id :topics :messages :has-older :pinned-message
    :voice-msg :voice-playing :voice-pos :voice-dur :voice-speed :loading)
  "Shared domain state keys synchronized across co-mounted `egaf-telegram' views.")

(defun egaf-telegram-api-shared-client (&optional mock-p)
  "Return shared `egaf-telegram-client' for active `egaf-telegram-state-dir'."
  (let* ((is-mock (not (null mock-p)))
         (key (cons (egaf-telegram-api-local-dir) is-mock))
         (existing (gethash key egaf-telegram-api--shared-clients))
         (has-live (and (egaf-telegram-client-p existing)
                        (cl-some #'egaf-live-p
                                 (egaf-telegram-client-apps existing)))))
    (if (and (egaf-telegram-client-p existing)
             (or (not is-mock) has-live))
        existing
      (let ((cl (egaf-telegram-client-create :mock-p is-mock)))
        (puthash key cl egaf-telegram-api--shared-clients)
        cl))))

(defun egaf-telegram-api--live-apps (client)
  "Return list of live `egaf-app' instances attached to CLIENT."
  (when (egaf-telegram-client-p client)
    (let ((live (cl-remove-if-not #'egaf-live-p
                                  (egaf-telegram-client-apps client))))
      (setf (egaf-telegram-client-apps client) live)
      (if (consp live)
          live
        (let ((primary (egaf-telegram-client-app client)))
          (when (and primary (egaf-live-p primary))
            (list primary)))))))

(defun egaf-telegram-api-attach-app (client app)
  "Attach APP to CLIENT; return non-nil when CLIENT is already bootstrapped."
  (when (and (egaf-telegram-client-p client) app)
    (let* ((live (egaf-telegram-api--live-apps client))
           (already (and (egaf-telegram-client-bootstrapped-worker client)
                         (cl-some (lambda (a) (not (eq a app))) live))))
      (unless (memq app live)
        (setf (egaf-telegram-client-apps client) (append live (list app))))
      (when (or (null (egaf-telegram-client-app client))
                (not (egaf-live-p (egaf-telegram-client-app client)))
                (eq (egaf-app-name app) 'egaf-telegram))
        (setf (egaf-telegram-client-app client) app))
      already)))

(defun egaf-telegram-api-detach-app (client app)
  "Detach unmounting APP from CLIENT and promote any remaining sibling view."
  (when (egaf-telegram-client-p client)
    (let ((rem (delq app (copy-sequence (egaf-telegram-client-apps client)))))
      (setq rem (cl-remove-if-not #'egaf-live-p rem))
      (setf (egaf-telegram-client-apps client) rem)
      (when (eq (egaf-telegram-client-app client) app)
        (setf (egaf-telegram-client-app client) (car rem))))))

(defun egaf-telegram-api-mirror-from-sibling (client target-app)
  "Copy shared domain state from an active sibling view on CLIENT to TARGET-APP."
  (when (and (egaf-telegram-client-p client) (egaf-live-p target-app))
    (when-let* ((src (cl-find-if (lambda (a)
                                   (and (not (eq a target-app)) (egaf-live-p a)))
                                 (egaf-telegram-api--live-apps client))))
      (egaf-batch
        (dolist (k egaf-telegram-api--mirrored-keys)
          (egaf-set target-app k (egaf-untracked (egaf-get src k))))))))

(defun egaf-telegram-api--sync-siblings (client source-app &optional keys)
  "Mirror shared state KEYS from SOURCE-APP to sibling views on CLIENT."
  (when (and (egaf-telegram-client-p client) (egaf-live-p source-app))
    (let ((others (delq source-app (copy-sequence (egaf-telegram-api--live-apps client)))))
      (when (consp others)
        (let ((ks (or keys egaf-telegram-api--mirrored-keys)))
          (dolist (dst others)
            (when (egaf-live-p dst)
              (egaf-batch
                (dolist (k ks)
                  (egaf-set dst k (egaf-untracked (egaf-get source-app k))))))))))))

(defun egaf-telegram-api--put-chat-cache (client key val)
  "Store VAL at KEY in CLIENT `chat-cache' with bounded capacity (<= 36 entries)."
  (let ((tbl (egaf-telegram-client-chat-cache client)))
    (when (hash-table-p tbl)
      (when (and (>= (hash-table-count tbl) 36)
                 (null (gethash key tbl)))
        (let ((victim (catch 'pick
                        (maphash (lambda (k _v)
                                   (unless (equal k key)
                                     (throw 'pick k)))
                                 tbl)
                        nil)))
          (when victim (remhash victim tbl))))
      (puthash key val tbl))))

(defun egaf-telegram-api--msg-all-ids (msg)
  "Return deduplicated list of all TDLib message IDs represented by MSG."
  (let* ((mid (and (consp msg) (plist-get msg :id)))
         (cnt (and (consp msg) (plist-get msg :content)))
         (items (and (consp cnt) (equal (plist-get cnt :kind) "album")
                     (plist-get cnt :items)))
         (ids nil))
    (dolist (it items)
      (let ((imid (plist-get it :message_id)))
        (when (and (integerp imid) (/= imid 0) (not (memql imid ids)))
          (push imid ids))))
    (when (and (integerp mid) (/= mid 0) (not (memql mid ids)))
      (push mid ids))
    (nreverse ids)))

(defun egaf-telegram-api--expand-marked-ids (app marked-ids)
  "Expand MARKED-IDS across any grouped album items in APP `:messages'."
  (let ((msgs (egaf-untracked (egaf-get app :messages)))
        (out nil))
    (dolist (id marked-ids)
      (let ((hit (cl-find id msgs :key (lambda (m) (plist-get m :id)) :test #'eql)))
        (dolist (sub-id (if hit (egaf-telegram-api--msg-all-ids hit) (list id)))
          (unless (memql sub-id out)
            (push sub-id out)))))
    (nreverse out)))

(defun egaf-telegram-api--merge-album-into-list (msgs grouped-msg &optional member-ids old-id)
  "Replace any individual album siblings in MSGS with coalesced GROUPED-MSG."
  (let* ((gmid (plist-get grouped-msg :id))
         (all-mids (delete-dups
                    (delq nil (append (list gmid old-id)
                                      member-ids
                                      (egaf-telegram-api--msg-all-ids grouped-msg)))))
         (inserted nil)
         (out nil))
    (dolist (m msgs)
      (let ((mid (plist-get m :id)))
        (if (or (memql mid all-mids)
                (and (not (string-empty-p (or (plist-get grouped-msg :album_id) "")))
                     (equal (plist-get m :album_id) (plist-get grouped-msg :album_id))))
            (unless inserted
              (push grouped-msg out)
              (setq inserted t))
          (push m out))))
    (unless inserted
      (push grouped-msg out))
    (nreverse out)))

;;;; Formatting & Color Utilities

(defconst egaf-telegram-api-peer-colors
  '("#64B5F6" "#FFB74D" "#F48FB1" "#4DD0E1" "#CE93D8" "#FF8A65" "#81C784")
  "High-luminance Telegram dark-mode peer colors (L >= 74%, crisp readability).")

(defconst egaf-telegram-api-peer-colors-light
  '("#1E88E5" "#E65100" "#D81B60" "#00838F" "#8E24AA" "#D84315" "#2E7D32")
  "High-contrast Telegram day-mode peer colors for light bubble surfaces.")

(defun egaf-telegram-api-peer-color (peer-id &optional light-p)
  "Return deterministic hex color for PEER-ID (bright pastel unless LIGHT-P)."
  (let* ((n (cond ((integerp peer-id) (abs peer-id))
                  ((stringp peer-id) (abs (sxhash peer-id)))
                  (t 0)))
         (pal (if light-p
                  egaf-telegram-api-peer-colors-light
                egaf-telegram-api-peer-colors))
         (idx (mod n (length pal))))
    (nth idx pal)))

(defun egaf-telegram-api-initials (title)
  "Extract 1-2 character avatar initials from chat or sender TITLE."
  (let* ((clean (string-trim (or title "")))
         (words (split-string clean "[ \t·—_-]+" t)))
    (cond
     ((string-empty-p clean) "TG")
     ((>= (length words) 2)
      (upcase (concat (substring (car words) 0 1)
                      (substring (car (last words)) 0 1))))
     (t
      (let ((first-ch (aref clean 0)))
        (if (> first-ch 255)
            (substring clean 0 1)
          (upcase (substring clean 0 (min 2 (length clean))))))))))

(defvar egaf-telegram-api--file-cache (make-hash-table :test #'equal)
  "Memoized file-existence lookup cache to avoid `stat()' syscalls per frame.")

(defvar egaf-telegram-api--time-cache (make-hash-table :test #'eql)
  "Memoized `(UNIX-TS -> (DAY-KEY DAY-PILL CLOCK))' cache for message rendering.")

(defvar egaf-telegram-api--chat-time-cache (make-hash-table :test #'equal)
  "Memoized `((UNIX-TS . MINUTE-BUCKET) -> STRING)' cache for chat timestamps.")

(defvar egaf-telegram-api--scroll-meta (make-hash-table :test #'eq :weakness 'key)
  "Weak map `CLIENT -> (:last-wheel-time :loading-older :deferred-patch :timer)'.")

(defun egaf-telegram-api--client-scroll-meta (client)
  "Return mutable scroll coordination plist for CLIENT."
  (or (gethash client egaf-telegram-api--scroll-meta)
      (let ((pl (list :last-wheel-time 0.0
                      :loading-older nil
                      :deferred-patch nil
                      :timer nil)))
        (puthash client pl egaf-telegram-api--scroll-meta)
        pl)))

(defun egaf-telegram-api--sanitize-chat-entry (chat)
  "Bound single-line `:last_preview' on CHAT so multi-KB posts never stall layout."
  (if (not (consp chat))
      chat
    (let ((pv (plist-get chat :last_preview)))
      (if (and (stringp pv)
               (or (> (length pv) 184)
                   (string-search "\n" pv)
                   (string-search "\r" pv)))
          (let* ((flat (replace-regexp-in-string "[ \t\r\n]+" " " (string-trim pv)))
                 (clamped (if (> (length flat) 180)
                              (concat (substring flat 0 180) "…")
                            flat))
                 (cp (copy-sequence chat)))
            (plist-put cp :last_preview clamped))
        chat))))

(defun egaf-telegram-api-file-exists-p (path)
  "Return non-nil if local media file PATH exists (memoized in memory)."
  (when (and (stringp path) (not (string-empty-p path)))
    (let ((hit (gethash path egaf-telegram-api--file-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let ((ok (file-exists-p path)))
          (when (> (hash-table-count egaf-telegram-api--file-cache) 8000)
            (clrhash egaf-telegram-api--file-cache))
          (puthash path ok egaf-telegram-api--file-cache)
          ok)))))

(defun egaf-telegram-api-invalidate-file-cache (&optional new-paths)
  "Record completed NEW-PATHS and purge negative misses from file cache."
  (let ((neg nil))
    (maphash (lambda (k v) (unless v (push k neg))) egaf-telegram-api--file-cache)
    (dolist (k neg)
      (remhash k egaf-telegram-api--file-cache)))
  (dolist (p new-paths)
    (when (and (stringp p) (not (string-empty-p p)))
      (puthash p t egaf-telegram-api--file-cache))))

(defun egaf-telegram-api-time-meta (unix-ts)
  "Return cached `(DAY-KEY DAY-PILL CLOCK)' list for UNIX-TS."
  (if (not (and (numberp unix-ts) (> unix-ts 0)))
      '("" "Today" "")
    (let ((key (truncate unix-ts)))
      (or (gethash key egaf-telegram-api--time-cache)
          (let* ((tm (seconds-to-time key))
                 (day-k (format-time-string "%Y-%m-%d" tm))
                 (pill (egaf-telegram-api-format-date-pill key))
                 (clk (format-time-string "%H:%M" tm))
                 (res (list day-k pill clk)))
            (when (> (hash-table-count egaf-telegram-api--time-cache) 4000)
              (clrhash egaf-telegram-api--time-cache))
            (puthash key res egaf-telegram-api--time-cache)
            res)))))

(defun egaf-telegram-api-format-clock (unix-ts)
  "Format UNIX-TS as `HH:MM' for message bubbles."
  (nth 2 (egaf-telegram-api-time-meta unix-ts)))

(defun egaf-telegram-api-format-chat-time (unix-ts)
  "Format UNIX-TS like macOS Telegram (`HH:MM' < 18h, `Sat', or `YYYY/M/D')."
  (if (not (and (numberp unix-ts) (> unix-ts 0)))
      ""
    (let* ((now (float-time))
           (ckey (cons (truncate unix-ts) (truncate (/ now 60.0)))))
      (or (gethash ckey egaf-telegram-api--chat-time-cache)
          (let* ((diff (- now (float unix-ts)))
                 (tm (seconds-to-time unix-ts))
                 (today-str (format-time-string "%Y-%m-%d" (seconds-to-time now)))
                 (msg-day (format-time-string "%Y-%m-%d" tm))
                 (res
                  (cond
                   ((or (string= today-str msg-day)
                        (and (>= diff 0) (< diff (* 18 3600))))
                    (format-time-string "%H:%M" tm))
                   ((and (> diff 0) (< diff (* 6 86400)))
                    (format-time-string "%a" tm))
                   (t
                    (let ((d (decode-time tm)))
                      (format "%d/%d/%d" (nth 5 d) (nth 4 d) (nth 3 d)))))))
            (when (> (hash-table-count egaf-telegram-api--chat-time-cache) 2000)
              (clrhash egaf-telegram-api--chat-time-cache))
            (puthash ckey res egaf-telegram-api--chat-time-cache)
            res)))))

(defun egaf-telegram-api-format-date-pill (unix-ts)
  "Format UNIX-TS into a macOS Telegram timeline date pill (`December 27')."
  (if (not (and (numberp unix-ts) (> unix-ts 0)))
      "Today"
    (let* ((now (float-time))
           (tm (seconds-to-time unix-ts))
           (cur-yr (format-time-string "%Y" (seconds-to-time now)))
           (msg-yr (format-time-string "%Y" tm))
           (d (decode-time tm))
           (day-num (nth 3 d))
           (mon-str (format-time-string "%B" tm)))
      (if (string= cur-yr msg-yr)
          (format "%s %d" mon-str day-num)
        (format "%s %d, %s" mon-str day-num msg-yr)))))

(defun egaf-telegram-api-format-duration (sec)
  "Format seconds SEC as `M:SS' or `H:MM:SS'."
  (let* ((n (max 0 (round (float (or sec 0)))))
         (h (/ n 3600))
         (m (/ (mod n 3600) 60))
         (s (mod n 60)))
    (if (> h 0)
        (format "%d:%02d:%02d" h m s)
      (format "%d:%02d" m s))))

(defun egaf-telegram-api-format-bytes (bytes)
  "Format byte count BYTES into `KB' or `MB'."
  (let ((b (float (or bytes 0))))
    (cond
     ((>= b 1073741824.0) (format "%.2f GB" (/ b 1073741824.0)))
     ((>= b 1048576.0)    (format "%.1f MB" (/ b 1048576.0)))
     ((>= b 1024.0)       (format "%.0f KB" (/ b 1024.0)))
     ((> b 0)             (format "%.0f B" b))
     (t                   ""))))

(defun egaf-telegram-api-format-views (n)
  "Format channel view count N compactly (`1.4K', `28.5K', `1.2M')."
  (let ((v (float (or n 0))))
    (cond
     ((>= v 1000000.0) (format "%.1fM" (/ v 1000000.0)))
     ((>= v 1000.0)    (format "%.1fK" (/ v 1000.0)))
     ((> v 0)          (format "%d" (round v)))
     (t                ""))))

;;;; Paths, Executables & Settings Persistence

(defun egaf-telegram-api-local-dir ()
  "Return expanded isolated state directory for `egaf-telegram'."
  (expand-file-name
   (or (and (boundp 'egaf-telegram-state-dir)
            (stringp egaf-telegram-state-dir)
            (not (string-empty-p egaf-telegram-state-dir))
            egaf-telegram-state-dir)
       (locate-user-emacs-file "egaf-telegram"))))

(defconst egaf-telegram-api--package-root
  (let* ((here (or (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   buffer-file-name))
         (dir (and (stringp here) (file-name-directory (file-truename here)))))
    (and dir
         (if (equal (file-name-nondirectory (directory-file-name dir)) "lisp")
             (file-name-directory (directory-file-name dir))
           dir)))
  "Load-time package root directory for `egaf-telegram'.")

(defun egaf-telegram-api--windows-store-stub-p (path)
  "Return non-nil when PATH is a 0-byte Windows `WindowsApps' Store stub."
  (and (eq system-type 'windows-nt)
       (stringp path)
       (string-match-p "[/\\\\]WindowsApps[/\\\\]" path)
       (let ((attrs (file-attributes path)))
         (or (null attrs)
             (eql 0 (file-attribute-size attrs))))))

(defun egaf-telegram-api--find-executable (prog &optional extra-dirs reject-fn)
  "Locate executable PROG across `exec-path' and EXTRA-DIRS.
Optional REJECT-FN filters out unusable matches (such as 0-byte Windows Store
`WindowsApps/python3.exe' execution aliases)."
  (when (and (stringp prog) (not (string-empty-p prog)))
    (if (file-name-directory prog)
        (let ((exp (or (executable-find (expand-file-name prog))
                       (and (file-executable-p (expand-file-name prog))
                            (expand-file-name prog)))))
          (and exp (not (and reject-fn (funcall reject-fn exp))) exp))
      (let* ((dirs (append '("/opt/homebrew/bin"
                             "/usr/local/bin"
                             "/usr/bin"
                             "~/.local/bin")
                           (when (eq system-type 'windows-nt)
                             (list "C:/msys64/ucrt64/bin"
                                   "C:/msys64/mingw64/bin"
                                   "C:/ProgramData/chocolatey/bin"
                                   (expand-file-name "scoop/shims" "~")
                                   (expand-file-name "AppData/Local/Microsoft/WinGet/Links" "~")))
                           extra-dirs))
             (search-path (append exec-path (mapcar #'expand-file-name dirs))))
        (if (not reject-fn)
            (let ((exec-path search-path))
              (executable-find prog))
          (locate-file prog search-path exec-suffixes
                       (lambda (f)
                         (and (file-regular-p f)
                              (file-executable-p f)
                              (not (funcall reject-fn f))))))))))

(defun egaf-telegram-api--python-executable ()
  "Locate Python 3 executable, skipping Windows Store `WindowsApps' 0-byte stubs."
  (let* ((raw (and (boundp 'egaf-telegram-python-program)
                   egaf-telegram-python-program))
         (prog (if (and (stringp raw) (not (string-empty-p raw))) raw "python3"))
         (win-dirs
          (when (eq system-type 'windows-nt)
            (append
             (nreverse (ignore-errors
                         (file-expand-wildcards
                          (expand-file-name "AppData/Local/Programs/Python/Python3*" "~"))))
             (nreverse (ignore-errors
                         (file-expand-wildcards
                          (expand-file-name "Apps/Python3*" "~"))))
             (nreverse (ignore-errors (file-expand-wildcards "C:/Python3*")))
             (nreverse (ignore-errors (file-expand-wildcards "C:/Program Files/Python3*")))
             (list (expand-file-name "scoop/apps/python/current" "~")))))
         (names (if (and (eq system-type 'windows-nt) (equal prog "python3"))
                    '("python3" "python")
                  (list prog))))
    (or (when (not (file-name-directory prog))
          (cl-loop for name in names
                   for hit = (locate-file
                              name exec-path exec-suffixes
                              (lambda (f)
                                (and (file-regular-p f)
                                     (file-executable-p f)
                                     (not (egaf-telegram-api--windows-store-stub-p f)))))
                   when hit return hit))
        (cl-loop for name in names
                 for hit = (egaf-telegram-api--find-executable
                            name win-dirs #'egaf-telegram-api--windows-store-stub-p)
                 when hit return hit))))

(defun egaf-telegram-api--mpv-executable ()
  "Locate `mpv' executable for voice & video audio playback."
  (egaf-telegram-api--find-executable
   (or (and (boundp 'egaf-telegram-mpv-program) egaf-telegram-mpv-program) "mpv")
   (append '("/Applications/mpv.app/Contents/MacOS")
           (when (eq system-type 'windows-nt)
             (append
              (list "C:/Program Files/mpv"
                    (expand-file-name "scoop/apps/mpv/current" "~"))
              (ignore-errors
                (file-expand-wildcards
                 (expand-file-name "AppData/Local/Microsoft/WinGet/Packages/*mpv*" "~"))))))))

(defun egaf-telegram-api--ffplay-executable ()
  "Locate `ffplay' executable as fallback audio player when `mpv' is absent."
  (egaf-telegram-api--find-executable
   "ffplay"
   (when (eq system-type 'windows-nt)
     (list "C:/Program Files/ffmpeg/bin"
           (expand-file-name "scoop/apps/ffmpeg/current/bin" "~")))))

(defun egaf-telegram-api--ffmpeg-executable ()
  "Locate `ffmpeg' executable for 24 FPS GPU video & GIF frame decoding."
  (egaf-telegram-api--find-executable
   (or (and (boundp 'egaf-telegram-ffmpeg-program) egaf-telegram-ffmpeg-program)
       "ffmpeg")
   (when (eq system-type 'windows-nt)
     (list "C:/Program Files/ffmpeg/bin"
           (expand-file-name "scoop/apps/ffmpeg/current/bin" "~")))))

(defun egaf-telegram-api--script-path (rel-script)
  "Locate REL-SCRIPT (`scripts/tdlib-worker.py' etc.) inside package root."
  (let ((cands (list (locate-library "egaf-telegram")
                     (locate-library "egaf-telegram-api")
                     (and (stringp egaf-telegram-api--package-root)
                          (expand-file-name "egaf-telegram.el"
                                            egaf-telegram-api--package-root))
                     (and load-file-name
                          (not (string-suffix-p ".eln" load-file-name))
                          load-file-name)
                     buffer-file-name)))
    (cl-loop for lib in cands
             when (stringp lib)
             for dir = (file-name-directory (file-truename lib))
             for root = (if (string= (file-name-nondirectory
                                      (directory-file-name dir))
                                     "lisp")
                            (file-name-directory (directory-file-name dir))
                          dir)
             for script = (expand-file-name rel-script root)
             when (file-readable-p script)
             return script)))

(defun egaf-telegram-api--worker-script ()
  "Locate `scripts/tdlib-worker.py'."
  (egaf-telegram-api--script-path "scripts/tdlib-worker.py"))

(defun egaf-telegram-api--video-stream-script ()
  "Locate `scripts/video-frame-stream.py'."
  (egaf-telegram-api--script-path "scripts/video-frame-stream.py"))

(defun egaf-telegram-api-load-settings ()
  "Load persisted preferences plist from `<state-dir>/settings.json'."
  (let ((path (expand-file-name "settings.json" (egaf-telegram-api-local-dir))))
    (when (and (not noninteractive)
               (not (eq egfx-default-backend 'mock))
               (file-readable-p path))
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents path)
            (json-parse-buffer :object-type 'plist
                               :array-type 'list
                               :null-object nil
                               :false-object :false))
        (error nil)))))

(defun egaf-telegram-api--write-settings-sync (app)
  "Write UI preferences of APP atomically (`0600') to `settings.json'."
  (when (and app
             (not noninteractive)
             (not (eq egfx-default-backend 'mock)))
    (let* ((dir (egaf-telegram-api-local-dir))
           (path (expand-file-name "settings.json" dir))
           (tmp (format "%s.tmp.%d" path (emacs-pid)))
           (ht (make-hash-table :test #'equal)))
      (make-directory dir t)
      (puthash "theme" (symbol-name (or (egaf-untracked (egaf-get app :theme)) 'emacs)) ht)
      (puthash "font_preset"
               (let ((fp (or (egaf-untracked (egaf-get app :font-preset))
                             (bound-and-true-p egaf-telegram-default-font)
                             'wenkai)))
                 (cond
                  ((and (consp fp) (plist-get fp :latin) (plist-get fp :cjk))
                   (format "pair:%s|%s" (plist-get fp :latin) (plist-get fp :cjk)))
                  ((symbolp fp) (symbol-name fp))
                  (t "wenkai")))
               ht)
      (puthash "ret_behavior" (symbol-name (or (egaf-untracked (egaf-get app :ret-behavior)) 'send)) ht)
      (puthash "auto_read" (if (egaf-untracked (egaf-get app :auto-read)) t :false) ht)
      (puthash "external_translate" (if (egaf-untracked (egaf-get app :external-translate)) t :false) ht)
      (puthash "folder_rail_open" (if (egaf-untracked (egaf-get app :folder-rail-open)) t :false) ht)
      (let* ((buf (egaf-app-buffer app))
             (win (and (buffer-live-p buf) (get-buffer-window buf t)))
             (sc (max 0.5 (float (or (egaf-app-cached-scale app) 1.0))))
             (dock-info-p (and (egaf-untracked (egaf-get app :info-open))
                               (or (null win)
                                   (>= (/ (float (window-pixel-width win)) sc) 1060.0)))))
        (puthash "info_open" (if dock-info-p t :false) ht))
      (puthash "notify_mentions" (if (egaf-untracked (egaf-get app :notify-mentions)) t :false) ht)
      (puthash "proxy_mode" (or (egaf-untracked (egaf-get app :proxy-mode)) "direct") ht)
      (puthash "proxy_server" (or (egaf-untracked (egaf-get app :proxy-server)) "127.0.0.1") ht)
      (puthash "proxy_port" (or (egaf-untracked (egaf-get app :proxy-port)) 7890) ht)
      (puthash "proxy_username" (or (egaf-untracked (egaf-get app :proxy-username)) "") ht)
      (puthash "proxy_password" (or (egaf-untracked (egaf-get app :proxy-password)) "") ht)
      (puthash "proxy_secret" (or (egaf-untracked (egaf-get app :proxy-secret)) "") ht)
      (condition-case nil
          (progn
            (with-temp-file tmp
              (insert (json-serialize ht :null-object :null :false-object :false)))
            (unless (eq system-type 'windows-nt)
              (ignore-errors (set-file-modes tmp #o600)))
            (rename-file tmp path t))
        (error (ignore-errors (when (file-exists-p tmp) (delete-file tmp))))))))

(defun egaf-telegram-api-flush-settings (app)
  "Immediately flush any pending debounced settings write for APP."
  (when app
    (let ((cl (egaf-untracked (egaf-get app :client))))
      (when (and (egaf-telegram-client-p cl)
                 (timerp (egaf-telegram-client-settings-timer cl)))
        (ignore-errors (cancel-timer (egaf-telegram-client-settings-timer cl)))
        (setf (egaf-telegram-client-settings-timer cl) nil)
        (egaf-telegram-api--write-settings-sync app)))))

(defun egaf-telegram-api-save-settings (app &optional immediate)
  "Persist UI preferences of APP to `settings.json' (debounced unless IMMEDIATE)."
  (when (and app
             (not noninteractive)
             (not (eq egfx-default-backend 'mock)))
    (let ((cl (egaf-untracked (egaf-get app :client))))
      (if (or immediate (not (egaf-telegram-client-p cl)))
          (progn
            (when (and (egaf-telegram-client-p cl)
                       (timerp (egaf-telegram-client-settings-timer cl)))
              (ignore-errors (cancel-timer (egaf-telegram-client-settings-timer cl)))
              (setf (egaf-telegram-client-settings-timer cl) nil))
            (egaf-telegram-api--write-settings-sync app))
        (when (timerp (egaf-telegram-client-settings-timer cl))
          (ignore-errors (cancel-timer (egaf-telegram-client-settings-timer cl))))
        (setf (egaf-telegram-client-settings-timer cl)
              (run-at-time
               0.25 nil
               (lambda ()
                 (setf (egaf-telegram-client-settings-timer cl) nil)
                 (egaf-telegram-api--write-settings-sync app))))))))

(defun egaf-telegram-api-ui-cache-file ()
  "Return path to fast local UI snapshot file `<state-dir>/ui-cache.eld'."
  (expand-file-name "ui-cache.eld" (egaf-telegram-api-local-dir)))

(defun egaf-telegram-api-has-local-session-p ()
  "Return non-nil when an isolated local TDLib database already exists on disk.
Used during initial mount so logged-in sessions start directly in the
conversation workspace with zero QR login screen flash."
  (and (not noninteractive)
       (not (eq egfx-default-backend 'mock))
       (let* ((dir (egaf-telegram-api-local-dir))
              (db-dir (expand-file-name "tdlib/db" dir)))
         (or (file-exists-p (expand-file-name "td.binlog" db-dir))
             (file-exists-p (egaf-telegram-api-ui-cache-file))
             (and (file-directory-p db-dir)
                  (consp (directory-files
                          db-dir nil "\\.\\(?:binlog\\|sqlite\\)\\'" t)))))))

(defun egaf-telegram-api-load-ui-cache ()
  "Load cached Frame-0 UI snapshot plist from `ui-cache.eld', or nil."
  (let ((path (egaf-telegram-api-ui-cache-file)))
    (when (and (not noninteractive)
               (not (eq egfx-default-backend 'mock))
               (file-readable-p path))
      (condition-case nil
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8))
              (insert-file-contents path))
            (goto-char (point-min))
            (let ((obj (read (current-buffer))))
              (and (consp obj)
                   (eql (plist-get obj :version) 1)
                   obj)))
        (error nil)))))

(defun egaf-telegram-api-clear-ui-cache ()
  "Delete persisted `ui-cache.eld' after logout or session reset."
  (let ((path (egaf-telegram-api-ui-cache-file)))
    (when (file-exists-p path)
      (ignore-errors (delete-file path)))))

(defun egaf-telegram-api-save-ui-cache (app &optional force)
  "Persist compact Frame-0 UI snapshot of APP atomically (`0600') to disk.
When FORCE is non-nil, writes even if APP is currently in `:on-unmount'."
  (let ((cl (and app (or force (egaf-live-p app))
                 (egaf-untracked (egaf-get app :client)))))
    (when (and cl
               (not noninteractive)
               (not (eq egfx-default-backend 'mock))
               (not (egaf-telegram-client-mock-p cl))
               (not (egaf-telegram-client-demo-p cl))
               (eq (egaf-untracked (egaf-get app :auth-state)) 'ready))
      (let* ((dir (egaf-telegram-api-local-dir))
             (path (egaf-telegram-api-ui-cache-file))
             (tmp (format "%s.tmp.%d" path (emacs-pid)))
             (cur-folder (or (egaf-untracked (egaf-get app :active-folder)) "main"))
             (cur-q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) "")))
             (live-chats (egaf-untracked (egaf-get app :chats)))
             (prev-cache (when (or (not (equal cur-folder "main"))
                                   (not (string-empty-p cur-q)))
                           (egaf-telegram-api-load-ui-cache)))
             (chats-to-save (if (and (equal cur-folder "main") (string-empty-p cur-q))
                                (seq-take live-chats 50)
                              (or (plist-get prev-cache :chats)
                                  (seq-take live-chats 50))))
             (msgs (egaf-untracked (egaf-get app :messages)))
             (msgs-tail (if (> (length msgs) 30) (last msgs 30) msgs))
             (payload
              (list :version 1
                    :me (egaf-untracked (egaf-get app :me))
                    :folders (egaf-untracked (egaf-get app :folders))
                    :category-unreads (egaf-untracked (egaf-get app :category-unreads))
                    :main-unread (or (egaf-untracked (egaf-get app :main-unread)) 0)
                    :archived-total (or (egaf-untracked (egaf-get app :archived-total)) 0)
                    :archived-unread (or (egaf-untracked (egaf-get app :archived-unread)) 0)
                    :chats chats-to-save
                    :active-chat-id (egaf-untracked (egaf-get app :active-chat-id))
                    :active-chat (egaf-untracked (egaf-get app :active-chat))
                    :active-topic-id (or (egaf-untracked (egaf-get app :active-topic-id)) 0)
                    :pinned-message (egaf-untracked (egaf-get app :pinned-message))
                    :topics (egaf-untracked (egaf-get app :topics))
                    :messages msgs-tail)))
        (when (consp chats-to-save)
          (make-directory dir t)
          (condition-case nil
              (progn
                (let ((coding-system-for-write 'utf-8-unix)
                      (print-length nil)
                      (print-level nil)
                      (print-Quoted t))
                  (ignore print-Quoted)
                  (with-temp-file tmp
                    (prin1 payload (current-buffer))
                    (insert "\n")))
                (unless (eq system-type 'windows-nt)
                  (ignore-errors (set-file-modes tmp #o600)))
                (rename-file tmp path t))
            (error (ignore-errors (when (file-exists-p tmp) (delete-file tmp))))))))))

(defun egaf-telegram-api-schedule-ui-cache-save (client app)
  "Coalesce writes to `ui-cache.eld' on CLIENT for APP."
  (when (and (egaf-telegram-client-p client)
             app (egaf-live-p app)
             (not noninteractive)
             (not (eq egfx-default-backend 'mock))
             (not (egaf-telegram-client-mock-p client))
             (not (egaf-telegram-client-demo-p client)))
    (when (timerp (egaf-telegram-client-ui-cache-timer client))
      (ignore-errors (cancel-timer (egaf-telegram-client-ui-cache-timer client))))
    (setf (egaf-telegram-client-ui-cache-timer client)
          (run-at-time
           1.0 nil
           (lambda ()
             (setf (egaf-telegram-client-ui-cache-timer client) nil)
             (when (egaf-live-p app)
               (egaf-telegram-api-save-ui-cache app)))))))

(defun egaf-telegram-api-notify (app msg &optional variant duration)
  "Display non-blocking toast MSG centered above composer on APP."
  (when (and app (egaf-has-view-p app))
    (egaf-ui-notify app msg
                    :variant (or variant 'info)
                    :duration (or duration 2.2)
                    :placement 'bottom-center
                    :bottom-offset 64.0)))

(defun egaf-telegram-api--json-bool (val)
  "Normalize JSON boolean VAL (`:false' -> nil)."
  (not (memq val '(nil :false))))

(defun egaf-telegram-api--sync-active-chat-meta (app chat)
  "Update APP `:active-chat' and derived structural flags inside a batch."
  (egaf-set app :active-chat chat)
  (egaf-set app :has-active-chat (not (null chat)))
  (egaf-set app :active-chat-can-send
            (if chat (egaf-telegram-api--json-bool (plist-get chat :can_send)) t))
  (egaf-set app :active-chat-kind (or (and chat (plist-get chat :kind)) "private"))
  (egaf-set app :active-chat-muted
            (and chat (egaf-telegram-api--json-bool (plist-get chat :is_muted))))
  (egaf-set app :active-chat-username (or (and chat (plist-get chat :username)) "")))

;;;; Deterministic Mock / Demo Dataset (Offline ERT & Demo Preview)

(defun egaf-telegram-api--seed-mock-data (client)
  "Populate CLIENT with deterministic Telegram chats, folders, and messages."
  (let ((now 1798300800))
    (setf (egaf-telegram-client-mock-folders client)
          (list (list :id 1 :title "Emacs" :icon "Custom" :unread_count 3)
                (list :id 2 :title "Channels" :icon "Channels" :unread_count 1)
                (list :id 3 :title "Personal" :icon "Private" :unread_count 2)))
    (setf (egaf-telegram-client-mock-chats client)
          (list
           (list :id 777001 :title "Emacs GFX & EGAF" :kind "supergroup"
                 :username "emacs_gfx" :subtitle "1,420 members, 86 online"
                 :avatar "" :is_online nil :is_verified t :is_forum t
                 :is_saved nil :is_pinned t :is_archived nil :is_muted nil
                 :can_send t :member_count 1420 :order "990"
                 :is_marked_unread nil
                 :unread_count 3 :unread_mentions 1 :unread_reactions 1
                 :typing "" :draft ""
                 :last_preview "Voice message (28s)" :last_sender "Elena"
                 :last_date (- now 120) :last_outgoing nil :last_delivery "incoming"
                 :folders '(1))
           (list :id 777000 :title "Saved Messages" :kind "saved"
                 :username "" :subtitle "Cloud storage & notes"
                 :avatar "" :is_online nil :is_verified nil :is_forum nil
                 :is_saved t :is_pinned t :is_archived nil :is_muted nil
                 :can_send t :member_count 1 :order "980"
                 :is_marked_unread nil
                 :unread_count 0 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft ""
                 :last_preview "📎 egaf-architecture-v2.pdf" :last_sender ""
                 :last_date (- now 940) :last_outgoing t :last_delivery "read"
                 :folders '(1 3))
           (list :id 777002 :title "Alice Chen" :kind "private"
                 :username "alice_chen" :subtitle "online"
                 :avatar "" :is_online t :is_verified nil :is_forum nil
                 :is_saved nil :is_pinned nil :is_archived nil :is_muted nil
                 :can_send t :member_count 2 :order "950"
                 :is_marked_unread nil
                 :unread_count 2 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft ""
                 :last_preview "Just tried the 3-pane split inside Emacs 30 — zero lag at 60 FPS!"
                 :last_sender ""
                 :last_date (- now 420) :last_outgoing nil :last_delivery "incoming"
                 :folders '(3))
           (list :id -1001889900 :title "Telegram Desktop Official" :kind "channel"
                 :username "desktop" :subtitle "428,900 subscribers"
                 :avatar "" :is_online nil :is_verified t :is_forum nil
                 :is_saved nil :is_pinned nil :is_archived nil :is_muted nil
                 :can_send nil :member_count 428900 :order "920"
                 :is_marked_unread nil
                 :unread_count 1 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft ""
                 :last_preview "📊 Poll: Which desktop workflow feature matters most to you?"
                 :last_sender ""
                 :last_date (- now 3800) :last_outgoing nil :last_delivery "incoming"
                 :folders '(2))
           (list :id 777004 :title "Rust & wgpu Systems" :kind "group"
                 :username "" :subtitle "318 members, 24 online"
                 :avatar "" :is_online nil :is_verified nil :is_forum nil
                 :is_saved nil :is_pinned nil :is_archived nil :is_muted t
                 :can_send t :member_count 318 :order "880"
                 :is_marked_unread nil
                 :unread_count 5 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft "Let's benchmark Metal SDF glyph caching"
                 :last_preview "Merged zero-copy texture atlas PR #142" :last_sender "Marco"
                 :last_date (- now 7200) :last_outgoing nil :last_delivery "incoming"
                 :folders '(1))
           (list :id 777005 :title "EGAF CI Bot" :kind "bot"
                 :username "egaf_ci_bot" :subtitle "bot"
                 :avatar "" :is_online nil :is_verified nil :is_forum nil
                 :is_saved nil :is_pinned nil :is_archived nil :is_muted nil
                 :can_send t :member_count 0 :order "840"
                 :is_marked_unread nil
                 :unread_count 0 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft ""
                 :last_preview "All workspace packages passed make check (0 warnings)."
                 :last_sender ""
                 :last_date (- now 21600) :last_outgoing nil :last_delivery "incoming"
                 :folders '(1))
           (list :id 777099 :title "Legacy Hackathon 2025" :kind "group"
                 :username "" :subtitle "42 members"
                 :avatar "" :is_online nil :is_verified nil :is_forum nil
                 :is_saved nil :is_pinned nil :is_archived t :is_muted t
                 :can_send t :member_count 42 :order "500"
                 :is_marked_unread nil
                 :unread_count 0 :unread_mentions 0 :unread_reactions 0
                 :typing "" :draft ""
                 :last_preview "Archived project wrap-up notes" :last_sender "Liam"
                 :last_date (- now 190000) :last_outgoing nil :last_delivery "incoming"
                 :folders nil)))
    (setf (egaf-telegram-client-mock-topics client)
          (list (cons 777001
                      (list (list :id 1 :name "General" :is_general t :is_closed nil :unread_count 2 :is_pinned t)
                            (list :id 12 :name "GPU & SDF Engine" :is_general nil :is_closed nil :unread_count 1 :is_pinned t)
                            (list :id 25 :name "EGAF Apps Showcase" :is_general nil :is_closed nil :unread_count 0 :is_pinned nil)))))
    (let ((ht (make-hash-table :test #'eql)))
      ;; 1. Emacs GFX & EGAF Supergroup Forum messages (incl. photo, video, spoiler, voice, thread)
      (puthash
       777001
       (list
        (list :id 101 :chat_id 777001 :topic_id 1
              :sender_id 0 :sender_name "System" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 88000) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "Pinned a message"
              :content '(:kind "service" :text "Alex pinned «EGAF 0.1.17 Release & TDLib Architecture»" :entities nil))
        (list :id 102 :chat_id 777001 :topic_id 1
              :sender_id 777000 :sender_name "Alex Rivera" :sender_avatar ""
              :is_outgoing t :is_channel_post nil :is_pinned t
              :date (- now 86500) :edited t :delivery "read" :views 0 :reply_count 1
              :forward_from "" :reply_to nil
              :reactions (list (list :emoji "🔥" :count 14 :chosen t)
                               (list :emoji "👍" :count 9 :chosen nil)
                               (list :emoji "❤️" :count 6 :chosen nil))
              :preview "EGAF 0.1.17 Release & TDLib Architecture"
              :content
              (list :kind "text"
                    :text "EGAF 0.1.17 is live! Every desktop app now supports OKLCH host-theme fusion, `egaf-dom` spatial text editing, and secret spoiler reveal.\n\nTry `M-x egaf-telegram` side-by-side with your Elisp buffers."
                    :entities
                    (list '(:start 0 :end 19 :kind "bold" :extra "")
                          '(:start 77 :end 87 :kind "code" :extra "")
                          '(:start 114 :end 135 :kind "spoiler" :extra "")
                          '(:start 142 :end 161 :kind "code" :extra ""))
                    :link_preview
                    '(:url "https://github.com/emacs-gfx/emacs-gfx"
                      :site_name "GitHub"
                      :title "emacs-gfx/emacs-gfx - Retained 60 FPS GPU Engine & App Framework"
                      :description "Declarative GPU-accelerated desktop applications in stock GNU Emacs 29.1+ with zero external UI dependencies.")))
        (list :id 103 :chat_id 777001 :topic_id 12
              :sender_id 2002 :sender_name "Marco Rossi" :sender_avatar "" :sender_rank "admin"
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 3400) :edited nil :delivery "incoming" :views 0
              :forward_from ""
              :reply_to '(:chat_id 777001 :message_id 102 :author "Alex Rivera"
                          :text "EGAF 0.1.17 is live! Every desktop app now supports OKLCH host-theme fusion…")
              :reactions (list (list :emoji "👍" :count 5 :chosen t))
              :preview "The split-window responsiveness at 500px is super clean."
              :content
              (list :kind "text"
                    :text "The split-window responsiveness at 500px is super clean. Also @alex_rdev check how crisp the SDF double-checkmarks render on Retina!"
                    :entities (list '(:start 62 :end 72 :kind "mention" :extra "@alex_rdev"))))
        (list :id 104 :chat_id 777001 :topic_id 1
              :sender_id 2003 :sender_name "Elena Vance" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 600) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil
              :reactions (list (list :emoji "❤️" :count 4 :chosen nil))
              :preview "📎 tdlib-protocol-notes.md"
              :content
              (list :kind "document"
                    :text "Uploaded the TDLib 1.8.67 JSON framing & waveform decoding notes."
                    :entities nil
                    :file_name "tdlib-protocol-notes.md"
                    :mime_type "text/markdown"
                    :file '(:file_id 501 :path "" :size 48620 :downloaded 48620 :downloading nil :completed t)))
        (list :id 105 :chat_id 777001 :topic_id 1
              :sender_id 2003 :sender_name "Elena Vance" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 300) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil
              :reactions (list (list :emoji "👍" :count 3 :chosen nil))
              :preview "🎤 Voice message (28s)"
              :content
              (list :kind "voice"
                    :text ""
                    :entities nil
                    :duration 28
                    :waveform '(5 9 16 24 20 12 28 31 19 14 22 27 18 9 7 15 26 30 25 17 12 21 29 23 16 10 19 25 22 14 18 24 15 11 8 6)
                    :is_listened nil
                    :file '(:file_id 502 :path "" :size 64200 :downloaded 64200 :downloading nil :completed t)))
        (list :id 106 :chat_id 777001 :topic_id 1
              :sender_id 2002 :sender_name "Marco Rossi" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 210) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "🎬 60 FPS GPU Demo Video"
              :content
              (list :kind "video"
                    :text "60 FPS GPU Demo Video"
                    :entities nil
                    :duration 18
                    :width 1280 :height 720
                    :has_spoiler nil
                    :thumb '(:file_id 510 :path "" :size 18400 :downloaded 18400 :downloading nil :completed t)
                    :file '(:file_id 511 :path "" :size 4200000 :downloaded 4200000 :downloading nil :completed t)))
        (list :id 107 :chat_id 777001 :topic_id 1
              :sender_id 2003 :sender_name "Elena Vance" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 120) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "🖼 Architecture Diagram"
              :content
              (list :kind "photo"
                    :text "EGAF Five-Layer GPU Architecture"
                    :entities nil
                    :width 1600 :height 960
                    :has_spoiler nil
                    :thumb '(:file_id 512 :path "" :size 24000 :downloaded 24000 :downloading nil :completed t)
                    :file '(:file_id 513 :path "" :size 480000 :downloaded 480000 :downloading nil :completed t))))
       ht)
      ;; 2. Saved Messages
      (puthash
       777000
       (list
        (list :id 201 :chat_id 777000 :topic_id 0
              :sender_id 777000 :sender_name "You" :sender_avatar ""
              :is_outgoing t :is_channel_post nil :is_pinned nil
              :date (- now 14200) :edited nil :delivery "read" :views 0
              :forward_from "Telegram Desktop Official" :reply_to nil :reactions nil
              :preview "Quick keyboard cheat sheet: / search, r reply, e edit, ? command palette"
              :content
              (list :kind "text"
                    :text "Quick keyboard cheat sheet:\n• `/` focus global chat search\n• `r` reply to selected message\n• `e` edit own message\n• `O` insert Org `tg:` link into notes"
                    :entities
                    (list '(:start 30 :end 33 :kind "code" :extra "")
                          '(:start 61 :end 64 :kind "code" :extra "")
                          '(:start 93 :end 96 :kind "code" :extra "")
                          '(:start 116 :end 119 :kind "code" :extra "")
                          '(:start 131 :end 136 :kind "code" :extra ""))))
        (list :id 202 :chat_id 777000 :topic_id 0
              :sender_id 777000 :sender_name "You" :sender_avatar ""
              :is_outgoing t :is_channel_post nil :is_pinned nil
              :date (- now 940) :edited nil :delivery "read" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "📎 egaf-architecture-v2.pdf"
              :content
              (list :kind "document"
                    :text "Architecture whitepaper backup"
                    :entities nil
                    :file_name "egaf-architecture-v2.pdf"
                    :mime_type "application/pdf"
                    :file '(:file_id 503 :path "" :size 2458112 :downloaded 2458112 :downloading nil :completed t))))
       ht)
      ;; 3. Alice Chen (Private DM with Video Note, Contact, Location, Dice, Call)
      (puthash
       777002
       (list
        (list :id 301 :chat_id 777002 :topic_id 0
              :sender_id 777002 :sender_name "Alice Chen" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 1800) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "Hey! Did you get TDLib QR login working inside EGAF?"
              :content '(:kind "text" :text "Hey! Did you get TDLib QR login working inside EGAF?" :entities nil))
        (list :id 302 :chat_id 777002 :topic_id 0
              :sender_id 777000 :sender_name "You" :sender_avatar ""
              :is_outgoing t :is_channel_post nil :is_pinned nil
              :date (- now 1200) :edited nil :delivery "read" :views 0
              :forward_from ""
              :reply_to '(:chat_id 777002 :message_id 301 :author "Alice Chen"
                          :text "Hey! Did you get TDLib QR login working inside EGAF?")
              :reactions (list (list :emoji "🎉" :count 1 :chosen nil))
              :preview "Yes! Pure Python ISO 18004 QR generator + ctypes libtdjson in an isolated ~/.emacs.d/egaf-telegram db."
              :content '(:kind "text" :text "Yes! Pure Python ISO 18004 QR generator + ctypes libtdjson in an isolated ~/.emacs.d/egaf-telegram db." :entities nil))
        (list :id 303 :chat_id 777002 :topic_id 0
              :sender_id 777002 :sender_name "Alice Chen" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 420) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "Just tried the 3-pane split inside Emacs 30 - zero lag at 60 FPS!"
              :content '(:kind "text" :text "Just tried the 3-pane split inside Emacs 30 - zero lag at 60 FPS!" :entities nil)))
       ht)
      ;; 4. Telegram Desktop Official Channel (with Interactive Poll)
      (puthash
       -1001889900
       (list
        (list :id 401 :chat_id -1001889900 :topic_id 0
              :sender_id -1001889900 :sender_name "Telegram Desktop Official" :sender_avatar ""
              :is_outgoing nil :is_channel_post t :is_pinned t
              :date (- now 52000) :edited nil :delivery "incoming" :views 38420
              :forward_from "" :reply_to nil
              :reactions (list (list :emoji "👍" :count 642 :chosen t)
                               (list :emoji "🔥" :count 318 :chosen nil)
                               (list :emoji "❤️" :count 205 :chosen nil))
              :preview "Telegram Desktop brings Chat Folders, Forum Topics, Voice Waveforms, and Instant Search."
              :content
              '(:kind "text"
                :text "Telegram Desktop brings Chat Folders, Forum Topics, 5-bit Voice Waveforms, Reactions, and Instant Search - now rendered natively on the Emacs GPU scene graph."
                :entities ((:start 0 :end 16 :kind "bold" :extra ""))))
        (list :id 402 :chat_id -1001889900 :topic_id 0
              :sender_id -1001889900 :sender_name "Telegram Desktop Official" :sender_avatar ""
              :is_outgoing nil :is_channel_post t :is_pinned nil
              :date (- now 3800) :edited nil :delivery "incoming" :views 19250
              :forward_from "" :reply_to nil
              :reactions (list (list :emoji "👍" :count 184 :chosen nil))
              :preview "📊 Poll: Which desktop workflow feature matters most to you?"
              :content
              (list :kind "poll"
                    :question "Which desktop workflow feature matters most to you?"
                    :total_voters 1250
                    :is_closed nil
                    :is_anonymous t
                    :options
                    (list (list :index 0 :text "Chat Folders & Forum Topics" :voter_count 450 :vote_percentage 36 :is_chosen t)
                          (list :index 1 :text "Keyboard-First Split Window + Org Links" :voter_count 525 :vote_percentage 42 :is_chosen nil)
                          (list :index 2 :text "Voice Note Speed & Waveform Scrubbing" :voter_count 175 :vote_percentage 14 :is_chosen nil)
                          (list :index 3 :text "Stealth Read & Multi-Theme Fusion" :voter_count 100 :vote_percentage 8 :is_chosen nil)))))
       ht)
      ;; 5. Rust & wgpu Systems Group
      (puthash
       777004
       (list
        (list :id 501 :chat_id 777004 :topic_id 0
              :sender_id 2002 :sender_name "Marco Rossi" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 7200) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "Merged zero-copy texture atlas PR #142"
              :content '(:kind "text" :text "Merged zero-copy texture atlas PR #142 - glyph rasterization memory dropped by 38%." :entities nil)))
       ht)
      ;; 6. EGAF CI Bot (with Inline Bot Keyboard Buttons!)
      (puthash
       777005
       (list
        (list :id 601 :chat_id 777005 :topic_id 0
              :sender_id 777005 :sender_name "EGAF CI Bot" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 21600) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :reply_markup
              (list (list '(:text "Re-run Suite" :kind "callback" :data "cmVydW4=")
                          '(:text "View CI Logs" :kind "url" :url "https://github.com/emacs-gfx/emacs-gfx/actions")))
              :preview "All workspace packages passed make check (0 warnings)."
              :content
              '(:kind "text"
                :text "Build #849 succeeded on macOS arm64, Linux x86_64, and Windows UCRT64:\n`make check` -> 0 warnings, all ERT & hermetic cold-boot gates green."
                :entities ((:start 71 :end 83 :kind "code" :extra "")))))
       ht)
      ;; 7. Archived Group
      (puthash
       777099
       (list
        (list :id 701 :chat_id 777099 :topic_id 0
              :sender_id 2008 :sender_name "Liam" :sender_avatar ""
              :is_outgoing nil :is_channel_post nil :is_pinned nil
              :date (- now 190000) :edited nil :delivery "incoming" :views 0
              :forward_from "" :reply_to nil :reactions nil
              :preview "Archived project wrap-up notes"
              :content '(:kind "text" :text "Archived project wrap-up notes." :entities nil)))
       ht)
      (setf (egaf-telegram-client-mock-messages client) ht))
    (let ((pht (make-hash-table :test #'eql)))
      (puthash 777001
               (list :bio "Official community for EGFX GPU scene engine and EGAF declarative Emacs desktop applications."
                     :phone ""
                     :members (list '(:id 777000 :name "Alex Rivera" :avatar "" :role "Creator")
                                    '(:id 2002 :name "Marco Rossi" :avatar "" :role "Administrator")
                                    '(:id 2003 :name "Elena Vance" :avatar "" :role "Member")
                                    '(:id 777002 :name "Alice Chen" :avatar "" :role "Member")))
               pht)
      (puthash 777002
               (list :bio "Systems programmer · Emacs & Lisp enthusiast · Building fast tools."
                     :phone "+1 415 890 2319"
                     :members nil)
               pht)
      (puthash -1001889900
               (list :bio "Official announcements and updates for Telegram Desktop across macOS, Linux, and Windows."
                     :phone ""
                     :members nil)
               pht)
      (setf (egaf-telegram-client-mock-profiles client) pht))))

(defun egaf-telegram-api--mock-filter-chats (client spec &optional query)
  "Filter CLIENT's mock chats by folder SPEC and optional search QUERY."
  (unless (egaf-telegram-client-mock-chats client)
    (egaf-telegram-api--seed-mock-data client))
  (let* ((all (egaf-telegram-client-mock-chats client))
         (q (downcase (string-trim (or query ""))))
         (arch-total 0)
         (arch-unread 0)
         (main-unread 0)
         (cat-unread 0)
         (cat-personal 0)
         (cat-groups 0)
         (cat-channels 0)
         (cat-bots 0)
         (out nil))
    (dolist (ch all)
      (let ((u (or (plist-get ch :unread_count) 0))
            (muted (plist-get ch :is_muted))
            (ck (plist-get ch :kind)))
        (if (plist-get ch :is_archived)
            (progn
              (cl-incf arch-total)
              (cl-incf arch-unread u))
          (when (or (> u 0) (plist-get ch :is_marked_unread))
            (cl-incf cat-unread))
          (unless muted
            (cl-incf main-unread u)
            (cond
             ((member ck '("private" "saved")) (cl-incf cat-personal u))
             ((member ck '("group" "supergroup")) (cl-incf cat-groups u))
             ((equal ck "channel") (cl-incf cat-channels u))
             ((equal ck "bot") (cl-incf cat-bots u))))))
      (let ((match-folder
             (cond
              ((not (string-empty-p q))
               (or (string-match-p (regexp-quote q) (downcase (or (plist-get ch :title) "")))
                   (string-match-p (regexp-quote q) (downcase (or (plist-get ch :username) "")))
                   (string-match-p (regexp-quote q) (downcase (or (plist-get ch :last_preview) "")))))
              ((equal spec "archive") (plist-get ch :is_archived))
              ((equal spec "unread")
               (and (not (plist-get ch :is_archived))
                    (or (> (or (plist-get ch :unread_count) 0) 0)
                        (plist-get ch :is_marked_unread))))
              ((equal spec "personal")
               (and (not (plist-get ch :is_archived))
                    (member (plist-get ch :kind) '("private" "saved"))))
              ((equal spec "groups")
               (and (not (plist-get ch :is_archived))
                    (member (plist-get ch :kind) '("group" "supergroup"))))
              ((equal spec "channels")
               (and (not (plist-get ch :is_archived))
                    (equal (plist-get ch :kind) "channel")))
              ((equal spec "bots")
               (and (not (plist-get ch :is_archived))
                    (equal (plist-get ch :kind) "bot")))
              ((string-prefix-p "folder:" (or spec ""))
               (let ((fid (string-to-number (substring spec 7))))
                 (and (not (plist-get ch :is_archived))
                      (memq fid (plist-get ch :folders)))))
              (t (not (plist-get ch :is_archived))))))
        (when match-folder
          (push (copy-sequence ch) out))))
    (setq out
          (sort (nreverse out)
                (lambda (a b)
                  (let ((pa (and (plist-get a :is_pinned) t))
                        (pb (and (plist-get b :is_pinned) t)))
                    (if (not (eq pa pb))
                        pa
                      (> (or (plist-get a :last_date) 0)
                         (or (plist-get b :last_date) 0)))))))
    (list :list_spec (or spec "main")
          :chats out
          :folders (copy-sequence (egaf-telegram-client-mock-folders client))
          :main_unread main-unread
          :archived_total arch-total
          :archived_unread arch-unread
          :category_unreads (list :unread cat-unread
                                  :personal cat-personal
                                  :groups cat-groups
                                  :channels cat-channels
                                  :bots cat-bots))))

(defun egaf-telegram-api--mock-handler (client op params)
  "Deterministic in-memory RPC handler for CLIENT on OP and PARAMS."
  (unless (egaf-telegram-client-mock-chats client)
    (egaf-telegram-api--seed-mock-data client))
  (pcase op
    ("bootstrap"
     (append (list :auth_state "ready"
                   :auth_mode "qr"
                   :connection_state "ready"
                   :api_source "mock"
                   :me '(:id 777000 :name "Alex Rivera" :username "alex_rdev" :phone "+86 138 **** 8000" :avatar ""))
             (egaf-telegram-api--mock-filter-chats client (or (plist-get params :list_spec) "main"))))
    ("get_chats"
     (egaf-telegram-api--mock-filter-chats client (or (plist-get params :list_spec) "main")))
    ("search_chats"
     (egaf-telegram-api--mock-filter-chats client "main" (plist-get params :query)))
    ("select_chat"
     (let* ((cid (plist-get params :chat_id))
            (tid (or (plist-get params :topic_id) 0))
            (auto-read (egaf-telegram-api--json-bool (plist-get params :auto_read)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql))
            (all-msgs (copy-sequence (gethash cid (egaf-telegram-client-mock-messages client))))
            (msgs (if (> tid 0)
                      (cl-remove-if-not (lambda (m) (eql (plist-get m :topic_id) tid)) all-msgs)
                    all-msgs))
            (pinned (cl-find-if (lambda (m) (plist-get m :is_pinned)) all-msgs))
            (topics (cdr (assq cid (egaf-telegram-client-mock-topics client)))))
       (when (and chat auto-read)
         (plist-put chat :unread_count 0)
         (plist-put chat :is_marked_unread nil))
       (list :chat (copy-sequence chat)
             :messages msgs
             :has_older nil
             :pinned_message pinned
             :topics topics)))
    ("mark_read"
     (let* ((cid (plist-get params :chat_id))
            (spec (or (plist-get params :list_spec) "main"))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat
         (plist-put chat :unread_count 0)
         (plist-put chat :is_marked_unread nil)
         (plist-put chat :unread_mentions 0)
         (plist-put chat :unread_reactions 0))
       (append (list :chat_id cid :marked 1)
               (egaf-telegram-api--mock-filter-chats client spec))))
    ("toggle_chat_unread"
     (let* ((cid (plist-get params :chat_id))
            (spec (or (plist-get params :list_spec) "main"))
            (unread-p (egaf-telegram-api--json-bool (plist-get params :is_marked_unread)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat
         (plist-put chat :is_marked_unread unread-p))
       (append (list :chat_id cid :is_marked_unread unread-p)
               (egaf-telegram-api--mock-filter-chats client spec))))
    ("send_text"
     (let* ((cid (plist-get params :chat_id))
            (txt (string-trim (or (plist-get params :text) "")))
            (rep-id (or (plist-get params :reply_to_message_id) 0))
            (tid (or (plist-get params :topic_id) 0))
            (sched (or (plist-get params :schedule_date) 0))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (rep-target (and (> rep-id 0)
                             (cl-find rep-id existing :key (lambda (m) (plist-get m :id)) :test #'eql)))
            (rep-info (when rep-target
                        (list :chat_id cid :message_id rep-id
                              :author (plist-get rep-target :sender_name)
                              :text (plist-get rep-target :preview))))
            (now (round (float-time)))
            (msg (list :id mid :chat_id cid :topic_id tid
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (if (> sched 0) sched now) :send_date sched
                       :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to rep-info :reactions nil
                       :preview txt
                       :content (list :kind "text" :text txt :entities nil)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (if (> sched 0)
           (puthash cid (append (gethash cid (egaf-telegram-client-mock-scheduled client))
                                (list msg))
                    (egaf-telegram-client-mock-scheduled client))
         (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
         (when chat
           (plist-put chat :last_preview txt)
           (plist-put chat :last_sender (if (member (plist-get chat :kind) '("group" "supergroup")) "You" ""))
           (plist-put chat :last_date now)
           (plist-put chat :last_outgoing t)
           (plist-put chat :last_delivery "read")
           (plist-put chat :draft "")))
       (list :message msg)))
    ("send_file"
     (let* ((cid (plist-get params :chat_id))
            (fpath (or (plist-get params :path) "attachment.bin"))
            (fname (file-name-nondirectory fpath))
            (cap (or (plist-get params :caption) ""))
            (as-photo (and (egaf-telegram-api--json-bool (plist-get params :as_photo))
                           (not (egaf-telegram-api--json-bool (plist-get params :force_document)))))
            (spoiler (egaf-telegram-api--json-bool (plist-get params :has_spoiler)))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (msg (list :id mid :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview (if (string-empty-p cap) fname cap)
                       :content (if as-photo
                                    (list :kind "photo" :text cap :entities nil
                                          :width 1280 :height 800 :has_spoiler spoiler
                                          :thumb (list :file_id mid :path fpath :completed t)
                                          :file (list :file_id mid :path fpath :completed t))
                                  (list :kind "document" :text cap :entities nil
                                        :file_name fname :mime_type "application/octet-stream"
                                        :file (list :file_id mid :path fpath :size 1024 :downloaded 1024 :completed t))))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("send_album"
     (let* ((cid (plist-get params :chat_id))
            (paths (append (plist-get params :paths) nil))
            (cap (or (plist-get params :caption) ""))
            (as-photo (and (egaf-telegram-api--json-bool (plist-get params :as_photo))
                           (not (egaf-telegram-api--json-bool (plist-get params :force_document)))))
            (spoiler (egaf-telegram-api--json-bool (plist-get params :has_spoiler)))
            (sched (or (plist-get params :schedule_date) 0))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (now (round (float-time))))
       (if (not as-photo)
           (let ((out-msgs nil))
             (cl-loop for fp in paths
                      for idx from 0
                      for mid = (cl-incf (egaf-telegram-client-mock-seq client))
                      for fnm = (file-name-nondirectory fp)
                      for c-i = (if (= idx 0) cap "")
                      for dm = (list :id mid :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                                     :sender_id 777000 :sender_name "You" :sender_avatar ""
                                     :is_outgoing t :is_channel_post nil :is_pinned nil
                                     :date now :edited nil :delivery "read" :views 0
                                     :forward_from "" :reply_to nil :reactions nil
                                     :preview (if (string-empty-p c-i) fnm c-i)
                                     :content (list :kind "document" :text c-i :entities nil
                                                    :file_name fnm :mime_type "application/octet-stream"
                                                    :file (list :file_id mid :path fp :size 1024 :downloaded 1024 :completed t)))
                      do (push dm out-msgs))
             (setq out-msgs (nreverse out-msgs))
             (unless (> sched 0)
               (puthash cid (append existing out-msgs) (egaf-telegram-client-mock-messages client)))
             (list :messages out-msgs :scheduled (> sched 0)))
         (let* ((base-id (cl-incf (egaf-telegram-client-mock-seq client)))
                (aid (format "alb_%d" base-id))
                (items (cl-loop for fp in paths
                                for idx from 0
                                for sub-id = (if (= idx 0) base-id (cl-incf (egaf-telegram-client-mock-seq client)))
                                for ext = (downcase (or (file-name-extension fp) ""))
                                for ikind = (if (member ext '("mp4" "mov" "mkv" "webm")) "video" "photo")
                                collect (list :message_id sub-id
                                              :kind ikind
                                              :width 1280 :height 800 :duration 0
                                              :has_spoiler spoiler
                                              :thumb (list :file_id sub-id :path fp :completed t)
                                              :file (list :file_id sub-id :path fp :completed t))))
                (msg (list :id base-id :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                           :album_id aid
                           :sender_id 777000 :sender_name "You" :sender_avatar ""
                           :is_outgoing t :is_channel_post nil :is_pinned nil
                           :date now :edited nil :delivery "read" :views 0
                           :forward_from "" :reply_to nil :reactions nil
                           :preview (if (string-empty-p cap) (format "Album (%d items)" (length items)) cap)
                           :content (list :kind "album" :text cap :entities nil :items items))))
           (unless (> sched 0)
             (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client)))
           (list :messages (list msg) :scheduled (> sched 0))))))
    ("send_chat_action"
     '(:ok t))
    ("send_voice"
     (let* ((cid (plist-get params :chat_id))
            (dur (max 1 (round (float (or (plist-get params :duration) 3)))))
            (fpath (or (plist-get params :path) ""))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (msg (list :id mid :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview (format "Voice message (%ds)" dur)
                       :content (list :kind "voice" :text (or (plist-get params :caption) "")
                                      :entities nil :duration dur
                                      :waveform '(6 14 22 18 28 24 15 11 20 26 19 12)
                                      :is_listened nil
                                      :file (list :file_id mid :path fpath :size 16000 :downloaded 16000 :completed t)))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("send_poll"
     (let* ((cid (plist-get params :chat_id))
            (qtxt (or (plist-get params :question) "Poll"))
            (opts-raw (append (plist-get params :options) nil))
            (anon (egaf-telegram-api--json-bool (plist-get params :is_anonymous)))
            (tid (or (plist-get params :topic_id) 0))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (opts (cl-loop for o in opts-raw for idx from 0
                           collect (list :index idx :text o :voter_count 0
                                         :vote_percentage 0 :is_chosen nil)))
            (msg (list :id mid :chat_id cid :topic_id tid
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview (concat "📊 Poll: " qtxt)
                       :content (list :kind "poll" :question qtxt :total_voters 0
                                      :is_closed nil :is_anonymous anon :options opts))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("send_dice"
     (let* ((cid (plist-get params :chat_id))
            (em (or (plist-get params :emoji) "🎲"))
            (tid (or (plist-get params :topic_id) 0))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (msg (list :id mid :chat_id cid :topic_id tid
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview (format "%s 6" em)
                       :content (list :kind "dice" :emoji em :value 6 :text "" :entities nil))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("send_sticker"
     (let* ((cid (plist-get params :chat_id))
            (em (or (plist-get params :emoji) "🚀"))
            (sid (let ((s (or (plist-get params :set_id) "")))
                   (if (string-empty-p s) "egaf_pack" s)))
            (sfid (or (plist-get params :file_id) 901))
            (rem (or (plist-get params :remote_id) "stk1"))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (msg (list :id mid :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview (format "%s Sticker" em)
                       :content (list :kind "sticker" :emoji em
                                      :set_id sid :sticker_file_id sfid :remote_id rem
                                      :width 160 :height 160 :file nil))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("send_animation"
     (let* ((cid (plist-get params :chat_id))
            (mid (cl-incf (egaf-telegram-client-mock-seq client)))
            (existing (gethash cid (egaf-telegram-client-mock-messages client)))
            (msg (list :id mid :chat_id cid :topic_id (or (plist-get params :topic_id) 0)
                       :sender_id 777000 :sender_name "You" :sender_avatar ""
                       :is_outgoing t :is_channel_post nil :is_pinned nil
                       :date (round (float-time)) :edited nil :delivery "read" :views 0
                       :forward_from "" :reply_to nil :reactions nil
                       :preview "GIF"
                       :content (list :kind "animation" :text "" :entities nil :duration 3
                                      :width 320 :height 240 :thumb nil :file nil))))
       (puthash cid (append existing (list msg)) (egaf-telegram-client-mock-messages client))
       (list :message msg)))
    ("get_stickers_and_gifs"
     (let* ((favs (egaf-telegram-client-mock-fav-stickers client))
            (base (list '(:file_id 901 :remote_id "stk1" :set_id "egaf_pack" :emoji "🚀" :width 128 :height 128 :thumb nil :file nil)
                        '(:file_id 902 :remote_id "stk2" :set_id "egaf_pack" :emoji "🔥" :width 128 :height 128 :thumb nil :file nil)
                        '(:file_id 903 :remote_id "stk3" :set_id "egaf_pack" :emoji "🎉" :width 128 :height 128 :thumb nil :file nil)
                        '(:file_id 904 :remote_id "stk4" :set_id "egaf_pack" :emoji "🫡" :width 128 :height 128 :thumb nil :file nil)))
            (tagged (mapcar (lambda (s)
                              (let ((cp (copy-sequence s)))
                                (plist-put cp :is_favorite
                                           (not (null (memql (plist-get s :file_id) favs))))
                                cp))
                            base)))
       (list :stickers (sort tagged (lambda (a b)
                                      (and (plist-get a :is_favorite)
                                           (not (plist-get b :is_favorite)))))
             :gifs (list '(:file_id 951 :remote_id "gif1" :width 160 :height 120 :duration 3 :thumb nil :file nil)))))
    ("get_sticker_set"
     (let* ((sid (let ((raw (or (plist-get params :set_id) "egaf_pack")))
                   (if (string-empty-p (format "%s" raw)) "egaf_pack" (format "%s" raw))))
            (favs (egaf-telegram-client-mock-fav-stickers client))
            (inst (not (null (member sid (egaf-telegram-client-mock-installed-sets client)))))
            (items (mapcar (lambda (s)
                             (let ((cp (copy-sequence s)))
                               (plist-put cp :set_id sid)
                               (plist-put cp :is_favorite
                                          (not (null (memql (plist-get s :file_id) favs))))
                               cp))
                           (list '(:file_id 901 :remote_id "stk1" :emoji "🚀" :width 128 :height 128 :thumb nil :file nil)
                                 '(:file_id 902 :remote_id "stk2" :emoji "🔥" :width 128 :height 128 :thumb nil :file nil)
                                 '(:file_id 903 :remote_id "stk3" :emoji "🎉" :width 128 :height 128 :thumb nil :file nil)
                                 '(:file_id 904 :remote_id "stk4" :emoji "🫡" :width 128 :height 128 :thumb nil :file nil)
                                 '(:file_id 905 :remote_id "stk5" :emoji "⚡" :width 128 :height 128 :thumb nil :file nil)
                                 '(:file_id 906 :remote_id "stk6" :emoji "💎" :width 128 :height 128 :thumb nil :file nil)))))
       (list :id sid :title "EGAF GPU Mascots" :name "egaf_mascots"
             :is_installed inst :is_official t :count (length items)
             :stickers items)))
    ("toggle_sticker_set"
     (let* ((sid (format "%s" (or (plist-get params :set_id) "egaf_pack")))
            (inst (egaf-telegram-api--json-bool (plist-get params :install)))
            (cur (egaf-telegram-client-mock-installed-sets client)))
       (setf (egaf-telegram-client-mock-installed-sets client)
             (if inst
                 (if (member sid cur) cur (cons sid cur))
               (remove sid cur)))
       (list :set_id sid :is_installed inst)))
    ("toggle_favorite_sticker"
     (let* ((fid (or (plist-get params :file_id) 901))
            (rem-p (egaf-telegram-api--json-bool (plist-get params :remove)))
            (cur (egaf-telegram-client-mock-fav-stickers client)))
       (setf (egaf-telegram-client-mock-fav-stickers client)
             (if rem-p
                 (remq fid cur)
               (if (memql fid cur) cur (cons fid cur))))
       (list :file_id fid :is_favorite (not rem-p))))
    ("callback_query"
     '(:text "CI workflow queued successfully!" :show_alert nil :url ""))
    ("get_message_link"
     (list :link (format "https://t.me/c/%s/%s"
                         (abs (or (plist-get params :chat_id) 0))
                         (or (plist-get params :message_id) 0))))
    ("get_message_thread"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client)))
            (reps (cl-remove-if-not
                   (lambda (m)
                     (let ((r (plist-get m :reply_to)))
                       (and (consp r) (eql (plist-get r :message_id) mid))))
                   bucket)))
       (list :chat_id cid :root_id mid :messages reps)))
    ("get_chat_media"
     (let* ((cid (plist-get params :chat_id))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client)))
            (media (cl-remove-if-not
                    (lambda (m)
                      (member (plist-get (plist-get m :content) :kind)
                              '("photo" "video" "animation" "video_note" "album")))
                    bucket)))
       (list :chat_id cid :messages media)))
    ("edit_message"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (txt (string-trim (or (plist-get params :text) "")))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client)))
            (found nil))
       (puthash cid
                (mapcar (lambda (m)
                          (if (eql (plist-get m :id) mid)
                              (let ((cp (copy-sequence m)))
                                (plist-put cp :edited t)
                                (plist-put cp :preview txt)
                                (plist-put cp :content (list :kind "text" :text txt :entities nil))
                                (setq found cp)
                                cp)
                            m))
                        bucket)
                (egaf-telegram-client-mock-messages client))
       (list :message (or found (list :id mid :chat_id cid :preview txt)))))
    ("delete_messages"
     (let* ((cid (plist-get params :chat_id))
            (mids (append (plist-get params :message_ids) nil))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client))))
       (puthash cid
                (cl-remove-if (lambda (m) (memql (plist-get m :id) mids)) bucket)
                (egaf-telegram-client-mock-messages client))
       (list :chat_id cid :deleted mids)))
    ("forward_messages"
     (let* ((to-cid (plist-get params :to_chat_id))
            (from-cid (plist-get params :from_chat_id))
            (mids (append (plist-get params :message_ids) nil))
            (send-copy (egaf-telegram-api--json-bool (plist-get params :send_copy)))
            (from-chat (cl-find from-cid (egaf-telegram-client-mock-chats client)
                                :key (lambda (c) (plist-get c :id)) :test #'eql))
            (src-msgs (gethash from-cid (egaf-telegram-client-mock-messages client)))
            (dst-msgs (gethash to-cid (egaf-telegram-client-mock-messages client))))
       (dolist (mid mids)
         (when-let* ((orig (cl-find mid src-msgs :key (lambda (m) (plist-get m :id)) :test #'eql)))
           (let ((cp (copy-sequence orig))
                 (nmid (cl-incf (egaf-telegram-client-mock-seq client))))
             (plist-put cp :id nmid)
             (plist-put cp :chat_id to-cid)
             (plist-put cp :is_outgoing t)
             (plist-put cp :sender_name "You")
             (plist-put cp :forward_from
                        (if send-copy
                            ""
                          (or (and from-chat (plist-get from-chat :title)) "Chat")))
             (plist-put cp :date (round (float-time)))
             (setq dst-msgs (append dst-msgs (list cp))))))
       (puthash to-cid dst-msgs (egaf-telegram-client-mock-messages client))
       (list :to_chat_id to-cid :count (length mids) :send_copy send-copy)))
    ("toggle_reaction"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (emoji (or (plist-get params :emoji) "👍"))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client))))
       (puthash
        cid
        (mapcar
         (lambda (m)
           (if (not (eql (plist-get m :id) mid))
               m
             (let* ((cp (copy-sequence m))
                    (rs (copy-sequence (plist-get cp :reactions)))
                    (hit (cl-find emoji rs :key (lambda (r) (plist-get r :emoji)) :test #'equal))
                    (next-rs
                     (if hit
                         (let* ((was (egaf-telegram-api--json-bool (plist-get hit :chosen)))
                                (nc (+ (or (plist-get hit :count) 1) (if was -1 1))))
                           (delq nil
                                 (mapcar (lambda (r)
                                           (if (equal (plist-get r :emoji) emoji)
                                               (when (> nc 0)
                                                 (list :emoji emoji :count nc :chosen (not was)))
                                             r))
                                         rs)))
                       (append rs (list (list :emoji emoji :count 1 :chosen t))))))
               (plist-put cp :reactions next-rs)
               cp)))
         bucket)
        (egaf-telegram-client-mock-messages client))
       '(:ok t)))
    ("answer_poll"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (oidx (or (plist-get params :option_index) 0))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client))))
       (puthash
        cid
        (mapcar
         (lambda (m)
           (if (not (eql (plist-get m :id) mid))
               m
             (let* ((cp (copy-sequence m))
                    (cnt (copy-sequence (plist-get cp :content)))
                    (opts (plist-get cnt :options))
                    (tot (max 1 (or (plist-get cnt :total_voters) 100)))
                    (new-opts
                     (mapcar
                      (lambda (o)
                        (let* ((idx (plist-get o :index))
                               (was (egaf-telegram-api--json-bool (plist-get o :is_chosen)))
                               (now-c (= idx oidx))
                               (vc (max 0 (+ (or (plist-get o :voter_count) 0)
                                             (cond ((and now-c (not was)) 1)
                                                   ((and was (not now-c)) -1)
                                                   (t 0)))))
                               (pct (round (* 100.0 (/ (float vc) (float tot))))))
                          (list :index idx
                                :text (plist-get o :text)
                                :voter_count vc
                                :vote_percentage pct
                                :is_chosen now-c)))
                      opts)))
               (plist-put cnt :options new-opts)
               (plist-put cp :content cnt)
               cp)))
         bucket)
        (egaf-telegram-client-mock-messages client))
       '(:ok t)))
    ("pin_message"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (unpin (egaf-telegram-api--json-bool (plist-get params :unpin)))
            (bucket (gethash cid (egaf-telegram-client-mock-messages client))))
       (puthash cid
                (mapcar (lambda (m)
                          (if (eql (plist-get m :id) mid)
                              (let ((cp (copy-sequence m)))
                                (plist-put cp :is_pinned (not unpin))
                                cp)
                            m))
                        bucket)
                (egaf-telegram-client-mock-messages client))
       '(:ok t)))
    ("toggle_pin_chat"
     (let* ((cid (plist-get params :chat_id))
            (pinned (egaf-telegram-api--json-bool (plist-get params :is_pinned)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat (plist-put chat :is_pinned pinned))
       (egaf-telegram-api--mock-filter-chats client (or (plist-get params :list_spec) "main"))))
    ("toggle_mute_chat"
     (let* ((cid (plist-get params :chat_id))
            (spec (or (plist-get params :list_spec) "main"))
            (mute (egaf-telegram-api--json-bool (plist-get params :mute)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat (plist-put chat :is_muted mute))
       (append (list :chat_id cid :is_muted mute)
               (egaf-telegram-api--mock-filter-chats client spec))))
    ("toggle_archive_chat"
     (let* ((cid (plist-get params :chat_id))
            (spec (or (plist-get params :list_spec) "main"))
            (arch (egaf-telegram-api--json-bool (plist-get params :archive)))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat
         (plist-put chat :is_archived arch)
         (plist-put chat :is_pinned nil))
       (egaf-telegram-api--mock-filter-chats client spec)))
    ("save_draft"
     (let* ((cid (plist-get params :chat_id))
            (txt (or (plist-get params :text) ""))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat
         (plist-put chat :draft (if (string-empty-p (string-trim txt)) "" txt)))
       '(:ok t)))
    ("search_chat_messages"
     (let* ((cid (plist-get params :chat_id))
            (q (downcase (string-trim (or (plist-get params :query) ""))))
            (flt (or (plist-get params :filter) "empty"))
            (msgs (gethash cid (egaf-telegram-client-mock-messages client)))
            (hits
             (cl-remove-if-not
              (lambda (m)
                (let* ((cnt (plist-get m :content))
                       (kind (plist-get cnt :kind))
                       (txt (downcase (or (plist-get m :preview) ""))))
                  (and (or (string-empty-p q)
                           (string-match-p (regexp-quote q) txt))
                       (pcase flt
                         ("media" (member kind '("photo" "video" "animation" "video_note")))
                         ("files" (equal kind "document"))
                         ("links" (or (plist-get cnt :link_preview)
                                      (string-match-p "https?://" txt)))
                         ("voice" (member kind '("voice" "audio")))
                         (_ t)))))
              msgs)))
       (list :chat_id cid :filter flt :total_count (length hits) :messages hits)))
    ("get_chat_info"
     (let* ((cid (plist-get params :chat_id))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql))
            (prof (gethash cid (egaf-telegram-client-mock-profiles client)))
            (kind (or (plist-get chat :kind) "private")))
       (list :chat (copy-sequence chat)
             :bio (or (plist-get prof :bio) "Telegram encrypted conversation.")
             :phone (or (plist-get prof :phone) "")
             :invite_link (or (plist-get prof :invite_link)
                              (when (member kind '("group" "supergroup" "channel"))
                                (format "https://t.me/+egaf_%s" (abs cid))))
             :can_manage (member kind '("group" "supergroup" "channel"))
             :can_invite (member kind '("group" "supergroup"))
             :is_blocked (egaf-telegram-api--json-bool (plist-get prof :is_blocked))
             :common_groups_count (if (equal kind "private") 1 0)
             :folder_ids (plist-get chat :folders)
             :members (plist-get prof :members))))
    ("get_contacts"
     (list :contacts
           (list '(:id 777002 :name "Alice Chen" :username "alice_chen"
                       :phone "+1 415 890 2319" :avatar "" :is_online t :subtitle "online")
                 '(:id 2002 :name "Marco Rossi" :username "mrossi"
                       :phone "" :avatar "" :is_online t :subtitle "online")
                 '(:id 2003 :name "Elena Vance" :username "elena_v"
                       :phone "" :avatar "" :is_online nil :subtitle "last seen recently"))))
    ("open_private_chat"
     (let* ((uid (plist-get params :user_id))
            (existing (cl-find uid (egaf-telegram-client-mock-chats client)
                               :key (lambda (c) (plist-get c :id)) :test #'eql))
            (ch (or existing
                    (list :id uid :title (format "Contact %s" uid) :kind "private"
                          :username "" :subtitle "online" :avatar ""
                          :is_online t :is_verified nil :is_forum nil :is_saved nil
                          :is_pinned nil :is_archived nil :is_muted nil :can_send t
                          :unread_count 0 :unread_mentions 0 :unread_reactions 0
                          :last_preview "" :last_sender "" :last_date (round (float-time))))))
       (unless existing
         (push ch (egaf-telegram-client-mock-chats client)))
       (list :chat (copy-sequence ch))))
    ("get_calls"
     (list :calls
           (list (list :id 801 :chat_id 777002 :title "Alice Chen" :avatar ""
                       :date (- (round (float-time)) 3600) :duration 412
                       :is_outgoing t :is_video nil :is_missed nil)
                 (list :id 802 :chat_id 777002 :title "Alice Chen" :avatar ""
                       :date (- (round (float-time)) 86400) :duration 0
                       :is_outgoing nil :is_video t :is_missed t))))
    ("search_global_messages"
     (let ((q (downcase (string-trim (or (plist-get params :query) ""))))
           (hits nil))
       (maphash
        (lambda (cid msgs)
          (let ((ch (cl-find cid (egaf-telegram-client-mock-chats client)
                             :key (lambda (c) (plist-get c :id)) :test #'eql)))
            (dolist (m msgs)
              (when (and (not (string-empty-p q))
                         (string-match-p (regexp-quote q)
                                         (downcase (or (plist-get m :preview) ""))))
                (let ((cp (copy-sequence m)))
                  (plist-put cp :chat_title (or (plist-get ch :title) "Chat"))
                  (plist-put cp :chat_avatar (or (plist-get ch :avatar) ""))
                  (push cp hits))))))
        (egaf-telegram-client-mock-messages client))
       (list :messages (nreverse hits))))
    ("get_my_profile"
     '(:id 777000 :first_name "Alex" :last_name "Rivera"
           :username "alex_rdev" :phone "+86 138 **** 8000"
           :bio "Declarative GPU desktop user on GNU Emacs."))
    ("update_my_profile"
     (list :auth_state "ready"
           :me (list :id 777000
                     :name (string-trim (format "%s %s"
                                                (or (plist-get params :first_name) "Alex")
                                                (or (plist-get params :last_name) "")))
                     :username "alex_rdev"
                     :phone "+86 138 **** 8000"
                     :avatar "")))
    ("create_group"
     (let* ((title (or (plist-get params :title) "New Group"))
            (cid (- -100990000 (cl-incf (egaf-telegram-client-mock-seq client))))
            (ch (list :id cid :title title :kind "group" :subtitle "1 member"
                      :avatar "" :can_send t :unread_count 0
                      :last_preview "Created the group" :last_sender "You"
                      :last_date (round (float-time)) :last_outgoing t)))
       (push ch (egaf-telegram-client-mock-chats client))
       (list :chat ch)))
    ("create_channel"
     (let* ((title (or (plist-get params :title) "New Channel"))
            (cid (- -100880000 (cl-incf (egaf-telegram-client-mock-seq client))))
            (ch (list :id cid :title title :kind "channel" :subtitle "1 subscriber"
                      :avatar "" :can_send t :unread_count 0
                      :last_preview "Channel created" :last_sender ""
                      :last_date (round (float-time)) :last_outgoing t)))
       (push ch (egaf-telegram-client-mock-chats client))
       (list :chat ch)))
    ("join_chat"
     (let* ((target (or (plist-get params :target) "new_chat"))
            (cid (- -100770000 (cl-incf (egaf-telegram-client-mock-seq client))))
            (ch (list :id cid :title (concat "Joined " target) :kind "supergroup"
                      :subtitle "128 members" :avatar "" :can_send t :unread_count 0
                      :last_preview "Joined conversation" :last_sender ""
                      :last_date (round (float-time)) :last_outgoing nil)))
       (push ch (egaf-telegram-client-mock-chats client))
       (list :chat ch)))
    ("leave_chat"
     (let ((cid (plist-get params :chat_id))
           (spec (or (plist-get params :list_spec) "main")))
       (setf (egaf-telegram-client-mock-chats client)
             (cl-remove-if (lambda (c) (eql (plist-get c :id) cid))
                           (egaf-telegram-client-mock-chats client)))
       (append (list :chat_id cid)
               (egaf-telegram-api--mock-filter-chats client spec))))
    ("delete_chat"
     (let ((cid (plist-get params :chat_id))
           (spec (or (plist-get params :list_spec) "main")))
       (setf (egaf-telegram-client-mock-chats client)
             (cl-remove-if (lambda (c) (eql (plist-get c :id) cid))
                           (egaf-telegram-client-mock-chats client)))
       (remhash cid (egaf-telegram-client-mock-messages client))
       (append (list :chat_id cid)
               (egaf-telegram-api--mock-filter-chats client spec))))
    ("clear_history"
     (let ((cid (plist-get params :chat_id)))
       (puthash cid nil (egaf-telegram-client-mock-messages client))
       (list :chat_id cid)))
    ("load_around_message"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (base (copy-sequence (gethash cid (egaf-telegram-client-mock-messages client))))
            (msgs (if (cl-find mid base :key (lambda (m) (plist-get m :id)) :test #'eql)
                      base
                    (cons (list :id mid :chat_id cid :topic_id 1
                                :sender_id 2002 :sender_name "Marco Rossi" :sender_avatar ""
                                :is_outgoing nil :date (- (round (float-time)) 120000)
                                :delivery "incoming"
                                :preview "Historical archived architecture message"
                                :content '(:kind "text"
                                           :text "Historical archived architecture message"
                                           :entities nil))
                          base))))
       (list :chat_id cid :target_id mid :messages msgs :has_older nil)))
    ("get_pinned_messages"
     (let* ((cid (plist-get params :chat_id))
            (msgs (cl-remove-if-not
                   (lambda (m) (plist-get m :is_pinned))
                   (gethash cid (egaf-telegram-client-mock-messages client)))))
       (list :chat_id cid :messages msgs)))
    ("jump_to_date"
     (let* ((cid (plist-get params :chat_id))
            (msgs (copy-sequence (gethash cid (egaf-telegram-client-mock-messages client))))
            (mid (or (plist-get (car msgs) :id) 0)))
       (list :chat_id cid :target_id mid :messages msgs :has_older nil)))
    ("next_unread_mention"
     (let* ((cid (plist-get params :chat_id))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql))
            (msgs (copy-sequence (gethash cid (egaf-telegram-client-mock-messages client))))
            (hit (or (cl-find-if (lambda (m) (string-match-p "@" (or (plist-get m :preview) ""))) msgs)
                     (car (last msgs)))))
       (when chat (plist-put chat :unread_mentions 0))
       (list :chat_id cid :target_id (or (plist-get hit :id) 0) :messages msgs :remaining 0)))
    ("next_unread_reaction"
     (let* ((cid (plist-get params :chat_id))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql))
            (msgs (copy-sequence (gethash cid (egaf-telegram-client-mock-messages client))))
            (hit (or (cl-find-if (lambda (m) (consp (plist-get m :reactions))) msgs)
                     (car (last msgs)))))
       (when chat (plist-put chat :unread_reactions 0))
       (list :chat_id cid :target_id (or (plist-get hit :id) 0) :messages msgs :remaining 0)))
    ("get_chat_completions"
     (let ((kind (or (plist-get params :kind) "mentions"))
           (q (downcase (or (plist-get params :query) ""))))
       (if (equal kind "commands")
           (list :kind "commands"
                 :items (cl-remove-if-not
                         (lambda (it)
                           (or (string-empty-p q)
                               (string-match-p (regexp-quote q) (plist-get it :command))))
                         (list '(:command "/status" :bot "egaf_ci_bot" :description "Show CI status" :insert "/status ")
                               '(:command "/help" :bot "egaf_ci_bot" :description "Show bot help" :insert "/help "))))
         (list :kind "mentions"
               :items (cl-remove-if-not
                       (lambda (it)
                         (or (string-empty-p q)
                             (string-match-p (regexp-quote q) (downcase (plist-get it :name)))
                             (string-match-p (regexp-quote q) (downcase (plist-get it :username)))))
                       (list '(:user_id 777002 :name "Alice Chen" :username "alice_chen" :avatar "" :insert "@alice_chen ")
                             '(:user_id 2002 :name "Marco Rossi" :username "mrossi" :avatar "" :insert "@mrossi ")
                             '(:user_id 2003 :name "Elena Vance" :username "elena_v" :avatar "" :insert "@elena_v ")))))))
    ("get_scheduled_messages"
     (let ((cid (plist-get params :chat_id)))
       (list :chat_id cid :messages (copy-sequence (gethash cid (egaf-telegram-client-mock-scheduled client))))))
    ("send_scheduled_now"
     (let* ((cid (plist-get params :chat_id))
            (mid (plist-get params :message_id))
            (scheds (gethash cid (egaf-telegram-client-mock-scheduled client)))
            (hit (cl-find mid scheds :key (lambda (m) (plist-get m :id)) :test #'eql)))
       (puthash cid (cl-remove-if (lambda (m) (eql (plist-get m :id) mid)) scheds)
                (egaf-telegram-client-mock-scheduled client))
       (when hit
         (puthash cid (append (gethash cid (egaf-telegram-client-mock-messages client)) (list hit))
                  (egaf-telegram-client-mock-messages client)))
       (list :ok t :message hit)))
    ("delete_scheduled_messages"
     (let* ((cid (plist-get params :chat_id))
            (mids (append (plist-get params :message_ids) nil))
            (scheds (gethash cid (egaf-telegram-client-mock-scheduled client))))
       (puthash cid (cl-remove-if (lambda (m) (memql (plist-get m :id) mids)) scheds)
                (egaf-telegram-client-mock-scheduled client))
       (list :deleted mids)))
    ("translate_text"
     (let ((txt (or (plist-get params :text) ""))
           (to-l (or (plist-get params :to_lang) "zh")))
       (list :chat_id (plist-get params :chat_id)
             :message_id (plist-get params :message_id)
             :to_lang to-l
             :provider "Telegram"
             :text (format "[%s] %s" (upcase to-l) txt))))
    ("transcribe_voice"
     (list :chat_id (plist-get params :chat_id)
           :message_id (plist-get params :message_id)
           :provider "TDLib"
           :text "Voice note transcription: EGAF 60 FPS GPU rendering is crystal clear."))
    ("get_message_reactions"
     (list :chat_id (plist-get params :chat_id)
           :message_id (plist-get params :message_id)
           :reactions (list '(:user_id 777002 :name "Alice Chen" :avatar "" :emoji "🔥" :date 1798300700)
                            '(:user_id 2002 :name "Marco Rossi" :avatar "" :emoji "👍" :date 1798300600))))
    ("get_folder_info"
     (let* ((fid (plist-get params :folder_id))
            (f (cl-find fid (egaf-telegram-client-mock-folders client)
                        :key (lambda (x) (plist-get x :id)) :test #'eql)))
       (list :id fid :title (or (plist-get f :title) "Folder")
             :included_chat_ids '(777001)
             :include_contacts nil :include_non_contacts nil
             :include_bots nil :include_groups t :include_channels nil
             :exclude_muted nil :exclude_read nil)))
    ("save_folder"
     (let* ((fid (or (plist-get params :folder_id) 0))
            (title (or (plist-get params :title) "Folder"))
            (cur (egaf-telegram-client-mock-folders client))
            (real-id (if (> fid 0) fid (1+ (length cur)))))
       (if (> fid 0)
           (setf (egaf-telegram-client-mock-folders client)
                 (mapcar (lambda (f)
                           (if (eql (plist-get f :id) fid)
                               (list :id fid :title title :icon "Custom" :unread_count 0)
                             f))
                         cur))
         (setf (egaf-telegram-client-mock-folders client)
               (append cur (list (list :id real-id :title title :icon "Custom" :unread_count 0)))))
       (append (list :folder_id real-id)
               (egaf-telegram-api--mock-filter-chats client "main"))))
    ("delete_folder"
     (let ((fid (plist-get params :folder_id)))
       (setf (egaf-telegram-client-mock-folders client)
             (cl-remove-if (lambda (f) (eql (plist-get f :id) fid))
                           (egaf-telegram-client-mock-folders client)))
       (egaf-telegram-api--mock-filter-chats client "main")))
    ("add_chat_to_folder"
     (let* ((cid (plist-get params :chat_id))
            (fid (plist-get params :folder_id))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql)))
       (when chat
         (let ((fs (plist-get chat :folders)))
           (unless (memql fid fs)
             (plist-put chat :folders (cons fid fs)))))
       (egaf-telegram-api--mock-filter-chats client "main")))
    ("set_chat_title_and_desc"
     (let* ((cid (plist-get params :chat_id))
            (title (plist-get params :title))
            (desc (plist-get params :description))
            (chat (cl-find cid (egaf-telegram-client-mock-chats client)
                           :key (lambda (c) (plist-get c :id)) :test #'eql))
            (prof (or (gethash cid (egaf-telegram-client-mock-profiles client))
                      (list :bio "" :phone "" :members nil))))
       (when (and chat (stringp title) (not (string-empty-p title)))
         (plist-put chat :title title))
       (when (stringp desc)
         (plist-put prof :bio desc)
         (puthash cid prof (egaf-telegram-client-mock-profiles client)))
       (egaf-telegram-api--mock-handler client "get_chat_info" (list :chat_id cid))))
    ("create_invite_link"
     (list :invite_link (format "https://t.me/+egaf_inv_%d" (or (plist-get params :chat_id) 1))))
    ("add_chat_members"
     (egaf-telegram-api--mock-handler client "get_chat_info"
                                      (list :chat_id (plist-get params :chat_id))))
    ("create_forum_topic"
     (let* ((cid (plist-get params :chat_id))
            (name (or (plist-get params :name) "Topic"))
            (tid (cl-incf (egaf-telegram-client-mock-seq client)))
            (pair (assq cid (egaf-telegram-client-mock-topics client)))
            (tp (list :id tid :name name :is_general nil :is_closed nil :unread_count 0 :is_pinned nil)))
       (if pair
           (setcdr pair (append (cdr pair) (list tp)))
         (push (cons cid (list tp)) (egaf-telegram-client-mock-topics client)))
       (list :topic_id tid :name name)))
    ("toggle_block_sender"
     (let* ((cid (plist-get params :chat_id))
            (blk (egaf-telegram-api--json-bool (plist-get params :block)))
            (prof (or (gethash cid (egaf-telegram-client-mock-profiles client))
                      (list :bio "" :phone "" :members nil))))
       (plist-put prof :is_blocked blk)
       (puthash cid prof (egaf-telegram-client-mock-profiles client))
       (list :chat_id cid :is_blocked blk)))
    ("get_common_groups"
     (list :chats (list (car (egaf-telegram-client-mock-chats client)))))
    ("set_proxy"
     (list :mode (or (plist-get params :mode) "direct")
           :server (or (plist-get params :server) "127.0.0.1")
           :port (or (plist-get params :port) 7890)
           :latency_ms 24.5))
    ("ping_proxy"
     (list :mode (or (plist-get params :mode) "direct")
           :latency_ms 21.8))
    ("get_storage_stats"
     '(:files_size 154828800 :file_count 342 :database_size 18432000))
    ("optimize_storage"
     '(:freed_size 142606336 :files_size 12222464 :file_count 48 :database_size 18432000))
    ("get_active_sessions"
     (list :sessions
           (list '(:id "1" :is_current t :application_name "EGAF Emacs"
                       :application_version "0.1.5" :device_model "Workstation"
                       :platform "Desktop" :system_version "1.0"
                       :ip "127.0.0.1" :location "Local" :last_active_date 1798300800)
                 '(:id "2" :is_current nil :application_name "Telegram Mobile"
                       :application_version "11.5" :device_model "Mobile"
                       :platform "Mobile" :system_version "18.0"
                       :ip "192.0.2.10" :location "Remote" :last_active_date 1798299000))))
    ("terminate_session"
     (list :sessions
           (list '(:id "1" :is_current t :application_name "EGAF Emacs"
                       :application_version "0.1.5" :device_model "Workstation"
                       :platform "Desktop" :system_version "1.0"
                       :ip "127.0.0.1" :location "Local" :last_active_date 1798300800))))
    ("auth_logout"
     '(:auth_state "wait_qr" :auth_error "" :qr_link "" :qr_path ""))
    (_ '(:ok t))))

;;;; Keep-Alive Worker Management & O(1) Incremental Event Dispatch

(defun egaf-telegram-api--apply-chats-snapshot (app snap)
  "Apply worker chat list snapshot SNAP onto reactive APP state."
  (when (and app (egaf-live-p app) (consp snap))
    (let ((chats (mapcar #'egaf-telegram-api--sanitize-chat-entry
                         (plist-get snap :chats)))
          (folders (plist-get snap :folders))
          (main-u (plist-get snap :main_unread))
          (arch-t (plist-get snap :archived_total))
          (arch-u (plist-get snap :archived_unread))
          (cat-u  (plist-get snap :category_unreads))
          (active-cid (egaf-untracked (egaf-get app :active-chat-id))))
      (egaf-batch
        (when (plist-member snap :chats)
          (egaf-set app :chats chats)
          (when active-cid
            (when-let* ((fresh-act (cl-find active-cid chats
                                            :key (lambda (c) (plist-get c :id))
                                            :test #'eql)))
              (egaf-telegram-api--sync-active-chat-meta app fresh-act))))
        (when (plist-member snap :folders)
          (egaf-set app :folders folders)
          (egaf-set app :has-folders (not (null folders))))
        (when (numberp main-u)
          (egaf-set app :main-unread main-u))
        (when (numberp arch-t)
          (egaf-set app :archived-total arch-t))
        (when (numberp arch-u)
          (egaf-set app :archived-unread arch-u))
        (when (consp cat-u)
          (egaf-set app :category-unreads cat-u))
        (egaf-set app :loading nil))
      (when-let* ((cl (egaf-untracked (egaf-get app :client))))
        (egaf-telegram-api-schedule-ui-cache-save cl app))
      (run-hook-with-args 'egaf-telegram-state-change-hook app))))

(defun egaf-telegram-api--chat-matches-folder-p (chat folder-spec)
  "Return non-nil when normalized CHAT belongs to FOLDER-SPEC."
  (let* ((spec (or folder-spec "main"))
         (ord (string-to-number (or (plist-get chat :order) "0")))
         (arch (egaf-telegram-api--json-bool (plist-get chat :is_archived)))
         (kind (or (plist-get chat :kind) "private"))
         (unread (or (plist-get chat :unread_count) 0))
         (marked (egaf-telegram-api--json-bool (plist-get chat :is_marked_unread))))
    (cond
     ((equal spec "archive") arch)
     ((equal spec "unread") (and (not arch) (or (> unread 0) marked)))
     ((equal spec "personal") (and (not arch) (member kind '("private" "saved"))))
     ((equal spec "groups") (and (not arch) (member kind '("group" "supergroup"))))
     ((equal spec "channels") (and (not arch) (equal kind "channel")))
     ((equal spec "bots") (and (not arch) (equal kind "bot")))
     ((string-prefix-p "folder:" spec)
      (or (> ord 0)
          (memql (string-to-number (substring spec 7)) (plist-get chat :folders))))
     (t (and (not arch) (> ord 0))))))

(defun egaf-telegram-api--apply-chats-patch (app data)
  "Patch changed single-chat entries in DATA into APP `:chats' in O(N)."
  (when (and app (egaf-live-p app) (consp data))
    (let* ((patched (mapcar #'egaf-telegram-api--sanitize-chat-entry
                            (plist-get data :chats)))
           (main-u (plist-get data :main_unread))
           (arch-t (plist-get data :archived_total))
           (arch-u (plist-get data :archived_unread))
           (cat-u  (plist-get data :category_unreads))
           (cur-chats (egaf-untracked (egaf-get app :chats)))
           (active-cid (egaf-untracked (egaf-get app :active-chat-id)))
           (pht (make-hash-table :test #'eql))
           (order-changed nil)
           (changed nil)
           (fresh-active nil))

      (dolist (pc patched)
        (when-let* ((cid (plist-get pc :id)))
          (puthash cid (egaf-telegram-api--sanitize-chat-entry pc) pht)
          (when (and active-cid (eql cid active-cid))
            (setq fresh-active (gethash cid pht)))))
      (when (> (hash-table-count pht) 0)
        (let* ((cur-folder (or (egaf-untracked (egaf-get app :active-folder)) "main"))
               (seen (make-hash-table :test #'eql))
               (next-list nil))
          (dolist (old cur-chats)
            (let* ((cid (plist-get old :id))
                   (upd (gethash cid pht)))
              (puthash cid t seen)
              (if (not upd)
                  (push old next-list)
                (if (not (egaf-telegram-api--chat-matches-folder-p upd cur-folder))
                    (setq changed t order-changed t)
                  (unless (equal old upd)
                    (setq changed t)
                    (unless (and (equal (plist-get old :order) (plist-get upd :order))
                                 (eq (egaf-telegram-api--json-bool (plist-get old :is_pinned))
                                     (egaf-telegram-api--json-bool (plist-get upd :is_pinned))))
                      (setq order-changed t)))
                  (push upd next-list)))))
          (maphash
           (lambda (cid upd)
             (when (and (not (gethash cid seen))
                        (egaf-telegram-api--chat-matches-folder-p upd cur-folder))
               (setq changed t order-changed t)
               (push upd next-list)))
           pht)
          (setq next-list (nreverse next-list))
          (when order-changed
            (setq next-list (egaf-telegram-api--sort-chats next-list)))
          (egaf-batch
            (when changed
              (egaf-set app :chats next-list))
            (when fresh-active
              (egaf-telegram-api--sync-active-chat-meta app fresh-active))
            (when (numberp main-u) (egaf-set app :main-unread main-u))
            (when (numberp arch-t) (egaf-set app :archived-total arch-t))
            (when (numberp arch-u) (egaf-set app :archived-unread arch-u))
            (when (consp cat-u) (egaf-set app :category-unreads cat-u)))
          (when-let* ((cl (egaf-untracked (egaf-get app :client))))
            (egaf-telegram-api--sync-siblings
             cl app '(:chats :active-chat :has-active-chat :active-chat-can-send
                      :active-chat-kind :active-chat-muted :active-chat-username
                      :main-unread :archived-total :archived-unread :category-unreads)))
          (when (or changed (numberp main-u))
            (run-hook-with-args 'egaf-telegram-state-change-hook app)))))))

(defun egaf-telegram-api-ensure-gui-chat (client app)
  "Select initial conversation once at least one GUI view is attached to CLIENT."
  (when (and (egaf-telegram-client-p client)
             (egaf-live-p app)
             (eq (egaf-untracked (egaf-get app :auth-state)) 'ready)
             (or noninteractive
                 (eq egfx-default-backend 'mock)
                 (cl-some #'egaf-has-view-p (egaf-telegram-api--live-apps client))))
    (let ((chats (egaf-untracked (egaf-get app :chats)))
          (cur-cid (egaf-untracked (egaf-get app :active-chat-id)))
          (cur-tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0)))
      (when (and (consp chats)
                 (or (null cur-cid)
                     (not (egaf-telegram-client-bootstrapped-chat client))))
        (setf (egaf-telegram-client-bootstrapped-chat client) t)
        (let ((target-cid
               (if (and cur-cid
                        (cl-find cur-cid chats
                                 :key (lambda (c) (plist-get c :id))
                                 :test #'eql))
                   cur-cid
                 (plist-get (car chats) :id))))
          (when target-cid
            (egaf-telegram-api-select-chat
             client app target-cid (if (eql target-cid cur-cid) cur-tid 0))))))))

(defun egaf-telegram-api--apply-auth-snapshot (app snap)
  "Apply authentication snapshot SNAP onto APP."
  (when (and app (egaf-live-p app) (consp snap))
    (let* ((cl (egaf-untracked (egaf-get app :client)))
           (raw-st (or (plist-get snap :auth_state) "initializing"))
           (st-sym (intern (replace-regexp-in-string "_" "-" raw-st))))
      (egaf-batch
        (egaf-set app :auth-state st-sym)
        (egaf-set app :auth-error (or (plist-get snap :auth_error) ""))
        (egaf-set app :qr-link (or (plist-get snap :qr_link) ""))
        (egaf-set app :qr-path (or (plist-get snap :qr_path) ""))
        (egaf-set app :password-hint (or (plist-get snap :password_hint) ""))
        (when-let* ((conn (plist-get snap :connection_state)))
          (egaf-set app :connection-state (intern conn)))
        (when-let* ((me (plist-get snap :me)))
          (egaf-set app :me me))
        (when (plist-member snap :chats)
          (egaf-telegram-api--apply-chats-snapshot app snap))
        (egaf-set app :loading nil))
      (cond
       ((memq st-sym '(wait-qr wait-phone wait-code wait-password))
        (egaf-telegram-api-clear-ui-cache)
        (when cl (setf (egaf-telegram-client-bootstrapped-chat cl) nil))
        (egaf-batch
          (egaf-set app :chats nil)
          (egaf-set app :active-chat-id nil)
          (egaf-telegram-api--sync-active-chat-meta app nil)
          (egaf-set app :messages nil)))
       ((eq st-sym 'ready)
        (when cl
          (egaf-telegram-api-ensure-gui-chat cl app)
          (egaf-telegram-api-schedule-ui-cache-save cl app))))
      (when cl
        (egaf-telegram-api--sync-siblings cl app)))))

(defun egaf-telegram-api--patch-file-entry (fobj file-ht)
  "Return updated copy of file plist FOBJ if its `:file_id' is in FILE-HT."
  (if (not (consp fobj))
      nil
    (let* ((fid (plist-get fobj :file_id))
           (upd (and fid (gethash fid file-ht))))
      (if (not upd)
          nil
        (list :file_id fid
              :path (if (egaf-telegram-api--json-bool (plist-get upd :completed))
                        (or (plist-get upd :path) "")
                      "")
              :size (or (plist-get upd :size) (plist-get fobj :size) 0)
              :downloaded (or (plist-get upd :downloaded) 0)
              :downloading (egaf-telegram-api--json-bool (plist-get upd :downloading))
              :completed (egaf-telegram-api--json-bool (plist-get upd :completed)))))))

(defun egaf-telegram-api--patch-files-in-item (item file-ht)
  "Patch `:file' and `:thumb' records inside media ITEM plist from FILE-HT."
  (let ((nf (egaf-telegram-api--patch-file-entry (plist-get item :file) file-ht))
        (nt (egaf-telegram-api--patch-file-entry (plist-get item :thumb) file-ht)))
    (if (not (or nf nt))
        item
      (let ((icp (copy-sequence item)))
        (when nf (setq icp (plist-put icp :file nf)))
        (when nt (setq icp (plist-put icp :thumb nt)))
        icp))))

(defun egaf-telegram-api--patch-files-in-msg (msg file-ht)
  "Patch any downloaded/downloading file records in FILE-HT inside MSG."
  (let* ((cnt (plist-get msg :content))
         (new-f (egaf-telegram-api--patch-file-entry (plist-get cnt :file) file-ht))
         (new-t (egaf-telegram-api--patch-file-entry (plist-get cnt :thumb) file-ht))
         (lp (plist-get cnt :link_preview))
         (new-lpt (and (consp lp)
                       (egaf-telegram-api--patch-file-entry (plist-get lp :thumb) file-ht)))
         (items (plist-get cnt :items))
         (items-changed nil)
         (new-items
          (when items
            (mapcar (lambda (it)
                      (let ((pit (egaf-telegram-api--patch-files-in-item it file-ht)))
                        (unless (eq pit it) (setq items-changed t))
                        pit))
                    items)))
         (changed (or new-f new-t new-lpt items-changed)))
    (if (not changed)
        msg
      (let ((ncnt (copy-sequence cnt))
            (nmsg (copy-sequence msg)))
        (when new-f (setq ncnt (plist-put ncnt :file new-f)))
        (when new-t (setq ncnt (plist-put ncnt :thumb new-t)))
        (when new-lpt
          (let ((nlp (copy-sequence lp)))
            (setq nlp (plist-put nlp :thumb new-lpt))
            (setq ncnt (plist-put ncnt :link_preview nlp))))
        (when items-changed (setq ncnt (plist-put ncnt :items new-items)))
        (plist-put nmsg :content ncnt)))))

(defun egaf-telegram-api--apply-file-updates (client app flist)
  "Apply batch file progress/completion records FLIST to APP and active viewer."
  (when (and (egaf-live-p app) (consp flist))
    (let ((fht (make-hash-table :test #'eql))
          (new-paths nil))
      (dolist (fi flist)
        (when-let* ((fid (plist-get fi :file_id)))
          (puthash fid fi fht)
          (when (and (egaf-telegram-api--json-bool (plist-get fi :completed))
                     (stringp (plist-get fi :path))
                     (not (string-empty-p (plist-get fi :path))))
            (push (plist-get fi :path) new-paths))))
      (egaf-telegram-api-invalidate-file-cache new-paths)
      (when (hash-table-p (egaf-app-file-cache app))
        (dolist (p new-paths)
          (puthash p t (egaf-app-file-cache app))))
      (egaf-batch
        ;; 1. Patch conversation messages (preserving eq on untouched messages!)
        (when-let* ((cur (egaf-untracked (egaf-get app :messages))))
          (let* ((any-msg nil)
                 (patched-msgs
                  (mapcar (lambda (m)
                            (let ((pm (egaf-telegram-api--patch-files-in-msg m fht)))
                              (unless (eq pm m) (setq any-msg t))
                              pm))
                          cur)))
            (when any-msg
              (egaf-set app :messages patched-msgs))))
        ;; 2. Patch picker stickers, sticker set modal & GIFs if open
        (when-let* ((stks (egaf-untracked (egaf-get app :picker-stickers))))
          (egaf-set app :picker-stickers
                    (mapcar (lambda (s) (egaf-telegram-api--patch-files-in-item s fht)) stks)))
        (when-let* ((sdata (egaf-untracked (egaf-get app :sticker-set-data)))
                    (sstks (plist-get sdata :stickers)))
          (let ((cp (copy-sequence sdata)))
            (egaf-set app :sticker-set-data
                      (plist-put cp :stickers
                                 (mapcar (lambda (s)
                                           (egaf-telegram-api--patch-files-in-item s fht))
                                         sstks)))))
        (when-let* ((gifs (egaf-untracked (egaf-get app :picker-gifs))))
          (egaf-set app :picker-gifs
                    (mapcar (lambda (g) (egaf-telegram-api--patch-files-in-item g fht)) gifs)))
        ;; 3. Patch Fullscreen Media Gallery items & auto-start pending video!
        (when-let* ((mitems (egaf-untracked (egaf-get app :media-items))))
          (let* ((any-m nil)
                 (next-mi
                  (mapcar (lambda (entry)
                           (let* ((it (plist-get entry :item))
                                  (pit (egaf-telegram-api--patch-files-in-item it fht)))
                             (if (eq pit it)
                                 entry
                               (setq any-m t)
                               (let ((ecp (copy-sequence entry)))
                                 (plist-put ecp :item pit)))))
                         mitems)))
            (when any-m
              (egaf-set app :media-items next-mi)))))
      ;; Auto-start video/GIF playback the exact moment pending file completes!
      (when (egaf-untracked (egaf-get app :media-open))
        (let* ((pend-fid (egaf-telegram-client-video-pending-fid client))
               (upd (and pend-fid (gethash pend-fid fht))))
          (when (and upd
                     (egaf-telegram-api--json-bool (plist-get upd :completed))
                     (stringp (plist-get upd :path))
                     (not (string-empty-p (plist-get upd :path))))
            (setf (egaf-telegram-client-video-pending-fid client) nil)
            (let* ((mitems (egaf-untracked (egaf-get app :media-items)))
                   (midx (or (egaf-untracked (egaf-get app :media-idx)) 0))
                   (entry (and (< midx (length mitems)) (nth midx mitems)))
                   (kind (plist-get entry :kind)))
              (when (member kind '("video" "animation" "video_note"))
                (egaf-telegram-api-start-video
                 client app (plist-get upd :path)
                 :start 0.0
                 :loop (member kind '("animation" "video_note"))))))))
      ;; Auto-start pending voice/audio message playback the moment download completes!
      (let* ((v-fid (egaf-telegram-client-voice-pending-fid client))
             (v-upd (and v-fid (gethash v-fid fht))))
        (when (and v-upd
                   (egaf-telegram-api--json-bool (plist-get v-upd :completed))
                   (stringp (plist-get v-upd :path))
                   (not (string-empty-p (plist-get v-upd :path))))
          (let* ((v-msg (egaf-telegram-client-voice-pending-msg client))
                 (v-mid (and v-msg (plist-get v-msg :id)))
                 (live-m (or (and v-mid
                                  (cl-find v-mid (egaf-untracked (egaf-get app :messages))
                                           :key (lambda (m) (plist-get m :id))
                                           :test #'eql))
                             (and v-msg (egaf-telegram-api--patch-files-in-msg v-msg fht)))))
            (setf (egaf-telegram-client-voice-pending-fid client) nil
                  (egaf-telegram-client-voice-pending-msg client) nil)
            (when live-m
              (egaf-telegram-api-toggle-voice client app live-m)))))
      ;; Fulfill any queued "Save to ~/Downloads" file downloads!
      (let ((pend-tbl (egaf-telegram-client-file-save-pending client)))
        (when (and (hash-table-p pend-tbl) (> (hash-table-count pend-tbl) 0))
          (let ((done-fids nil))
            (maphash
             (lambda (fid pref-name)
               (let ((upd (gethash fid fht)))
                 (when (and upd
                            (egaf-telegram-api--json-bool (plist-get upd :completed))
                            (stringp (plist-get upd :path))
                            (not (string-empty-p (plist-get upd :path)))
                            (file-exists-p (plist-get upd :path)))
                   (push (cons fid (cons (plist-get upd :path) pref-name)) done-fids))))
             pend-tbl)
            (dolist (entry done-fids)
              (remhash (car entry) pend-tbl)
              (when-let* ((dst (egaf-telegram-api--copy-to-downloads
                                (cadr entry) (cddr entry))))
                (egaf-telegram-api-notify
                 app (format "Saved to %s" (abbreviate-file-name dst))
                 'success 2.4)))))))))

(defun egaf-telegram-api--patch-cached-chat (client cid transform-fn)
  "Update cached history entries for CID in CLIENT using TRANSFORM-FN."
  (let ((tbl (egaf-telegram-client-chat-cache client))
        (updates nil))
    (when (and cid (hash-table-p tbl))
      (maphash
       (lambda (k entry)
         (when (and (consp k) (eql (car k) cid) (consp entry))
           (let* ((old-msgs (plist-get entry :messages))
                  (new-msgs (funcall transform-fn old-msgs (cdr k))))
             (unless (eq new-msgs old-msgs)
               (let ((cp (copy-sequence entry)))
                 (push (cons k (plist-put cp :messages new-msgs)) updates))))))
       tbl)
      (dolist (u updates)
        (puthash (car u) (cdr u) tbl)))))

(defun egaf-telegram-api--on-worker-event (client payload)
  "Handle unsolicited NDJSON push PAYLOAD from TDLib worker on CLIENT."
  (let ((app (or (car (egaf-telegram-api--live-apps client))
                 (egaf-telegram-client-app client)))
        (ev (plist-get payload :event))
        (data (plist-get payload :data)))
    (when (and app (egaf-live-p app)
               (not (egaf-telegram-client-demo-p client)))
      (setf (egaf-telegram-client-app client) app)
      (pcase ev
        ("auth"
         (egaf-telegram-api--apply-auth-snapshot app data))
        ("connection"
         (when-let* ((st (plist-get data :state)))
           (egaf-set app :connection-state (intern st))
           (egaf-telegram-api--sync-siblings client app '(:connection-state))))
        ("chats_patched"
         (let ((q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
           (when (string-empty-p q)
             (let* ((meta (egaf-telegram-api--client-scroll-meta client))
                    (dt (- (float-time)
                           (float (or (plist-get meta :last-wheel-time) 0.0)))))
               (if (and (not noninteractive)
                        (not (eq egfx-default-backend 'mock))
                        (< dt 0.18))
                   (let* ((prev (plist-get meta :deferred-patch))
                          (merged-chats
                           (if prev
                               (let ((ht (make-hash-table :test #'eql))
                                     (acc nil))
                                 (dolist (c (append (plist-get prev :chats)
                                                    (plist-get data :chats)))
                                   (when-let* ((id (plist-get c :id)))
                                     (puthash id c ht)))
                                 (maphash (lambda (_k v) (push v acc)) ht)
                                 acc)
                             (plist-get data :chats)))
                          (merged (append (list :chats merged-chats) data)))
                     (plist-put meta :deferred-patch merged)
                     (unless (timerp (plist-get meta :timer))
                       (plist-put
                        meta :timer
                        (run-at-time
                         0.18 nil
                         (lambda ()
                           (plist-put meta :timer nil)
                           (when-let* ((pend (plist-get meta :deferred-patch)))
                             (plist-put meta :deferred-patch nil)
                             (when (and (egaf-live-p app)
                                        (string-empty-p
                                         (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
                               (egaf-telegram-api--apply-chats-patch app pend))))))))
                 (egaf-telegram-api--apply-chats-patch app data))))))
        ("chats_updated"
         (let ((cur-folder (or (egaf-untracked (egaf-get app :active-folder)) "main"))
               (ev-spec (or (plist-get data :list_spec) "main"))
               (q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
           (if (and (equal ev-spec cur-folder) (string-empty-p q))
               (progn
                 (egaf-telegram-api--apply-chats-snapshot app data)
                 (egaf-telegram-api-ensure-gui-chat client app)
                 (egaf-telegram-api--sync-siblings client app))
             (when (string-empty-p q)
               (egaf-telegram-api-load-chats client app cur-folder)))))
        ("new_message"
         (when-let* ((msg (plist-get data :message))
                     (cid (plist-get msg :chat_id)))
           (let ((active-cid (egaf-untracked (egaf-get app :active-chat-id)))
                 (active-tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
                 (in-slice (egaf-untracked (egaf-get app :viewing-history-slice)))
                 (mid (plist-get msg :id))
                 (mtid (or (plist-get msg :topic_id) 0)))
             (egaf-telegram-api--patch-cached-chat
              client cid
              (lambda (old-msgs tid)
                (if (and (or (= tid 0) (eql mtid tid))
                         (not (cl-find mid old-msgs
                                       :key (lambda (m) (plist-get m :id))
                                       :test #'eql)))
                    (append old-msgs (list msg))
                  old-msgs)))
             (when (and (eql cid active-cid)
                        (not in-slice)
                        (or (= active-tid 0)
                            (eql mtid active-tid)))
               (let* ((cur (egaf-untracked (egaf-get app :messages)))
                      (exists (cl-find mid cur :key (lambda (m) (plist-get m :id)) :test #'eql)))
                 (unless exists
                   (egaf-set app :messages (append cur (list msg)))
                   (egaf-telegram-api--sync-siblings client app '(:messages))
                   (unless (egaf-untracked (egaf-get app :scrolled-up))
                     (egaf-telegram-api-scroll-bottom app))
                   (when (and (egaf-untracked (egaf-get app :auto-read))
                              (cl-some #'egaf-has-view-p (egaf-telegram-api--live-apps client))
                              (not (egaf-untracked (egaf-get app :scrolled-up)))
                              (not (egaf-telegram-api--json-bool (plist-get msg :is_outgoing))))
                     (egaf-telegram-api-call
                      client "mark_read"
                      (list :chat_id cid :message_ids (vector mid)) nil)))))
             (unless (egaf-telegram-api--json-bool (plist-get msg :is_outgoing))
               (egaf-telegram-api--maybe-notify-incoming app msg)
               (run-hook-with-args 'egaf-telegram-new-message-hook msg)))))
        ("album_coalesced"
         (when-let* ((msg (plist-get data :message))
                     (cid (or (plist-get data :chat_id) (plist-get msg :chat_id))))
           (let ((mids (plist-get data :member_ids))
                 (old-id (plist-get data :old_id))
                 (in-slice (egaf-untracked (egaf-get app :viewing-history-slice))))
             (when (and old-id (> old-id 0))
               (puthash (cons cid old-id) msg (egaf-telegram-client-replaced-ids client)))
             (egaf-telegram-api--patch-cached-chat
              client cid
              (lambda (old-msgs _tid)
                (egaf-telegram-api--merge-album-into-list old-msgs msg mids old-id)))
             (when (and (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                        (not in-slice))
               (egaf-set app :messages
                         (egaf-telegram-api--merge-album-into-list
                          (egaf-untracked (egaf-get app :messages)) msg mids old-id))
               (egaf-telegram-api--sync-siblings client app '(:messages))))))
        ("message_replaced"
         (let ((cid (plist-get data :chat_id))
               (old-id (plist-get data :old_id))
               (msg (plist-get data :message)))
           (when msg
             (when (and cid old-id (> old-id 0))
               (when (> (hash-table-count (egaf-telegram-client-replaced-ids client)) 256)
                 (clrhash (egaf-telegram-client-replaced-ids client)))
               (puthash (cons cid old-id) msg (egaf-telegram-client-replaced-ids client)))
             (egaf-telegram-api--patch-cached-chat
              client cid
              (lambda (old-msgs _tid)
                (mapcar (lambda (m) (if (eql (plist-get m :id) old-id) msg m)) old-msgs))))
           (when (and msg (eql cid (egaf-untracked (egaf-get app :active-chat-id))))
             (let* ((cur (egaf-untracked (egaf-get app :messages)))
                    (mid (plist-get msg :id))
                    (has-new (cl-find mid cur :key (lambda (m) (plist-get m :id)) :test #'eql))
                    (next (if has-new
                              (cl-remove-if (lambda (m) (eql (plist-get m :id) old-id))
                                            (mapcar (lambda (m) (if (eql (plist-get m :id) mid) msg m)) cur))
                            (mapcar (lambda (m) (if (eql (plist-get m :id) old-id) msg m)) cur))))
               (egaf-set app :messages next)
               (egaf-telegram-api--sync-siblings client app '(:messages))))))
        ("message_send_failed"
         (let ((cid (plist-get data :chat_id))
               (old-id (plist-get data :old_id))
               (err (plist-get data :error))
               (msg (plist-get data :message)))
           (when msg
             (when (and cid old-id (> old-id 0))
               (puthash (cons cid old-id) msg (egaf-telegram-client-replaced-ids client)))
             (egaf-telegram-api--patch-cached-chat
              client cid
              (lambda (old-msgs _tid)
                (mapcar (lambda (m) (if (eql (plist-get m :id) old-id) msg m)) old-msgs)))
             (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
               (egaf-set app :messages
                         (mapcar (lambda (m)
                                   (if (or (eql (plist-get m :id) old-id)
                                           (eql (plist-get m :id) (plist-get msg :id)))
                                       msg
                                     m))
                                 (egaf-untracked (egaf-get app :messages))))
               (egaf-telegram-api--sync-siblings client app '(:messages))))
           (egaf-telegram-api-notify app (format "消息发送失败: %s" (or err "error")) 'danger 2.6)))
        ("message_updated"
         (when-let* ((msg (plist-get data :message))
                     (cid (plist-get msg :chat_id))
                     (mid (plist-get msg :id)))
           (egaf-telegram-api--patch-cached-chat
            client cid
            (lambda (old-msgs _tid)
              (mapcar (lambda (m) (if (eql (plist-get m :id) mid) msg m)) old-msgs)))
           (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
             (let ((cur (egaf-untracked (egaf-get app :messages))))
               (egaf-set app :messages
                         (mapcar (lambda (m)
                                   (if (eql (plist-get m :id) mid) msg m))
                                 cur))
               (egaf-telegram-api--sync-siblings client app '(:messages))))))
        ("messages_deleted"
         (let ((cid (plist-get data :chat_id))
               (mids (plist-get data :message_ids)))
           (let ((prune-fn
                  (lambda (old-msgs)
                    (let ((acc nil))
                      (dolist (m old-msgs (nreverse acc))
                        (if (memql (plist-get m :id) mids)
                            nil
                          (let* ((cnt (plist-get m :content))
                                 (items (and (equal (plist-get cnt :kind) "album")
                                             (plist-get cnt :items))))
                            (if (not items)
                                (push m acc)
                              (let ((kept (cl-remove-if
                                           (lambda (it) (memql (plist-get it :message_id) mids))
                                           items)))
                                (when (consp kept)
                                  (if (= (length kept) (length items))
                                      (push m acc)
                                    (let ((ncnt (copy-sequence cnt))
                                          (nmsg (copy-sequence m)))
                                      (plist-put ncnt :items kept)
                                      (plist-put nmsg :id (or (plist-get (car kept) :message_id)
                                                              (plist-get m :id)))
                                      (plist-put nmsg :content ncnt)
                                      (push nmsg acc)))))))))))))
             (egaf-telegram-api--patch-cached-chat
              client cid (lambda (old-msgs _tid) (funcall prune-fn old-msgs)))
             (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
               (egaf-set app :messages
                         (funcall prune-fn (egaf-untracked (egaf-get app :messages))))
               (egaf-telegram-api--sync-siblings client app '(:messages))))))
        ("chat_read_outbox"
         (let ((cid (plist-get data :chat_id))
               (max-id (or (plist-get data :last_read_outbox_message_id) 0)))
           (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
             (let ((cur (egaf-untracked (egaf-get app :messages)))
                   (any nil))
               (let ((next
                      (mapcar (lambda (m)
                                (if (and (egaf-telegram-api--json-bool (plist-get m :is_outgoing))
                                         (<= (or (plist-get m :id) 0) max-id)
                                         (not (equal (plist-get m :delivery) "read")))
                                    (let ((cp (copy-sequence m)))
                                      (setq any t)
                                      (plist-put cp :delivery "read")
                                      cp)
                                  m))
                              cur)))
                 (when any
                   (egaf-set app :messages next)
                   (egaf-telegram-api--sync-siblings client app '(:messages))))))))
        ("chat_synced"
         (let* ((cid (plist-get data :chat_id))
                (tid (or (plist-get data :topic_id) 0))
                (msgs (plist-get data :messages))
                (has-older (egaf-telegram-api--json-bool (plist-get data :has_older)))
                (pinned (plist-get data :pinned_message))
                (topics (plist-get data :topics))
                (active-p (and (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                               (= tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))))
                (in-slice (and active-p (egaf-untracked (egaf-get app :viewing-history-slice))))
                (cur-msgs (if (and active-p (not in-slice))
                              (egaf-untracked (egaf-get app :messages))
                            (plist-get (gethash (cons cid tid)
                                                (egaf-telegram-client-chat-cache client))
                                       :messages)))
                (merged-msgs
                 (if (and (consp cur-msgs) (consp msgs))
                     (let ((min-sync-id (plist-get (car msgs) :id))
                           (older-prefix nil))
                       (when (integerp min-sync-id)
                         (dolist (om cur-msgs)
                           (when (< (or (plist-get om :id) 0) min-sync-id)
                             (push om older-prefix))))
                       (if older-prefix
                           (nconc (nreverse older-prefix) msgs)
                         msgs))
                   (or msgs cur-msgs))))
           (when cid
             (egaf-telegram-api--put-chat-cache
              client (cons cid tid)
              (list :messages merged-msgs
                    :has-older (or has-older (> (length merged-msgs) (length msgs)))
                    :pinned-message pinned
                    :topics topics)))
           (when active-p
             (if in-slice
                 (egaf-batch
                   (egaf-set app :pinned-message pinned)
                   (egaf-set app :topics topics))
               (let ((prev-len (length cur-msgs))
                     (is-up (egaf-untracked (egaf-get app :scrolled-up))))
                 (when (and is-up (> (length merged-msgs) prev-len))
                   (egaf-preserve-scroll-anchor app 'tg-msg-scroll))
                 (egaf-batch
                   (when merged-msgs (egaf-set app :messages merged-msgs))
                   (egaf-set app :has-older
                             (or has-older (> (length merged-msgs) (length msgs))))
                   (egaf-set app :pinned-message pinned)
                   (egaf-set app :topics topics))
                 (egaf-telegram-api--sync-siblings
                  client app '(:messages :has-older :pinned-message :topics))
                 (when (and (not is-up) (> (length merged-msgs) prev-len))
                   (egaf-telegram-api-scroll-bottom app))
                 (egaf-telegram-api-schedule-ui-cache-save client app))))))
        ("files_batch_updated"
         (dolist (target (egaf-telegram-api--live-apps client))
           (egaf-telegram-api--apply-file-updates client target (plist-get data :files))))
        ("file_updated"
         (dolist (target (egaf-telegram-api--live-apps client))
           (egaf-telegram-api--apply-file-updates client target (list data))))))))

(defun egaf-telegram-api--ensure-worker (client)
  "Ensure `egaf-worker' exists on CLIENT."
  (or (egaf-telegram-client-worker client)
      (let ((w (egaf-worker-create
                :name "egaf-telegram-tdlib"
                :timeout 20.0
                :command
                (lambda ()
                  (let ((py (egaf-telegram-api--python-executable))
                        (script (egaf-telegram-api--worker-script))
                        (st-dir (egaf-telegram-api-local-dir))
                        (tdlib (and (boundp 'egaf-telegram-tdjson-library)
                                    egaf-telegram-tdjson-library)))
                    (unless (and py script)
                      (error "Python3 or tdlib-worker.py not found"))
                    (append (list py script "--state-dir" st-dir)
                            (when (and (stringp tdlib) (not (string-empty-p tdlib)))
                              (list "--tdjson-lib" (expand-file-name tdlib))))))
                :mock-handler
                (lambda (op params)
                  (egaf-telegram-api--mock-handler client op params))
                :on-event
                (lambda (msg)
                  (egaf-telegram-api--on-worker-event client msg)))))
        (setf (egaf-telegram-client-worker client) w)
        w)))

(defun egaf-telegram-api-call (client op params callback)
  "Invoke RPC OP with PARAMS plist on CLIENT; run CALLBACK `(OK DATA ERR)'."
  (if (or (egaf-telegram-client-mock-p client)
          (egaf-telegram-client-demo-p client)
          noninteractive
          (eq egfx-default-backend 'mock))
      (let ((data (egaf-telegram-api--mock-handler client op params)))
        (when (functionp callback)
          (funcall callback t data nil)))
    (let ((w (egaf-telegram-api--ensure-worker client)))
      (egaf-worker-call
       w op params
       (lambda (res)
         (when (functionp callback)
           (if (plist-get res :ok)
               (funcall callback t (plist-get res :data) nil)
             (funcall callback nil nil (or (plist-get res :error) "TDLib request failed")))))))))

(defun egaf-telegram-api-stop (client)
  "Terminate TDLib worker, video streamer, and `mpv' voice player on CLIENT."
  (when (egaf-telegram-client-p client)
    (setf (egaf-telegram-client-bootstrapped-worker client) nil
          (egaf-telegram-client-bootstrapped-chat client) nil)
    (dolist (tm-slot (list (egaf-telegram-client-ui-cache-timer client)
                           (egaf-telegram-client-settings-timer client)
                           (egaf-telegram-client-search-timer client)
                           (egaf-telegram-client-comp-timer client)
                           (egaf-telegram-client-scroll-watch-timer client)
                           (egaf-telegram-client-draft-timer client)
                           (egaf-telegram-client-dnd-timer client)
                           (egaf-telegram-client-record-timer client)))
      (when (timerp tm-slot)
        (ignore-errors (cancel-timer tm-slot))))
    (setf (egaf-telegram-client-ui-cache-timer client) nil
          (egaf-telegram-client-settings-timer client) nil
          (egaf-telegram-client-search-timer client) nil
          (egaf-telegram-client-comp-timer client) nil
          (egaf-telegram-client-scroll-watch-timer client) nil
          (egaf-telegram-client-draft-timer client) nil
          (egaf-telegram-client-dnd-timer client) nil
          (egaf-telegram-client-record-timer client) nil)
    (when-let* ((app (egaf-telegram-client-app client)))
      (egaf-telegram-api--write-settings-sync app)
      (egaf-telegram-api-save-ui-cache app t))
    (when-let* ((smeta (gethash client egaf-telegram-api--scroll-meta))
                (stm (plist-get smeta :timer)))
      (when (timerp stm)
        (ignore-errors (cancel-timer stm)))
      (plist-put smeta :timer nil))
    (setf (egaf-telegram-client-dnd-queue client) nil)
    (when (process-live-p (egaf-telegram-client-record-proc client))
      (ignore-errors (delete-process (egaf-telegram-client-record-proc client))))
    (setf (egaf-telegram-client-record-proc client) nil)
    (egaf-telegram-api-stop-voice client)
    (egaf-telegram-api-stop-video client nil t)
    (when-let* ((w (egaf-telegram-client-worker client)))
      (egaf-worker-stop w)
      (setf (egaf-telegram-client-worker client) nil))))

;;;; Scroll Watcher (Visibility-Gated + Floating `↓` FAB State)

(defun egaf-telegram-api-scroll-bottom (app)
  "Scroll message timeline of APP to the latest bottom message after layout."
  (when (and app (egaf-has-view-p app))
    (egaf-batch
      (egaf-set app :scrolled-up nil)
      (egaf-set app :msg-win-range nil))
    (egaf-next-tick
     (lambda ()
       (when (egaf-live-p app)
         (when (fboundp 'egaf-telegram-ui--harvest-heights)
           (egaf-telegram-ui--harvest-heights app))
         (egaf-scroll-to app 'tg-msg-scroll 1e9 nil))))
    (unless (or noninteractive (eq egfx-default-backend 'mock))
      (run-at-time
       0.03 nil
       (lambda ()
         (when (egaf-live-p app)
           (when (fboundp 'egaf-telegram-ui--harvest-heights)
             (egaf-telegram-ui--harvest-heights app))
           (egaf-scroll-to app 'tg-msg-scroll 1e9 nil)))))))

(defun egaf-telegram-api-on-timeline-scroll (client app sy)
  "O(1) event-driven timeline scroll handler: FAB state, window slide & pagination."
  (when (and client (egaf-live-p app))
    (let* ((f-sy (float (or sy 0.0)))
           (meta (egaf-telegram-api--client-scroll-meta client))
           (prev-sy (float (or (egaf-telegram-client-last-scroll-y client) f-sy)))
           (metrics (egaf-scroll-metrics app 'tg-msg-scroll))
           (max-sy (float (or (plist-get metrics :max-scroll-y) 0.0)))
           (is-up (> (- max-sy f-sy) 220.0)))
      (plist-put meta :last-wheel-time (float-time))
      (setf (egaf-telegram-client-last-scroll-y client) f-sy)
      (unless (eq is-up (egaf-untracked (egaf-get app :scrolled-up)))
        (egaf-set app :scrolled-up is-up))
      (when (fboundp 'egaf-telegram-ui--check-timeline-window)
        (egaf-telegram-ui--check-timeline-window app f-sy))
      (when (and (< f-sy prev-sy)
                 (<= f-sy 480.0)
                 (> max-sy 1.0)
                 (egaf-untracked (egaf-get app :has-older))
                 (not (plist-get meta :loading-older))
                 (not (egaf-untracked (egaf-get app :older-loading))))
        (egaf-telegram-api-load-older client app t)))))

(defun egaf-telegram-api-on-chat-list-scroll (client app sy)
  "Trigger `load_more_chats' pagination when scrolling near chat-list bottom."
  (when (and (egaf-telegram-client-p client)
             (egaf-live-p app)
             (not (egaf-telegram-client-loading-more-chats client))
             (string-empty-p (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
    (when-let* ((metrics (egaf-scroll-metrics app 'tg-chat-scroll)))
      (let* ((max-sy (float (or (plist-get metrics :max-scroll-y) 0.0)))
             (f-sy (float (or sy 0.0)))
             (cur-n (length (egaf-untracked (egaf-get app :chats)))))
        (when (and (> max-sy 120.0)
                   (>= cur-n 40)
                   (< cur-n 160)
                   (<= (- max-sy f-sy) 200.0))
          (setf (egaf-telegram-client-loading-more-chats client) t)
          (let ((spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
            (egaf-telegram-api-call
             client "load_more_chats"
             (list :list_spec spec :limit (min 160 (+ cur-n 50)))
             (lambda (ok data _e)
               (setf (egaf-telegram-client-loading-more-chats client) nil)
               (when (and ok (egaf-live-p app)
                          (equal spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
                 (egaf-telegram-api--apply-chats-snapshot app data)
                 (egaf-telegram-api--sync-siblings client app))))))))))

;;;; Bootstrap, Chats, Search, Contacts, Calls & Groups

(defun egaf-telegram-api-bootstrap (client app)
  "Initialize TDLib worker (or mock fixture state) for APP."
  (setf (egaf-telegram-client-app client) app
        (egaf-telegram-client-bootstrapped-worker client) t)
  (egaf-telegram-api-call
   client "bootstrap"
   (list :list_spec (or (egaf-untracked (egaf-get app :active-folder)) "main")
         :proxy_mode (or (egaf-untracked (egaf-get app :proxy-mode)) "direct")
         :proxy_server (or (egaf-untracked (egaf-get app :proxy-server)) "127.0.0.1")
         :proxy_port (or (egaf-untracked (egaf-get app :proxy-port)) 7890)
         :proxy_username (or (egaf-untracked (egaf-get app :proxy-username)) "")
         :proxy_password (or (egaf-untracked (egaf-get app :proxy-password)) "")
         :proxy_secret (or (egaf-untracked (egaf-get app :proxy-secret)) ""))
   (lambda (ok data err)
     (when (egaf-live-p app)
       (if ok
           (egaf-telegram-api--apply-auth-snapshot app data)
         (egaf-batch
           (egaf-set app :loading nil)
           (egaf-set app :auth-state 'missing-tdlib)
           (egaf-set app :auth-error (or err "TDLib worker failed to start"))))))))

(defun egaf-telegram-api-enter-demo (client app)
  "Switch APP into interactive Demo Workspace preview without modifying TDLib."
  (when-let* ((w (egaf-telegram-client-worker client)))
    (setf (egaf-telegram-client-worker client) nil)
    (if (or noninteractive (eq egfx-default-backend 'mock))
        (egaf-worker-stop w)
      (run-at-time 0 nil (lambda () (ignore-errors (egaf-worker-stop w))))))
  (clrhash (egaf-telegram-client-chat-cache client))
  (setf (egaf-telegram-client-demo-p client) t
        (egaf-telegram-client-bootstrapped-chat client) nil)
  (egaf-batch
    (egaf-set app :demo-mode t)
    (egaf-set app :connection-state 'ready)
    (egaf-set app :active-chat-id nil))
  (egaf-telegram-api-bootstrap client app)
  (egaf-telegram-api--sync-siblings client app)
  (egaf-telegram-api-notify app "已进入演示工作区（可在设置中切回真实 TDLib 会话）" 'info 2.6))

(defun egaf-telegram-api-exit-demo (client app)
  "Exit Demo Workspace back to live TDLib authentication."
  (clrhash (egaf-telegram-client-chat-cache client))
  (setf (egaf-telegram-client-demo-p client) nil
        (egaf-telegram-client-bootstrapped-chat client) nil)
  (egaf-batch
    (egaf-set app :demo-mode nil)
    (egaf-set app :active-chat-id nil)
    (egaf-telegram-api--sync-active-chat-meta app nil)
    (egaf-set app :messages nil)
    (egaf-set app :settings-modal-open nil)
    (egaf-set app :tab 'chats))
  (egaf-telegram-api-bootstrap client app)
  (egaf-telegram-api--sync-siblings client app))

(defun egaf-telegram-api-load-chats (client app &optional folder-spec)
  "Load chat list for FOLDER-SPEC (`main', `unread', `archive', `folder:N')."
  (let ((spec (or folder-spec (egaf-untracked (egaf-get app :active-folder)) "main")))
    (egaf-batch
      (egaf-set app :active-folder spec)
      (egaf-set app :chat-search ""))
    (egaf-telegram-api-call
     client "get_chats" (list :list_spec spec)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-telegram-api--apply-chats-snapshot app data))))))

(defun egaf-telegram-api-next-unread-chat (client app)
  "Jump directly to the next conversation with unread messages (`u')."
  (let* ((chats (egaf-untracked (egaf-get app :chats)))
         (cur-id (egaf-untracked (egaf-get app :active-chat-id)))
         (unreads (cl-remove-if-not
                   (lambda (c)
                     (or (> (or (plist-get c :unread_count) 0) 0)
                         (egaf-telegram-api--json-bool (plist-get c :is_marked_unread))))
                   chats)))
    (if (null unreads)
        (egaf-telegram-api-notify app "All conversations are read" 'info 1.5)
      (let* ((pos (cl-position cur-id unreads :test #'eql
                               :key (lambda (c) (plist-get c :id))))
             (target (if pos
                         (nth (mod (1+ pos) (length unreads)) unreads)
                       (car unreads))))
        (when target
          (egaf-telegram-api-select-chat client app (plist-get target :id)))))))

(defun egaf-telegram-api-search-chats (client app query)
  "Search chats locally & globally (including global message hits) for QUERY."
  (let ((q (string-trim (or query ""))))
    (egaf-set app :chat-search query)
    (when (timerp (egaf-telegram-client-search-timer client))
      (ignore-errors (cancel-timer (egaf-telegram-client-search-timer client)))
      (setf (egaf-telegram-client-search-timer client) nil))
    (if (string-empty-p q)
        (progn
          (egaf-set app :global-msg-hits nil)
          (egaf-telegram-api-load-chats client app))
      (let ((run-search
             (lambda ()
               (setf (egaf-telegram-client-search-timer client) nil)
               (when (and (egaf-live-p app)
                          (equal q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
                 (egaf-telegram-api-call
                  client "search_chats" (list :query q)
                  (lambda (ok data _err)
                    (when (and ok (egaf-live-p app)
                               (equal q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
                      (egaf-set app :chats (plist-get data :chats)))))
                 (egaf-telegram-api-call
                  client "search_global_messages" (list :query q :limit 25)
                  (lambda (ok data _err)
                    (when (and ok (egaf-live-p app)
                               (equal q (string-trim (or (egaf-untracked (egaf-get app :chat-search)) ""))))
                      (egaf-set app :global-msg-hits (plist-get data :messages)))))))))
        (if (or noninteractive
                (eq egfx-default-backend 'mock))
            (funcall run-search)
          (setf (egaf-telegram-client-search-timer client)
                (run-at-time 0.12 nil run-search)))))))

(defun egaf-telegram-api-load-contacts (client app)
  "Open centered Contacts floating modal and fetch TDLib contacts."
  (egaf-batch
    (egaf-set app :nav-drawer-open nil)
    (egaf-set app :contact-search "")
    (egaf-set app :contacts-modal-open t))
  (egaf-telegram-api-call
   client "get_contacts" nil
   (lambda (ok data _err)
     (when (and ok (egaf-live-p app))
       (egaf-set app :contacts (plist-get data :contacts))))))

(defun egaf-telegram-api-open-user-chat (client app user-id)
  "Create or open 1:1 private chat with USER-ID and select it immediately."
  (when (and (integerp user-id) (> user-id 0))
    (egaf-telegram-api-call
     client "open_private_chat" (list :user_id user-id)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "无法打开私聊") 'danger)
           (when-let* ((ch (plist-get data :chat))
                       (cid (plist-get ch :id)))
             (egaf-batch
               (egaf-set app :contacts-modal-open nil)
               (egaf-set app :calls-modal-open nil)
               (egaf-set app :sidebar-view 'chats))
             (egaf-telegram-api-select-chat client app cid))))))))

(defun egaf-telegram-api-load-calls (client app)
  "Open centered Calls floating modal and fetch TDLib call history."
  (egaf-batch
    (egaf-set app :nav-drawer-open nil)
    (egaf-set app :calls-modal-open t))
  (egaf-telegram-api-call
   client "get_calls" nil
   (lambda (ok data _err)
     (when (and ok (egaf-live-p app))
       (egaf-set app :calls (plist-get data :calls))))))

(defun egaf-telegram-api-open-my-profile (client app)
  "Open My Profile viewer & editor modal and hydrate bio from TDLib."
  (let ((me (egaf-untracked (egaf-get app :me))))
    (egaf-batch
      (egaf-set app :nav-drawer-open nil)
      (egaf-set app :my-first-name (or (plist-get me :name) ""))
      (egaf-set app :my-last-name "")
      (egaf-set app :profile-modal-open t))
    (egaf-telegram-api-call
     client "get_my_profile" nil
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-batch
           (egaf-set app :my-first-name (or (plist-get data :first_name) ""))
           (egaf-set app :my-last-name (or (plist-get data :last_name) ""))
           (egaf-set app :my-bio (or (plist-get data :bio) ""))))))))

(defun egaf-telegram-api-save-my-profile (client app)
  "Save edited First Name, Last Name, and Bio to Telegram via TDLib."
  (let ((fn (string-trim (or (egaf-untracked (egaf-get app :my-first-name)) "")))
        (ln (string-trim (or (egaf-untracked (egaf-get app :my-last-name)) "")))
        (bio (string-trim (or (egaf-untracked (egaf-get app :my-bio)) ""))))
    (egaf-telegram-api-call
     client "update_my_profile"
     (list :first_name fn :last_name ln :bio bio)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "更新个人资料失败") 'danger)
           (when-let* ((me (plist-get data :me)))
             (egaf-set app :me me))
           (egaf-set app :profile-modal-open nil)
           (egaf-telegram-api-notify app "个人资料已更新" 'success 1.8)))))))

(defun egaf-telegram-api-create-group-or-channel (client app)
  "Create a new Telegram Group or Channel from modal inputs and open it."
  (let ((kind (egaf-untracked (egaf-get app :create-chat-kind)))
        (title (string-trim (or (egaf-untracked (egaf-get app :create-chat-title)) "")))
        (desc (string-trim (or (egaf-untracked (egaf-get app :create-chat-desc)) "")))
        (is-forum (egaf-untracked (egaf-get app :create-chat-is-forum)))
        (uids (egaf-untracked (egaf-get app :create-chat-member-ids))))
    (if (string-empty-p title)
        (egaf-telegram-api-notify app "Enter a group or channel name" 'warning 1.6)
      (egaf-telegram-api-call
       client (if (eq kind 'channel) "create_channel" "create_group")
       (list :title title :description desc
             :is_forum (if is-forum t :false)
             :user_ids (vconcat uids))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to create chat") 'danger)
             (egaf-batch
               (egaf-set app :create-chat-kind nil)
               (egaf-set app :create-chat-title "")
               (egaf-set app :create-chat-desc "")
               (egaf-set app :create-chat-is-forum nil)
               (egaf-set app :create-chat-member-ids nil))
             (egaf-telegram-api-load-chats client app "main")
             (when-let* ((ch (plist-get data :chat))
                         (cid (plist-get ch :id)))
               (egaf-telegram-api-select-chat client app cid))
             (egaf-telegram-api-notify
              app (if (eq kind 'channel) "Channel created" "Group created")
              'success 1.8))))))))

(defun egaf-telegram-api-join-chat (client app &optional target-str)
  "Join public group/channel `@username' or `https://t.me/+...' invite link."
  (let ((tgt (string-trim (or target-str (egaf-untracked (egaf-get app :join-target)) ""))))
    (if (string-empty-p tgt)
        (egaf-telegram-api-notify app "Enter an invite link or @username" 'warning 1.6)
      (egaf-telegram-api-call
       client "join_chat" (list :target tgt)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Unable to join chat") 'danger)
             (egaf-batch
               (egaf-set app :join-modal-open nil)
               (egaf-set app :join-target ""))
             (egaf-telegram-api-load-chats client app "main")
             (when-let* ((ch (plist-get data :chat))
                         (cid (plist-get ch :id)))
               (egaf-telegram-api-select-chat client app cid))
             (egaf-telegram-api-notify app "Joined conversation" 'success 1.6))))))))

(defun egaf-telegram-api--sort-chats (chats)
  "Return copy of CHATS sorted with pinned chats first, then by order/date."
  (sort (copy-sequence chats)
        (lambda (a b)
          (let ((pa (egaf-telegram-api--json-bool (plist-get a :is_pinned)))
                (pb (egaf-telegram-api--json-bool (plist-get b :is_pinned))))
            (if (not (eq pa pb))
                pa
              (let ((oa (string-to-number (or (plist-get a :order) "0")))
                    (ob (string-to-number (or (plist-get b :order) "0"))))
                (if (/= oa ob)
                    (> oa ob)
                  (> (or (plist-get a :last_date) 0)
                     (or (plist-get b :last_date) 0)))))))))

(defun egaf-telegram-api--find-chat (app chat-id)
  "Find chat plist for CHAT-ID in APP `:chats' or `:active-chat'."
  (or (cl-find chat-id (egaf-untracked (egaf-get app :chats))
               :key (lambda (c) (plist-get c :id)) :test #'eql)
      (let ((act (egaf-untracked (egaf-get app :active-chat))))
        (and act (eql (plist-get act :id) chat-id) act))))

(defun egaf-telegram-api-toggle-pin-chat (client app &optional chat-id)
  "Pin or unpin conversation CHAT-ID (or active chat) in current folder."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (chat (and cid (egaf-telegram-api--find-chat app cid)))
         (raw-spec (or (egaf-untracked (egaf-get app :active-folder)) "main"))
         (pin-spec (if (or (equal raw-spec "archive")
                           (string-prefix-p "folder:" raw-spec))
                       raw-spec
                     "main")))
    (if (null chat)
        (egaf-telegram-api-notify app "No conversation selected" 'warning 1.5)
      (let* ((was-pinned (egaf-telegram-api--json-bool (plist-get chat :is_pinned)))
             (next-pinned (not was-pinned))
             (prev-chats (egaf-untracked (egaf-get app :chats)))
             (opt-chats
              (egaf-telegram-api--sort-chats
               (mapcar (lambda (c)
                         (if (eql (plist-get c :id) cid)
                             (let ((cp (copy-sequence c)))
                               (plist-put cp :is_pinned next-pinned)
                               cp)
                           c))
                       prev-chats))))
        (egaf-batch
          (egaf-set app :chats opt-chats)
          (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
            (let ((cp (copy-sequence chat)))
              (plist-put cp :is_pinned next-pinned)
              (egaf-telegram-api--sync-active-chat-meta app cp))))
        (egaf-telegram-api-call
         client "toggle_pin_chat"
         (list :chat_id cid
               :is_pinned (if next-pinned t :false)
               :list_spec pin-spec)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (progn
                   (egaf-batch
                     (egaf-set app :chats prev-chats)
                     (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                       (egaf-telegram-api--sync-active-chat-meta app chat)))
                   (egaf-telegram-api-notify app (or err "Unable to pin chat") 'danger 2.2))
               (if (equal raw-spec pin-spec)
                   (egaf-telegram-api--apply-chats-snapshot app data)
                 (egaf-telegram-api-load-chats client app raw-spec))
               (egaf-telegram-api-notify
                app (if next-pinned "Pinned chat to top" "Unpinned chat")
                'success 1.5)))))))))

(defun egaf-telegram-api-toggle-mute-chat (client app &optional chat-id)
  "Mute or unmute notifications for CHAT-ID (defaults to active chat)."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (chat (and cid (egaf-telegram-api--find-chat app cid)))
         (spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (if (null chat)
        (egaf-telegram-api-notify app "No conversation selected" 'warning 1.5)
      (let* ((was-muted (egaf-telegram-api--json-bool (plist-get chat :is_muted)))
             (next-muted (not was-muted))
             (prev-chats (egaf-untracked (egaf-get app :chats))))
        (egaf-batch
          (egaf-set app :chats
                    (mapcar (lambda (c)
                              (if (eql (plist-get c :id) cid)
                                  (let ((cp (copy-sequence c)))
                                    (plist-put cp :is_muted next-muted)
                                    cp)
                                c))
                            prev-chats))
          (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
            (let ((cp (copy-sequence chat)))
              (plist-put cp :is_muted next-muted)
              (egaf-telegram-api--sync-active-chat-meta app cp))))
        (egaf-telegram-api-call
         client "toggle_mute_chat"
         (list :chat_id cid :mute (if next-muted t :false) :list_spec spec)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (progn
                   (egaf-batch
                     (egaf-set app :chats prev-chats)
                     (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                       (egaf-telegram-api--sync-active-chat-meta app chat)))
                   (egaf-telegram-api-notify app (or err "Failed to update mute setting") 'danger))
               (when (plist-member data :chats)
                 (egaf-telegram-api--apply-chats-snapshot app data))
               (egaf-telegram-api-notify
                app (if next-muted "Notifications muted" "Notifications unmuted")
                'info 1.5)))))))))

(defun egaf-telegram-api-toggle-archive-chat (client app &optional chat-id)
  "Archive or unarchive CHAT-ID (defaults to active chat)."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (chat (and cid (egaf-telegram-api--find-chat app cid)))
         (spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (cond
     ((null chat)
      (egaf-telegram-api-notify app "No conversation selected" 'warning 1.5))
     ((egaf-telegram-api--json-bool (plist-get chat :is_saved))
      (egaf-telegram-api-notify app "Saved Messages cannot be archived" 'warning 1.6))
     (t
      (let* ((was-arch (egaf-telegram-api--json-bool (plist-get chat :is_archived)))
             (next-arch (not was-arch)))
        (egaf-telegram-api-call
         client "toggle_archive_chat"
         (list :chat_id cid :archive (if next-arch t :false) :list_spec spec)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (egaf-telegram-api-notify app (or err "Archive action failed") 'danger)
               (egaf-telegram-api--apply-chats-snapshot app data)
               (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                 (let ((cp (copy-sequence chat)))
                   (plist-put cp :is_archived next-arch)
                   (plist-put cp :is_pinned nil)
                   (egaf-batch
                     (egaf-telegram-api--sync-active-chat-meta app cp))))
               (egaf-telegram-api-notify
                app (if next-arch "Moved chat to Archived" "Unarchived chat")
                'info 1.6))))))))))

(defun egaf-telegram-api-mark-chat-read (client app &optional chat-id)
  "Mark all messages in CHAT-ID (defaults to active chat) as read."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (when cid
      (egaf-set app :chats
                (mapcar (lambda (c)
                          (if (eql (plist-get c :id) cid)
                              (let ((cp (copy-sequence c)))
                                (plist-put cp :unread_count 0)
                                (plist-put cp :is_marked_unread nil)
                                (plist-put cp :unread_mentions 0)
                                (plist-put cp :unread_reactions 0)
                                cp)
                            c))
                        (egaf-untracked (egaf-get app :chats))))
      (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
        (egaf-set app :last-read-inbox-id 0))
      (egaf-telegram-api-call
       client "mark_read" (list :chat_id cid :list_spec spec)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to mark read") 'danger)
             (when (plist-member data :chats)
               (egaf-telegram-api--apply-chats-snapshot app data))
             (egaf-telegram-api-notify app "Marked conversation as read" 'success 1.5))))))))

(defun egaf-telegram-api-toggle-unread-chat (client app &optional chat-id)
  "Toggle unread badge on CHAT-ID (marks read when unread, else marks unread)."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (chat (and cid (egaf-telegram-api--find-chat app cid)))
         (spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (when chat
      (if (or (> (or (plist-get chat :unread_count) 0) 0)
              (egaf-telegram-api--json-bool (plist-get chat :is_marked_unread)))
          (egaf-telegram-api-mark-chat-read client app cid)
        (egaf-set app :chats
                  (mapcar (lambda (c)
                            (if (eql (plist-get c :id) cid)
                                (let ((cp (copy-sequence c)))
                                  (plist-put cp :is_marked_unread t)
                                  cp)
                              c))
                          (egaf-untracked (egaf-get app :chats))))
        (egaf-telegram-api-call
         client "toggle_chat_unread"
         (list :chat_id cid :is_marked_unread t :list_spec spec)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (egaf-telegram-api-notify app (or err "Failed to mark unread") 'danger)
               (when (plist-member data :chats)
                 (egaf-telegram-api--apply-chats-snapshot app data))
               (egaf-telegram-api-notify app "Marked conversation as unread" 'info 1.5)))))))))

(defun egaf-telegram-api--after-chat-removed (client app chat-id &optional snap)
  "Remove CHAT-ID from caches and clear or advance `:active-chat-id'."
  (let ((keys nil))
    (maphash (lambda (k _v)
               (when (eql (car-safe k) chat-id)
                 (push k keys)))
             (egaf-telegram-client-chat-cache client))
    (dolist (k keys)
      (remhash k (egaf-telegram-client-chat-cache client))))
  (if (and (consp snap) (plist-member snap :chats))
      (egaf-telegram-api--apply-chats-snapshot app snap)
    (egaf-set app :chats
              (cl-remove-if (lambda (c) (eql (plist-get c :id) chat-id))
                            (egaf-untracked (egaf-get app :chats)))))
  (when (eql chat-id (egaf-untracked (egaf-get app :active-chat-id)))
    (let ((rem (egaf-untracked (egaf-get app :chats))))
      (if (consp rem)
          (egaf-telegram-api-select-chat client app (plist-get (car rem) :id))
        (egaf-batch
          (egaf-set app :active-chat-id nil)
          (egaf-telegram-api--sync-active-chat-meta app nil)
          (egaf-set app :messages nil)
          (egaf-set app :pinned-message nil)
          (egaf-set app :topics nil)
          (egaf-set app :mobile-pane 'chats))))))

(defun egaf-telegram-api-leave-chat (client app chat-id)
  "Leave group or channel CHAT-ID and switch away if active."
  (let ((spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (egaf-telegram-api-call
     client "leave_chat" (list :chat_id chat-id :list_spec spec)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "Failed to leave chat") 'danger)
           (egaf-telegram-api--after-chat-removed client app chat-id data)
           (egaf-telegram-api-notify app "Left conversation" 'info 1.6)))))))

(defun egaf-telegram-api-delete-chat (client app chat-id &optional revoke)
  "Delete 1:1 private or bot conversation CHAT-ID (with optional REVOKE)."
  (let ((spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (egaf-telegram-api-call
     client "delete_chat"
     (list :chat_id chat-id :revoke (if revoke t :false) :list_spec spec)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "Failed to delete chat") 'danger)
           (egaf-telegram-api--after-chat-removed client app chat-id data)
           (egaf-telegram-api-notify app "Deleted conversation" 'info 1.6)))))))

(defun egaf-telegram-api-clear-history (client app chat-id)
  "Clear local & cloud message history for CHAT-ID."
  (egaf-telegram-api-call
   client "clear_history" (list :chat_id chat-id)
   (lambda (ok _d err)
     (when (egaf-live-p app)
       (if (not ok)
           (egaf-telegram-api-notify app (or err "Failed to clear history") 'danger)
         (let ((keys nil))
           (maphash (lambda (k _v)
                      (when (eql (car-safe k) chat-id) (push k keys)))
                    (egaf-telegram-client-chat-cache client))
           (dolist (k keys)
             (remhash k (egaf-telegram-client-chat-cache client))))
         (when (eql chat-id (egaf-untracked (egaf-get app :active-chat-id)))
           (egaf-set app :messages nil))
         (egaf-telegram-api-notify app "Cleared chat history" 'info 1.6))))))

(defun egaf-telegram-api-schedule-draft-save (client app &optional chat-id text reply-id immediate)
  "Persist composer draft TEXT (and optional REPLY-ID) for CHAT-ID to TDLib.
During live typing (`IMMEDIATE' nil), keeps `:chats' untouched so composer
keystrokes remain sub-millisecond isolated; syncs `:chats' on pause or switch."
  (let* ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
         (editing (and (null chat-id) (egaf-untracked (egaf-get app :editing-msg))))
         (txt (or text (egaf-untracked (egaf-get app :draft)) ""))
         (clean (if (string-empty-p (string-trim txt)) "" txt))
         (rep-id (or reply-id
                     (let ((r (egaf-untracked (egaf-get app :reply-to))))
                       (or (and r (plist-get r :id)) 0)))))
    (when (and cid (not editing))
      (when (timerp (egaf-telegram-client-draft-timer client))
        (ignore-errors (cancel-timer (egaf-telegram-client-draft-timer client)))
        (setf (egaf-telegram-client-draft-timer client) nil))
      (let ((flush-fn
             (lambda (&optional sync-chats-p)
               (setf (egaf-telegram-client-draft-timer client) nil)
               (when (egaf-live-p app)
                 (when sync-chats-p
                   (let* ((chats (egaf-untracked (egaf-get app :chats)))
                          (hit (cl-find cid chats
                                        :key (lambda (c) (plist-get c :id))
                                        :test #'eql)))
                     (when (and hit (not (equal (or (plist-get hit :draft) "") clean)))
                       (egaf-set app :chats
                                 (mapcar (lambda (c)
                                           (if (eql (plist-get c :id) cid)
                                               (let ((cp (copy-sequence c)))
                                                 (plist-put cp :draft clean)
                                                 cp)
                                             c))
                                         chats)))))
                 (egaf-telegram-api-call
                  client "save_draft"
                  (list :chat_id cid :text clean :reply_to_message_id rep-id)
                  nil)))))
        (cond
         (immediate
          (funcall flush-fn t))
         ((or noninteractive
              (eq egfx-default-backend 'mock)
              (egaf-telegram-client-mock-p client)
              (egaf-telegram-client-demo-p client))
          (funcall flush-fn nil))
         (t
          (setf (egaf-telegram-client-draft-timer client)
                (run-at-time 0.55 nil (lambda () (funcall flush-fn t))))))))))

;;;; Sub-3ms Instant Conversation Selection & Upward History Pagination

(defun egaf-telegram-api-select-chat (client app chat-id &optional topic-id)
  "Open conversation CHAT-ID (and optional forum TOPIC-ID) instantly in APP."
  (when (and chat-id (egaf-live-p app))
    (let ((prev-cid (egaf-untracked (egaf-get app :active-chat-id)))
          (prev-edit (egaf-untracked (egaf-get app :editing-msg))))
      (when (and prev-cid (not (eql prev-cid chat-id)) (null prev-edit))
        (let ((prev-draft (or (egaf-untracked (egaf-get app :draft)) ""))
              (prev-rep (egaf-untracked (egaf-get app :reply-to))))
          (egaf-telegram-api-schedule-draft-save
           client app prev-cid prev-draft
           (or (and prev-rep (plist-get prev-rep :id)) 0) t))))
    (let* ((tid (or topic-id 0))
           (switched-p (not (eql (egaf-untracked (egaf-get app :active-chat-id)) chat-id)))
           (auto-read (and (egaf-untracked (egaf-get app :auto-read)) t))
           (cached-chat (cl-find chat-id (egaf-untracked (egaf-get app :chats))
                                 :key (lambda (c) (plist-get c :id)) :test #'eql))
           (mem-entry (gethash (cons chat-id tid)
                               (egaf-telegram-client-chat-cache client))))
      (egaf-batch
        (egaf-set app :active-chat-id chat-id)
        (egaf-set app :active-topic-id tid)
        (egaf-set app :msg-limit 60)
        (egaf-set app :msg-win-range nil)
        (egaf-set app :scrolled-up nil)
        (egaf-set app :viewing-history-slice nil)
        (egaf-set app :completion-open nil)
        (egaf-set app :completion-items nil)
        (egaf-set app :marked-msg-ids nil)
        (when switched-p
          (egaf-set app :chat-profile nil)
          (egaf-set app :shared-items nil)
          (egaf-set app :common-groups nil))
        (when cached-chat
          (egaf-telegram-api--sync-active-chat-meta app cached-chat)
          (egaf-set app :draft (or (plist-get cached-chat :draft) ""))
          (egaf-set app :last-read-inbox-id
                    (if (> (or (plist-get cached-chat :unread_count) 0) 0)
                        (or (plist-get cached-chat :last_read_inbox_id) 0)
                      0)))
        (if mem-entry
            (progn
              (egaf-set app :messages (plist-get mem-entry :messages))
              (egaf-set app :has-older (plist-get mem-entry :has-older))
              (egaf-set app :pinned-message (plist-get mem-entry :pinned-message))
              (egaf-set app :topics (plist-get mem-entry :topics)))
          (when switched-p
            (egaf-set app :pinned-message nil)
            (egaf-set app :topics nil)))
        (egaf-set app :mobile-pane 'conversation)
        (egaf-set app :reply-to nil)
        (egaf-set app :editing-msg nil)
        (egaf-set app :selected-msg-id nil)
        (egaf-set app :flash-msg-id nil)
        (egaf-set app :chat-search-open nil)
        (egaf-set app :chat-search-query "")
        (egaf-set app :chat-search-hits nil)
        (egaf-set app :emoji-open nil)
        (egaf-set app :messages-loading (null mem-entry)))
      (when mem-entry
        (egaf-telegram-api-scroll-bottom app))
      (egaf-telegram-api-call
       client "select_chat"
       (list :chat_id chat-id
             :topic_id tid
             :limit 50
             :auto_read (if auto-read t :false))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (progn
                 (egaf-set app :messages-loading nil)
                 (egaf-telegram-api-notify app (or err "打开会话失败") 'danger))
             (let ((chat (plist-get data :chat))
                   (msgs (plist-get data :messages))
                   (lread (plist-get data :last_read_inbox_id)))
               (egaf-telegram-api--put-chat-cache
                client (cons chat-id tid)
                (list :messages msgs
                      :has-older (egaf-telegram-api--json-bool (plist-get data :has_older))
                      :pinned-message (or (plist-get data :pinned_message)
                                          (plist-get mem-entry :pinned-message))
                      :topics (or (plist-get data :topics)
                                  (plist-get mem-entry :topics))))
               (when (and (eql chat-id (egaf-untracked (egaf-get app :active-chat-id)))
                          (= tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0)))
                 (egaf-batch
                   (egaf-set app :messages-loading nil)
                   (when (and (numberp lread) (> lread 0)
                              (= (or (egaf-untracked (egaf-get app :last-read-inbox-id)) 0) 0))
                     (egaf-set app :last-read-inbox-id lread))
                   (when chat
                     (egaf-telegram-api--sync-active-chat-meta app chat)
                     (when auto-read
                       (egaf-set app :chats
                                 (mapcar (lambda (c)
                                           (if (eql (plist-get c :id) chat-id)
                                               (let ((cp (copy-sequence chat)))
                                                 (plist-put cp :unread_count 0)
                                                 (plist-put cp :is_marked_unread nil)
                                                 cp)
                                             c))
                                         (egaf-untracked (egaf-get app :chats))))))
                   (when (or msgs (null mem-entry))
                     (egaf-set app :messages msgs))
                   (egaf-set app :has-older (egaf-telegram-api--json-bool (plist-get data :has_older)))
                   (egaf-set app :pinned-message
                             (or (plist-get data :pinned_message)
                                 (plist-get mem-entry :pinned-message)))
                   (egaf-set app :pinned-hidden nil)
                   (egaf-set app :topics
                             (or (plist-get data :topics)
                                 (plist-get mem-entry :topics))))
                 (egaf-telegram-api--sync-siblings client app)
                 (egaf-telegram-api-scroll-bottom app)
                 (egaf-telegram-api-schedule-ui-cache-save client app)
                 (when (egaf-untracked (egaf-get app :info-open))
                   (egaf-telegram-api-load-chat-info client app chat-id))
                 (run-hook-with-args 'egaf-telegram-state-change-hook app))))))))))

(defun egaf-telegram-api-load-older (client app &optional silent)
  "Paginate older history messages above the earliest loaded message.
When SILENT is non-nil (scroll-triggered), skips mid-scroll loading state
re-renders and atomically preserves the exact pixel scroll anchor."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
         (cur (egaf-untracked (egaf-get app :messages)))
         (oldest-id (and cur (plist-get (car cur) :id)))
         (meta (egaf-telegram-api--client-scroll-meta client)))
    (when (and cid oldest-id
               (not (plist-get meta :loading-older))
               (not (egaf-untracked (egaf-get app :older-loading))))
      (plist-put meta :loading-older t)
      (unless silent
        (egaf-set app :older-loading t))
      (egaf-telegram-api-call
       client "load_older_messages"
       (list :chat_id cid :topic_id tid :from_message_id oldest-id :limit 40)
       (lambda (ok data _err)
         (plist-put meta :loading-older nil)
         (when (egaf-live-p app)
           (if (not (and ok (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
                         (= tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))))
               (when (egaf-untracked (egaf-get app :older-loading))
                 (egaf-set app :older-loading nil))
             (when (fboundp 'egaf-telegram-ui--harvest-heights)
               (egaf-telegram-ui--harvest-heights app))
             (let* ((older (plist-get data :messages))
                    (existing (egaf-untracked (egaf-get app :messages)))
                    (seen (make-hash-table :test #'eql))
                    (merged nil)
                    (has-older (egaf-telegram-api--json-bool (plist-get data :has_older))))
               (dolist (m (append older existing))
                 (let ((id (plist-get m :id)))
                   (unless (gethash id seen)
                     (puthash id t seen)
                     (push m merged))))
               (setq merged (nreverse merged))
               (let* ((added-cnt (max 0 (- (length merged) (length existing))))
                      (prev-has-older (egaf-telegram-api--json-bool
                                       (egaf-untracked (egaf-get app :has-older))))
                      (prev-win (egaf-untracked (egaf-get app :msg-win-range)))
                      (old-n (length existing))
                      (w0 (if (consp prev-win) (car prev-win) (max 0 (- old-n 36))))
                      (w1 (if (consp prev-win) (cdr prev-win) old-n)))
                 (when (or (> added-cnt 0) (not (eq has-older prev-has-older)))
                   (egaf-preserve-scroll-anchor app 'tg-msg-scroll))
                 (when-let* ((ce (gethash (cons cid tid)
                                          (egaf-telegram-client-chat-cache client))))
                   (let ((cp (copy-sequence ce)))
                     (setq cp (plist-put cp :messages merged))
                     (setq cp (plist-put cp :has-older has-older))
                     (puthash (cons cid tid) cp
                              (egaf-telegram-client-chat-cache client))))
                 (egaf-batch
                   (when (egaf-untracked (egaf-get app :older-loading))
                     (egaf-set app :older-loading nil))
                   (when (> added-cnt 0)
                     (egaf-set app :msg-win-range
                               (cons (+ w0 added-cnt) (+ w1 added-cnt)))
                     (egaf-set app :messages merged)
                     (egaf-set app :msg-limit
                               (+ (or (egaf-untracked (egaf-get app :msg-limit)) 60)
                                  added-cnt)))
                   (egaf-set app :has-older has-older))
                 (when (> added-cnt 0)
                   (egaf-next-tick
                    (lambda ()
                      (when (and (egaf-live-p app)
                                 (fboundp 'egaf-telegram-ui--harvest-heights))
                        (egaf-telegram-ui--harvest-heights app))))))))))))))

;;;; Messaging, Stickers, GIFs, Polls, Dice, Inline Buttons & Batch Actions

(defun egaf-telegram-api--append-sent-msg (client app sent)
  "Append newly sent message plist SENT onto APP `:messages' and scroll bottom."
  (when-let* ((raw-mid (and (consp sent) (plist-get sent :id))))
    (let* ((cid (or (plist-get sent :chat_id)
                    (egaf-untracked (egaf-get app :active-chat-id))))
           (eff-msg (or (and cid (gethash (cons cid raw-mid)
                                          (egaf-telegram-client-replaced-ids client)))
                        sent))
           (mid (plist-get eff-msg :id))
           (cur (egaf-untracked (egaf-get app :messages))))
      (unless (cl-find mid cur :key (lambda (m) (plist-get m :id)) :test #'eql)
        (egaf-set app :messages (append cur (list eff-msg)))
        (egaf-telegram-api--sync-siblings client app '(:messages))))
    (when (or (egaf-telegram-client-mock-p client)
              (egaf-telegram-client-demo-p client))
      (egaf-telegram-api-load-chats client app))
    (egaf-telegram-api-scroll-bottom app)))

(defun egaf-telegram-api-send-or-commit (client app &optional override-text silent-override schedule-date)
  "Send composer draft (or commit active message edit) on APP."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
         (txt (string-trim (or override-text (egaf-untracked (egaf-get app :draft)) "")))
         (edit-msg (egaf-untracked (egaf-get app :editing-msg)))
         (rep-msg (egaf-untracked (egaf-get app :reply-to)))
         (silent (or silent-override (egaf-untracked (egaf-get app :silent-send))))
         (sched (or schedule-date 0)))
    (when (and cid (not (string-empty-p txt)))
      (if edit-msg
          (let* ((mid (plist-get edit-msg :id))
                 (ekind (plist-get (plist-get edit-msg :content) :kind))
                 (is-cap (and ekind (not (equal ekind "text")))))
            (egaf-batch
              (egaf-set app :draft "")
              (egaf-set app :editing-msg nil)
              (egaf-set app :emoji-open nil))
            (egaf-telegram-api-call
             client "edit_message"
             (list :chat_id cid :message_id mid :text txt
                   :is_caption (if is-cap t :false))
             (lambda (ok data err)
               (when (egaf-live-p app)
                 (if (not ok)
                     (egaf-telegram-api-notify app (or err "编辑失败") 'danger)
                   (when-let* ((updated (plist-get data :message)))
                     (egaf-set app :messages
                               (mapcar (lambda (m)
                                         (if (eql (plist-get m :id) mid) updated m))
                                       (egaf-untracked (egaf-get app :messages))))))))))
        (let ((rep-id (or (and rep-msg (plist-get rep-msg :id)) 0)))
          (when (timerp (egaf-telegram-client-draft-timer client))
            (ignore-errors (cancel-timer (egaf-telegram-client-draft-timer client)))
            (setf (egaf-telegram-client-draft-timer client) nil))
          (egaf-batch
            (egaf-set app :draft "")
            (egaf-set app :reply-to nil)
            (egaf-set app :emoji-open nil)
            (egaf-set app :schedule-modal-open nil)
            (egaf-set app :chats
                      (mapcar (lambda (c)
                                (if (and (eql (plist-get c :id) cid)
                                         (not (string-empty-p (or (plist-get c :draft) ""))))
                                    (let ((cp (copy-sequence c)))
                                      (plist-put cp :draft "")
                                      cp)
                                  c))
                              (egaf-untracked (egaf-get app :chats)))))
          (egaf-telegram-api-call
           client "send_text"
           (list :chat_id cid
                 :topic_id tid
                 :reply_to_message_id rep-id
                 :text txt
                 :disable_notification (if silent t :false)
                 :schedule_date sched
                 :parse_markdown t)
           (lambda (ok data err)
             (when (egaf-live-p app)
               (if (not ok)
                   (progn
                     (egaf-set app :draft txt)
                     (egaf-telegram-api-notify app (or err "发送失败") 'danger))
                 (if (> sched 0)
                     (egaf-telegram-api-notify
                      app (format "Scheduled message for %s"
                                  (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time sched)))
                      'success 2.0)
                   (egaf-telegram-api--append-sent-msg client app (plist-get data :message))))))))))))

(cl-defun egaf-telegram-api-send-file (client app file-path &optional caption as-photo
                                              &key force-document has-spoiler
                                              silent schedule-date)
  "Send attachment FILE-PATH with CAPTION and media options to active chat."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
         (rep (egaf-untracked (egaf-get app :reply-to)))
         (rep-id (or (and rep (plist-get rep :id)) 0))
         (sched (or schedule-date 0)))
    (when (and cid (stringp file-path) (not (string-empty-p file-path)))
      (egaf-telegram-api-call
       client "send_file"
       (list :chat_id cid
             :topic_id tid
             :reply_to_message_id rep-id
             :path (expand-file-name file-path)
             :caption (or caption "")
             :as_photo (if (and as-photo (not force-document)) t :false)
             :force_document (if force-document t :false)
             :has_spoiler (if has-spoiler t :false)
             :disable_notification (if silent t :false)
             :schedule_date sched)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to send file") 'danger)
             (egaf-set app :reply-to nil)
             (if (> sched 0)
                 (egaf-telegram-api-notify app "Scheduled attachment" 'success 1.8)
               (egaf-telegram-api--append-sent-msg client app (plist-get data :message))
               (egaf-telegram-api-notify app "Attachment sent" 'success 1.6)))))))))

(cl-defun egaf-telegram-api-send-album (client app file-paths &optional caption as-photo
                                               &key force-document has-spoiler
                                               silent schedule-date)
  "Send 2..10 FILE-PATHS as a grouped Telegram media album to active chat."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
         (rep (egaf-untracked (egaf-get app :reply-to)))
         (rep-id (or (and rep (plist-get rep :id)) 0))
         (sched (or schedule-date 0))
         (clean (cl-subseq (mapcar #'expand-file-name file-paths)
                           0 (min 10 (length file-paths)))))
    (when (and cid (consp clean))
      (if (= (length clean) 1)
          (egaf-telegram-api-send-file
           client app (car clean) caption as-photo
           :force-document force-document
           :has-spoiler has-spoiler
           :silent silent
           :schedule-date sched)
        (egaf-telegram-api-call
         client "send_album"
         (list :chat_id cid
               :topic_id tid
               :reply_to_message_id rep-id
               :paths (vconcat clean)
               :caption (or caption "")
               :as_photo (if (and as-photo (not force-document)) t :false)
               :force_document (if force-document t :false)
               :has_spoiler (if has-spoiler t :false)
               :disable_notification (if silent t :false)
               :schedule_date sched)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (egaf-telegram-api-notify app (or err "Failed to send album") 'danger)
               (egaf-set app :reply-to nil)
               (if (> sched 0)
                   (egaf-telegram-api-notify
                    app (format "Scheduled album (%d items)" (length clean)) 'success 1.8)
                 (dolist (m (plist-get data :messages))
                   (egaf-telegram-api--append-sent-msg client app m))
                 (egaf-telegram-api-notify
                  app (format "Album sent (%d items)" (length clean)) 'success 1.6))))))))))

(defun egaf-telegram-api-open-attach-preview (app file-or-files &optional as-photo append-p)
  "Open pre-send Attachment / Album Preview modal for FILE-OR-FILES on APP."
  (when (and (egaf-live-p app) file-or-files)
    (let* ((raw-list (if (listp file-or-files) file-or-files (list file-or-files)))
           (incoming (delq nil
                           (mapcar (lambda (f)
                                     (when (and (stringp f) (not (string-empty-p (string-trim f))))
                                       (expand-file-name f)))
                                   raw-list)))
           (existing (when append-p
                       (or (egaf-untracked (egaf-get app :attach-paths))
                           (let ((p (egaf-untracked (egaf-get app :attach-path))))
                             (and (stringp p) (not (string-empty-p p)) (list p))))))
           (merged nil))
      (dolist (p (append existing incoming))
        (when (and (< (length merged) 10)
                   (not (member p merged)))
          (push p merged)))
      (setq merged (nreverse merged))
      (when (consp merged)
        (let* ((all-media
                (cl-every (lambda (p)
                            (member (downcase (or (file-name-extension p) ""))
                                    '("jpg" "jpeg" "png" "webp" "mp4" "mov" "mkv" "webm")))
                          merged))
               (cur-cap (if append-p
                            (or (egaf-untracked (egaf-get app :attach-caption)) "")
                          (or (egaf-untracked (egaf-get app :draft)) "")))
               (eff-photo (cond ((not (null as-photo)) as-photo)
                                (append-p (and (egaf-untracked (egaf-get app :attach-as-photo))
                                               all-media))
                                (t all-media))))
          (egaf-batch
            (egaf-set app :attach-paths merged)
            (egaf-set app :attach-path (car merged))
            (egaf-set app :attach-caption cur-cap)
            (egaf-set app :attach-as-photo eff-photo)
            (unless append-p
              (egaf-set app :attach-spoiler nil)
              (egaf-set app :attach-silent (egaf-untracked (egaf-get app :silent-send))))
            (egaf-set app :attach-modal-open t)))))))

(defun egaf-telegram-api-remove-attach-file (app idx)
  "Remove staged file at IDX from Attachment / Album Preview modal on APP."
  (when (egaf-live-p app)
    (let* ((cur (or (egaf-untracked (egaf-get app :attach-paths))
                    (let ((p (egaf-untracked (egaf-get app :attach-path))))
                      (and (stringp p) (not (string-empty-p p)) (list p)))))
           (next (cl-loop for p in cur for i from 0 unless (= i idx) collect p)))
      (if (null next)
          (egaf-batch
            (egaf-set app :attach-modal-open nil)
            (egaf-set app :attach-paths nil)
            (egaf-set app :attach-path ""))
        (egaf-batch
          (egaf-set app :attach-paths next)
          (egaf-set app :attach-path (car next)))))))

(defun egaf-telegram-api-confirm-attach-send (client app &optional schedule-date)
  "Send staged single file or multi-file album from Attachment Preview modal."
  (let* ((paths (or (egaf-untracked (egaf-get app :attach-paths))
                    (let ((p (egaf-untracked (egaf-get app :attach-path))))
                      (and (stringp p) (not (string-empty-p p)) (list p)))))
         (cap (or (egaf-untracked (egaf-get app :attach-caption)) ""))
         (as-ph (egaf-untracked (egaf-get app :attach-as-photo)))
         (spoil (egaf-untracked (egaf-get app :attach-spoiler)))
         (sil (egaf-untracked (egaf-get app :attach-silent))))
    (when (consp paths)
      (egaf-batch
        (egaf-set app :attach-modal-open nil)
        (egaf-set app :attach-paths nil)
        (egaf-set app :attach-path "")
        (egaf-set app :attach-caption "")
        (egaf-set app :draft ""))
      (if (> (length paths) 1)
          (egaf-telegram-api-send-album
           client app paths cap as-ph
           :force-document (not as-ph)
           :has-spoiler spoil
           :silent sil
           :schedule-date (or schedule-date 0))
        (egaf-telegram-api-send-file
         client app (car paths) cap as-ph
         :force-document (not as-ph)
         :has-spoiler spoil
         :silent sil
         :schedule-date (or schedule-date 0))))))

(defun egaf-telegram-api-paste-clipboard-image (_client app)
  "Extract PNG image from OS clipboard asynchronously for Attachment Preview."
  (if (or noninteractive (eq egfx-default-backend 'mock))
      (egaf-telegram-api-notify app "No image found in system clipboard" 'warning 1.8)
    (let* ((tmp-png (make-temp-file "egaf-tg-clip-" nil ".png"))
           (cmd
            (cond
             ((eq system-type 'darwin)
              (if-let* ((pp (egaf-telegram-api--find-executable "pngpaste")))
                  (list pp tmp-png)
                (list "osascript"
                      "-e" "set png_data to (the clipboard as «class PNGf»)"
                      "-e" (format "set fp to open for access POSIX file %S with write permission" tmp-png)
                      "-e" "set eof fp to 0"
                      "-e" "write png_data to fp"
                      "-e" "close access fp")))
             ((eq system-type 'windows-nt)
              (list "powershell.exe" "-NoProfile" "-Command"
                    (format "$img = Get-Clipboard -Format Image; if ($img) { $img.Save(%S, [System.Drawing.Imaging.ImageFormat]::Png); exit 0 } else { exit 1 }"
                            tmp-png)))
             ((egaf-telegram-api--find-executable "wl-paste")
              (list "sh" "-c"
                    (format "wl-paste --type image/png > %s"
                            (shell-quote-argument tmp-png))))
             ((egaf-telegram-api--find-executable "xclip")
              (list "sh" "-c"
                    (format "xclip -selection clipboard -t image/png -o > %s"
                            (shell-quote-argument tmp-png)))))))
      (if (null cmd)
          (progn
            (ignore-errors (delete-file tmp-png))
            (egaf-telegram-api-notify app "No clipboard image helper found" 'warning 1.8))
        (egaf-process-run
         cmd
         :name "egaf-tg-clip-paste"
         :timeout 4.0
         :callback
         (lambda (res)
           (unwind-protect
               (when (egaf-live-p app)
                 (if (and (eql (plist-get res :exit) 0)
                          (file-exists-p tmp-png)
                          (> (or (file-attribute-size (file-attributes tmp-png)) 0) 32))
                     (let ((keep-copy (expand-file-name
                                       (format "clipboard-%d.png" (round (* (float-time) 1000)))
                                       (expand-file-name "uploads" (egaf-telegram-api-local-dir)))))
                       (make-directory (file-name-directory keep-copy) t)
                       (copy-file tmp-png keep-copy t)
                       (egaf-telegram-api-open-attach-preview app keep-copy t))
                   (egaf-telegram-api-notify app "No image found in system clipboard" 'warning 1.8)))
             (ignore-errors (when (file-exists-p tmp-png) (delete-file tmp-png))))))))))

(defun egaf-telegram-api-load-picker-media (client app)
  "Hydrate recent/installed Stickers and Saved GIFs into composer picker."
  (egaf-telegram-api-call
   client "get_stickers_and_gifs" nil
   (lambda (ok data _err)
     (when (and ok (egaf-live-p app))
       (egaf-batch
         (egaf-set app :picker-stickers (plist-get data :stickers))
         (egaf-set app :picker-gifs (plist-get data :gifs)))))))

(defun egaf-telegram-api-send-sticker (client app stk)
  "Send sticker item plist STK to active conversation."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (let ((tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
          (rep (egaf-untracked (egaf-get app :reply-to))))
      (egaf-set app :emoji-open nil)
      (egaf-telegram-api-call
       client "send_sticker"
       (list :chat_id cid
             :topic_id tid
             :reply_to_message_id (or (and rep (plist-get rep :id)) 0)
             :file_id (or (plist-get stk :file_id) 0)
             :remote_id (or (plist-get stk :remote_id) "")
             :set_id (or (plist-get stk :set_id) "")
             :emoji (or (plist-get stk :emoji) "")
             :width (or (plist-get stk :width) 160)
             :height (or (plist-get stk :height) 160))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to send sticker") 'danger)
             (egaf-set app :reply-to nil)
             (egaf-telegram-api--append-sent-msg client app (plist-get data :message)))))))))

(defun egaf-telegram-api-open-sticker-set (client app set-id-or-msg)
  "Open Sticker Pack preview modal for SET-ID-OR-MSG on APP."
  (let* ((cnt (and (consp set-id-or-msg)
                   (or (plist-get set-id-or-msg :content) set-id-or-msg)))
         (raw (if (stringp set-id-or-msg)
                  set-id-or-msg
                (or (plist-get cnt :set_id) "")))
         (sid (string-trim (format "%s" (or raw "")))))
    (if (or (string-empty-p sid) (equal sid "0"))
        (egaf-telegram-api-notify app "This sticker has no sticker pack metadata" 'info 1.6)
      (egaf-batch
        (egaf-set app :sticker-set-data
                  (list :id sid :title "Loading Sticker Pack…" :loading t :stickers nil))
        (egaf-set app :sticker-set-open t))
      (egaf-telegram-api-call
       client "get_sticker_set" (list :set_id sid)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (progn
                 (egaf-set app :sticker-set-open nil)
                 (egaf-telegram-api-notify app (or err "Failed to load sticker pack") 'warning))
             (egaf-set app :sticker-set-data data))))))))

(defun egaf-telegram-api-toggle-sticker-set (client app)
  "Install or remove currently previewed sticker pack in `:sticker-set-data'."
  (let* ((sdata (egaf-untracked (egaf-get app :sticker-set-data)))
         (sid (and (consp sdata) (plist-get sdata :id)))
         (inst (and (consp sdata)
                    (egaf-telegram-api--json-bool (plist-get sdata :is_installed))))
         (next-inst (not inst)))
    (when (and (stringp sid) (not (string-empty-p sid)))
      (egaf-telegram-api-call
       client "toggle_sticker_set"
       (list :set_id sid :install (if next-inst t :false))
       (lambda (ok _d err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Sticker pack update failed") 'danger)
             (let ((cp (copy-sequence (egaf-untracked (egaf-get app :sticker-set-data)))))
               (when (consp cp)
                 (egaf-set app :sticker-set-data (plist-put cp :is_installed next-inst))))
             (egaf-telegram-api-load-picker-media client app)
             (egaf-telegram-api-notify
              app (if next-inst "Added sticker pack" "Removed sticker pack")
              'success 1.6))))))))

(defun egaf-telegram-api-toggle-favorite-sticker (client app stk-or-msg &optional force-remove)
  "Add or remove STK-OR-MSG from TDLib Favorite Stickers."
  (let* ((cnt (and (consp stk-or-msg)
                   (or (plist-get stk-or-msg :content) stk-or-msg)))
         (fobj (plist-get cnt :file))
         (fid (or (plist-get cnt :file_id)
                  (plist-get cnt :sticker_file_id)
                  (and (consp fobj) (plist-get fobj :file_id))
                  0))
         (rem-id (or (plist-get cnt :remote_id) ""))
         (was-fav (egaf-telegram-api--json-bool (plist-get cnt :is_favorite)))
         (rem-p (if (null force-remove) was-fav force-remove)))
    (egaf-telegram-api-call
     client "toggle_favorite_sticker"
     (list :file_id fid :remote_id rem-id :remove (if rem-p t :false))
     (lambda (ok _d err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "Favorite sticker failed") 'warning)
           (when-let* ((sdata (egaf-untracked (egaf-get app :sticker-set-data)))
                       (stks (plist-get sdata :stickers)))
             (let ((cp (copy-sequence sdata)))
               (egaf-set app :sticker-set-data
                         (plist-put cp :stickers
                                    (mapcar (lambda (s)
                                              (if (or (and (> fid 0) (eql (plist-get s :file_id) fid))
                                                      (and (not (string-empty-p rem-id))
                                                           (equal (plist-get s :remote_id) rem-id)))
                                                  (let ((scp (copy-sequence s)))
                                                    (plist-put scp :is_favorite (not rem-p)))
                                                s))
                                            stks)))))
           (egaf-telegram-api-load-picker-media client app)
           (egaf-telegram-api-notify
            app (if rem-p "Removed from favorite stickers" "Added to favorite stickers")
            'success 1.6)))))))

(defun egaf-telegram-api-send-gif (client app gif)
  "Send saved GIF animation item plist GIF to active conversation."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (let ((tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
          (rep (egaf-untracked (egaf-get app :reply-to))))
      (egaf-set app :emoji-open nil)
      (egaf-telegram-api-call
       client "send_animation"
       (list :chat_id cid
             :topic_id tid
             :reply_to_message_id (or (and rep (plist-get rep :id)) 0)
             :file_id (or (plist-get gif :file_id) 0)
             :remote_id (or (plist-get gif :remote_id) "")
             :width (or (plist-get gif :width) 320)
             :height (or (plist-get gif :height) 240)
             :duration (or (plist-get gif :duration) 0))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to send GIF") 'danger)
             (egaf-set app :reply-to nil)
             (egaf-telegram-api--append-sent-msg client app (plist-get data :message)))))))))

(defun egaf-telegram-api-submit-poll (client app)
  "Submit Create Poll modal fields as a real Telegram Poll in active chat."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0))
         (q (string-trim (or (egaf-untracked (egaf-get app :poll-question)) "")))
         (opts (cl-remove-if
                #'string-empty-p
                (mapcar (lambda (k)
                          (string-trim (or (egaf-untracked (egaf-get app k)) "")))
                        '(:poll-opt-1 :poll-opt-2 :poll-opt-3 :poll-opt-4))))
         (anon (egaf-untracked (egaf-get app :poll-anonymous)))
         (mult (egaf-untracked (egaf-get app :poll-multiple))))
    (cond
     ((null cid) (egaf-telegram-api-notify app "No active chat" 'warning))
     ((or (string-empty-p q) (< (length opts) 2))
      (egaf-telegram-api-notify app "Enter a question and at least 2 options" 'warning 2.0))
     (t
      (egaf-telegram-api-call
       client "send_poll"
       (list :chat_id cid :topic_id tid :question q
             :options (vconcat opts)
             :is_anonymous (if anon t :false)
             :allow_multiple (if mult t :false))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to create poll") 'danger)
             (egaf-batch
               (egaf-set app :poll-modal-open nil)
               (egaf-set app :poll-question "")
               (egaf-set app :poll-opt-1 "")
               (egaf-set app :poll-opt-2 "")
               (egaf-set app :poll-opt-3 "")
               (egaf-set app :poll-opt-4 ""))
             (egaf-telegram-api--append-sent-msg client app (plist-get data :message))
             (egaf-telegram-api-notify app "Poll created" 'success 1.6)))))))))

(defun egaf-telegram-api-send-dice (client app &optional emoji)
  "Send animated Telegram dice EMOJI (`🎲', `🎯', `🏀', `⚽') to active chat."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (egaf-telegram-api-call
     client "send_dice"
     (list :chat_id cid
           :topic_id (or (egaf-untracked (egaf-get app :active-topic-id)) 0)
           :emoji (or emoji "🎲"))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "Failed to send dice") 'danger)
           (egaf-telegram-api--append-sent-msg client app (plist-get data :message))))))))

(defun egaf-telegram-api-press-inline-button (client app msg btn)
  "Activate inline bot keyboard button plist BTN on MSG."
  (let ((bkind (or (plist-get btn :kind) ""))
        (cid (plist-get msg :chat_id))
        (mid (plist-get msg :id)))
    (pcase bkind
      ("url"
       (let ((url (or (plist-get btn :url) "")))
         (unless (string-empty-p url)
           (browse-url url))))
      ("switch_inline"
       (let ((q (or (plist-get btn :query) ""))
             (uname (or (egaf-untracked (egaf-get app :active-chat-username)) "")))
         (egaf-set app :draft (if (string-empty-p uname) q (format "@%s %s" uname q)))
         (egaf-focus app 'tg-composer-input)))
      ("callback"
       (egaf-telegram-api-call
        client "callback_query"
        (list :chat_id cid :message_id mid :data (or (plist-get btn :data) ""))
        (lambda (ok data err)
          (when (egaf-live-p app)
            (if (not ok)
                (egaf-telegram-api-notify app (or err "Bot callback failed") 'warning)
              (let ((txt (or (plist-get data :text) ""))
                    (url (or (plist-get data :url) "")))
                (unless (string-empty-p txt)
                  (egaf-telegram-api-notify
                   app txt 'info (if (egaf-telegram-api--json-bool (plist-get data :show_alert)) 4.0 2.0)))
                (unless (string-empty-p url)
                  (browse-url url))))))))
      (_ (egaf-telegram-api-notify app (or (plist-get btn :text) "Activated") 'info 1.4)))))

(defun egaf-telegram-api-toggle-spoiler (app spoiler-key)
  "Toggle visibility of interactive text or media spoiler SPOILER-KEY."
  (let ((cur (egaf-untracked (egaf-get app :revealed-spoilers))))
    (egaf-set app :revealed-spoilers
              (if (member spoiler-key cur)
                  (remove spoiler-key cur)
                (cons spoiler-key cur)))))

(defun egaf-telegram-api-toggle-mark-message (app mid)
  "Toggle selection mark on message ID MID for batch operations."
  (when mid
    (let ((cur (egaf-untracked (egaf-get app :marked-msg-ids))))
      (egaf-set app :marked-msg-ids
                (if (memql mid cur)
                    (remq mid cur)
                  (append cur (list mid)))))))

(defun egaf-telegram-api-save-to-saved-messages (client app &optional msg)
  "Forward MSG (or all `:marked-msg-ids') directly to `Saved Messages'."
  (let* ((me (egaf-untracked (egaf-get app :me)))
         (saved-chat (cl-find-if (lambda (c)
                                   (egaf-telegram-api--json-bool (plist-get c :is_saved)))
                                 (egaf-untracked (egaf-get app :chats))))
         (saved-cid (or (and saved-chat (plist-get saved-chat :id))
                        (and me (plist-get me :id))))
         (from-cid (or (and msg (plist-get msg :chat_id))
                       (egaf-untracked (egaf-get app :active-chat-id))))
         (marked (egaf-untracked (egaf-get app :marked-msg-ids)))
         (mids (cond (msg (egaf-telegram-api--msg-all-ids msg))
                     (marked (egaf-telegram-api--expand-marked-ids app marked))
                     (t nil))))
    (if (not (and saved-cid from-cid mids))
        (egaf-telegram-api-notify app "Select a message to save" 'warning 1.5)
      (egaf-telegram-api-call
       client "forward_messages"
       (list :from_chat_id from-cid :to_chat_id saved-cid :message_ids (vconcat mids))
       (lambda (ok _d err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Save failed") 'danger)
             (when (and marked (null msg))
               (egaf-set app :marked-msg-ids nil))
             (egaf-telegram-api-notify
              app (format "Saved %d %s to Saved Messages"
                          (length mids) (if (= (length mids) 1) "message" "messages"))
              'success 1.8))))))))

(defun egaf-telegram-api-batch-copy-marked (app)
  "Copy plain text of all `:marked-msg-ids' to `kill-ring' and clear selection."
  (let* ((marked (egaf-untracked (egaf-get app :marked-msg-ids)))
         (msgs (egaf-untracked (egaf-get app :messages)))
         (picked (cl-remove-if-not (lambda (m) (memql (plist-get m :id) marked)) msgs)))
    (when picked
      (kill-new
       (mapconcat (lambda (m)
                    (format "[%s] %s: %s"
                            (egaf-telegram-api-format-clock (plist-get m :date))
                            (or (plist-get m :sender_name) "Peer")
                            (or (plist-get (plist-get m :content) :text)
                                (plist-get m :preview) "")))
                  picked "\n"))
      (egaf-set app :marked-msg-ids nil)
      (egaf-telegram-api-notify
       app (format "Copied %d messages" (length picked)) 'success 1.6))))

(defun egaf-telegram-api-batch-delete-marked (client app)
  "Delete all `:marked-msg-ids' in active conversation."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (marked (egaf-untracked (egaf-get app :marked-msg-ids)))
         (all-mids (egaf-telegram-api--expand-marked-ids app marked)))
    (when (and cid all-mids)
      (egaf-telegram-api-call
       client "delete_messages"
       (list :chat_id cid :message_ids (vconcat all-mids) :revoke t)
       (lambda (ok _d err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Batch delete failed") 'danger)
             (egaf-batch
               (egaf-set app :messages
                         (cl-remove-if (lambda (m) (memql (plist-get m :id) marked))
                                       (egaf-untracked (egaf-get app :messages))))
               (egaf-set app :marked-msg-ids nil))
             (egaf-telegram-api--sync-siblings client app '(:messages))
             (egaf-telegram-api-notify
              app (format "Deleted %d messages" (length marked)) 'info 1.6))))))))

(defun egaf-telegram-api-copy-message-link (client app msg)
  "Fetch official `https://t.me/...' permalink for MSG and copy to `kill-ring'."
  (egaf-telegram-api-call
   client "get_message_link"
   (list :chat_id (plist-get msg :chat_id) :message_id (plist-get msg :id))
   (lambda (ok data _err)
     (let ((lnk (or (and ok (plist-get data :link))
                    (format "tg:chat:%s/msg:%s"
                            (plist-get msg :chat_id) (plist-get msg :id)))))
       (kill-new lnk)
       (when (egaf-live-p app)
         (egaf-telegram-api-notify app (format "Copied link: %s" lnk) 'success 1.8))))))

(defun egaf-telegram-api-open-thread (client app msg)
  "Open centered Thread Replies modal for root message MSG."
  (egaf-batch
    (egaf-set app :thread-root-msg msg)
    (egaf-set app :thread-messages nil)
    (egaf-set app :thread-modal-open t))
  (egaf-telegram-api-call
   client "get_message_thread"
   (list :chat_id (plist-get msg :chat_id) :message_id (plist-get msg :id))
   (lambda (ok data _err)
     (when (and ok (egaf-live-p app))
       (egaf-set app :thread-messages (plist-get data :messages))))))

(defun egaf-telegram-api-toggle-reaction (client app msg emoji)
  "Toggle reaction EMOJI on message plist MSG in APP."
  (let* ((cid (plist-get msg :chat_id))
         (mid (plist-get msg :id))
         (rs (plist-get msg :reactions))
         (hit (cl-find emoji rs :key (lambda (r) (plist-get r :emoji)) :test #'equal))
         (chosen (and hit (egaf-telegram-api--json-bool (plist-get hit :chosen)))))
    (egaf-telegram-api-call
     client "toggle_reaction"
     (list :chat_id cid :message_id mid :emoji emoji :remove (if chosen t :false))
     (lambda (ok _data _err)
       (when (and ok (egaf-live-p app)
                  (or (egaf-telegram-client-mock-p client)
                      (egaf-telegram-client-demo-p client)
                      noninteractive
                      (eq egfx-default-backend 'mock)))
         (egaf-telegram-api-select-chat
          client app cid (egaf-untracked (egaf-get app :active-topic-id))))))))

(defun egaf-telegram-api-vote-poll (client app msg option-idx)
  "Vote on poll OPTION-IDX for message MSG in APP."
  (let ((cid (plist-get msg :chat_id))
        (mid (plist-get msg :id)))
    (egaf-telegram-api-call
     client "answer_poll"
     (list :chat_id cid :message_id mid :option_index option-idx)
     (lambda (ok _data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "投票失败") 'warning)
           (when (or (egaf-telegram-client-mock-p client)
                     (egaf-telegram-client-demo-p client)
                     noninteractive
                     (eq egfx-default-backend 'mock))
             (egaf-telegram-api-select-chat
              client app cid (egaf-untracked (egaf-get app :active-topic-id))))))))))

(defun egaf-telegram-api-delete-message (client app msg)
  "Delete message plist MSG (and all items if MSG is an album) from active chat."
  (let ((cid (plist-get msg :chat_id))
        (mid (plist-get msg :id))
        (all-mids (egaf-telegram-api--msg-all-ids msg)))
    (egaf-telegram-api-call
     client "delete_messages"
     (list :chat_id cid :message_ids (vconcat all-mids) :revoke t)
     (lambda (ok _data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "删除失败") 'danger)
           (egaf-set app :messages
                     (cl-remove-if (lambda (m)
                                     (or (eql (plist-get m :id) mid)
                                         (memql (plist-get m :id) all-mids)))
                                   (egaf-untracked (egaf-get app :messages))))
           (egaf-telegram-api--sync-siblings client app '(:messages))
           (egaf-telegram-api-notify app "消息已删除" 'info 1.6)))))))

(defun egaf-telegram-api-pin-message (client app msg &optional unpin)
  "Pin or unpin message plist MSG in its conversation."
  (when-let* ((cid (or (plist-get msg :chat_id)
                       (egaf-untracked (egaf-get app :active-chat-id))))
              (mid (plist-get msg :id)))
    (let ((unpin-p (if (null unpin)
                       (egaf-telegram-api--json-bool (plist-get msg :is_pinned))
                     (not (null unpin)))))
      (egaf-telegram-api-call
       client "pin_message"
       (list :chat_id cid :message_id mid :unpin (if unpin-p t :false))
       (lambda (ok _data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Unable to pin message") 'danger 2.2)
             (let* ((updated-msg nil)
                    (next-msgs
                     (mapcar (lambda (m)
                               (if (eql (plist-get m :id) mid)
                                   (let ((cp (copy-sequence m)))
                                     (plist-put cp :is_pinned (not unpin-p))
                                     (setq updated-msg cp)
                                     cp)
                                 m))
                             (egaf-untracked (egaf-get app :messages))))
                    (next-pinned
                     (if unpin-p
                         (cl-find-if (lambda (m)
                                       (egaf-telegram-api--json-bool (plist-get m :is_pinned)))
                                     (reverse next-msgs))
                       (or updated-msg
                           (let ((cp (copy-sequence msg)))
                             (plist-put cp :is_pinned t)
                             cp)))))
               (egaf-batch
                 (egaf-set app :messages next-msgs)
                 (egaf-set app :pinned-message next-pinned)
                 (unless unpin-p
                   (egaf-set app :pinned-hidden nil))))
             (egaf-telegram-api-notify
              app (if unpin-p "Message unpinned" "Message pinned")
              'success 1.6))))))))

(defun egaf-telegram-api-forward-message (client app msg target-chat-id &optional send-copy)
  "Forward MSG (or `:marked-msg-ids' when MSG is `:batch') to TARGET-CHAT-ID.
When SEND-COPY (or `:forward-no-quote' on APP) is non-nil, hides sender quote."
  (let* ((batch-p (eq msg :batch))
         (no-quote (if (null send-copy)
                       (egaf-untracked (egaf-get app :forward-no-quote))
                     send-copy))
         (from-cid (if batch-p
                       (egaf-untracked (egaf-get app :active-chat-id))
                     (plist-get msg :chat_id)))
         (mids (if batch-p
                   (egaf-telegram-api--expand-marked-ids
                    app (egaf-untracked (egaf-get app :marked-msg-ids)))
                 (egaf-telegram-api--msg-all-ids msg))))
    (when (and from-cid mids)
      (egaf-telegram-api-call
       client "forward_messages"
       (list :from_chat_id from-cid
             :to_chat_id target-chat-id
             :message_ids (vconcat mids)
             :send_copy (if no-quote t :false))
       (lambda (ok _data err)
         (when (egaf-live-p app)
           (if ok
               (progn
                 (when batch-p (egaf-set app :marked-msg-ids nil))
                 (when (and (eql target-chat-id (egaf-untracked (egaf-get app :active-chat-id)))
                            (or (egaf-telegram-client-mock-p client)
                                (egaf-telegram-client-demo-p client)
                                noninteractive
                                (eq egfx-default-backend 'mock)))
                   (egaf-telegram-api-select-chat
                    client app target-chat-id
                    (egaf-untracked (egaf-get app :active-topic-id))))
                 (egaf-telegram-api-notify
                  app (if no-quote "Forwarded without sender quote" "Message forwarded")
                  'success 1.8))
             (egaf-telegram-api-notify app (or err "Forward failed") 'danger))))))))

(defun egaf-telegram-api-load-chat-info (client app &optional chat-id)
  "Fetch profile bio, members, and shared media for CHAT-ID into right pane."
  (let ((cid (or chat-id (egaf-untracked (egaf-get app :active-chat-id))))
        (sub (symbol-name (or (egaf-untracked (egaf-get app :info-tab)) 'media))))
    (when cid
      (egaf-telegram-api-call
       client "get_chat_info" (list :chat_id cid)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app)
                    (eql cid (egaf-untracked (egaf-get app :active-chat-id))))
           (egaf-set app :chat-profile data))))
      (cond
       ((equal sub "common")
        (egaf-telegram-api-call
         client "get_common_groups" (list :chat_id cid)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app)
                      (eql cid (egaf-untracked (egaf-get app :active-chat-id))))
             (egaf-set app :common-groups (plist-get data :chats))))))
       ((not (equal sub "members"))
        (egaf-telegram-api-call
         client "search_chat_messages"
         (list :chat_id cid :query "" :filter sub :limit 24)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app)
                      (eql cid (egaf-untracked (egaf-get app :active-chat-id))))
             (egaf-set app :shared-items (plist-get data :messages))))))))))

(defun egaf-telegram-api-flash-message (app msg-id)
  "Scroll to MSG-ID and briefly flash row background without altering bubble."
  (when (and (egaf-live-p app) msg-id)
    (let* ((msgs (egaf-untracked (egaf-get app :messages)))
           (pos (cl-position msg-id msgs :test #'eql
                             :key (lambda (m) (plist-get m :id))))
           (total (length msgs))
           (mlim (or (egaf-untracked (egaf-get app :msg-limit)) 60)))
      (egaf-batch
        (when (and pos (> (- total pos) mlim))
          (egaf-set app :msg-limit (+ (- total pos) 12)))
        (when pos
          (egaf-set app :msg-win-range (cons (max 0 (- pos 18)) (+ pos 18))))
        (egaf-set app :selected-msg-id msg-id)
        (egaf-set app :flash-msg-id msg-id)))
    (egaf-next-tick
     (lambda ()
       (when (egaf-live-p app)
         (egaf-scroll-into-view
          app 'tg-msg-scroll (intern (format "tg-msg-%s" msg-id)) 28.0 t))))
    (unless (or noninteractive (eq egfx-default-backend 'mock))
      (run-at-time
       1.5 nil
       (lambda ()
         (when (and (egaf-live-p app)
                    (eql (egaf-untracked (egaf-get app :flash-msg-id)) msg-id))
           (egaf-set app :flash-msg-id nil)))))))

(defun egaf-telegram-api-jump-to-message (client app chat-id msg-id)
  "Jump to MSG-ID in CHAT-ID, fetching remote TDLib history slice if unloaded."
  (when (and (egaf-live-p app) chat-id msg-id (> msg-id 0))
    (let ((cur-cid (egaf-untracked (egaf-get app :active-chat-id))))
      (if (and (eql cur-cid chat-id)
               (cl-find-if
                (lambda (m)
                  (or (eql (plist-get m :id) msg-id)
                      (cl-some (lambda (it) (eql (plist-get it :message_id) msg-id))
                               (plist-get (plist-get m :content) :items))))
                (egaf-untracked (egaf-get app :messages))))
          (let ((hit (cl-find-if
                      (lambda (m)
                        (or (eql (plist-get m :id) msg-id)
                            (cl-some (lambda (it) (eql (plist-get it :message_id) msg-id))
                                     (plist-get (plist-get m :content) :items))))
                      (egaf-untracked (egaf-get app :messages)))))
            (egaf-telegram-api-flash-message app (plist-get hit :id)))
        (unless (eql cur-cid chat-id)
          (egaf-telegram-api-select-chat client app chat-id))
        (egaf-telegram-api-call
         client "load_around_message"
         (list :chat_id chat-id :message_id msg-id :limit 45)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (egaf-telegram-api-notify app (or err "Message not found") 'warning)
               (let ((msgs (plist-get data :messages))
                     (tid (or (plist-get data :target_id) msg-id)))
                 (egaf-batch
                   (when msgs
                     (egaf-set app :messages msgs)
                     (egaf-set app :msg-limit (max 60 (length msgs))))
                   (egaf-set app :viewing-history-slice t)
                   (egaf-set app :scrolled-up t))
                 (egaf-telegram-api-flash-message app tid))))))))))

(defun egaf-telegram-api-return-to-latest (client app)
  "Return timeline to latest bottom messages (reloading if on history slice)."
  (if (and (egaf-untracked (egaf-get app :viewing-history-slice))
           (egaf-untracked (egaf-get app :active-chat-id)))
      (let ((cid (egaf-untracked (egaf-get app :active-chat-id)))
            (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0)))
        (remhash (cons cid tid) (egaf-telegram-client-chat-cache client))
        (egaf-telegram-api-select-chat client app cid tid))
    (egaf-telegram-api-scroll-bottom app)))

;;;; Modules A–E: Voice Recorder, Completions, Jumpers, Translation, Folders & Ops

(defun egaf-telegram-api--maybe-notify-incoming (app msg)
  "Display non-intrusive toast/OS notification for incoming unmuted MSG."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :notify-mentions))
             (not noninteractive)
             (not (eq egfx-default-backend 'mock)))
    (let* ((cid (plist-get msg :chat_id))
           (active-cid (egaf-untracked (egaf-get app :active-chat-id)))
           (chat (egaf-telegram-api--find-chat app cid))
           (muted (and chat (egaf-telegram-api--json-bool (plist-get chat :is_muted))))
           (kind (or (plist-get chat :kind) "private"))
           (me (egaf-untracked (egaf-get app :me)))
           (my-un (or (plist-get me :username) ""))
           (prev (or (plist-get msg :preview) ""))
           (is-dm (equal kind "private"))
           (is-men (and (not (string-empty-p my-un))
                        (string-match-p (regexp-quote (concat "@" my-un)) prev))))
      (when (and (not muted) (or is-dm is-men) (not (eql cid active-cid)))
        (let ((title (format "Telegram · %s"
                             (or (plist-get chat :title)
                                 (plist-get msg :sender_name)
                                 "New message")))
              (snippet (if (> (length prev) 64)
                           (concat (substring prev 0 63) "…")
                         prev)))
          (egaf-telegram-api-notify app (format "%s: %s" title snippet) 'info 3.0))))))

(defun egaf-telegram-api-start-voice-recording (client app)
  "Start recording a 48kHz Opus `.ogg' voice note via `ffmpeg' on APP."
  (let ((cid (egaf-untracked (egaf-get app :active-chat-id)))
        (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0)))
    (when (and cid (not (egaf-untracked (egaf-get app :recording-voice))))
      (egaf-telegram-api-stop-voice client app)
      (let* ((up-dir (expand-file-name "uploads" (egaf-telegram-api-local-dir)))
             (out-ogg (expand-file-name
                       (format "voice-%d-%d.ogg" (emacs-pid) (round (* (float-time) 1000)))
                       up-dir))
             (mock-p (or noninteractive
                         (eq egfx-default-backend 'mock)
                         (egaf-telegram-client-mock-p client)
                         (egaf-telegram-client-demo-p client)))
             (ffmpeg (unless mock-p (egaf-telegram-api--ffmpeg-executable))))
        (make-directory up-dir t)
        (if (and (not mock-p) (null ffmpeg))
            (egaf-telegram-api-notify app "ffmpeg not found for voice recording" 'warning 2.2)
          (setf (egaf-telegram-client-record-file client) out-ogg
                (egaf-telegram-client-record-target client) (cons cid tid)
                (egaf-telegram-client-record-start-time client) (float-time))
          (when (not mock-p)
            (let* ((in-args (cond
                             ((eq system-type 'darwin) '("-f" "avfoundation" "-i" ":0"))
                             ((eq system-type 'windows-nt) '("-f" "dshow" "-i" "audio=default"))
                             (t '("-f" "pulse" "-i" "default"))))
                   (cmd (append (list ffmpeg "-hide_banner" "-loglevel" "error" "-y")
                                in-args
                                (list "-ac" "1" "-ar" "48000" "-c:a" "libopus"
                                      "-b:a" "32k" "-vbr" "on" out-ogg))))
              (setf (egaf-telegram-client-record-proc client)
                    (make-process
                     :name "egaf-tg-voice-rec"
                     :buffer nil
                     :noquery t
                     :connection-type 'pipe
                     :command cmd
                     :sentinel
                     (lambda (p _ev)
                       (when (and (eq p (egaf-telegram-client-record-proc client))
                                  (memq (process-status p) '(exit signal failed)))
                         (setf (egaf-telegram-client-record-proc client) nil)
                         (when (timerp (egaf-telegram-client-record-timer client))
                           (ignore-errors (cancel-timer (egaf-telegram-client-record-timer client)))
                           (setf (egaf-telegram-client-record-timer client) nil))
                         (when (egaf-live-p app)
                           (egaf-batch
                             (egaf-set app :recording-voice nil)
                             (egaf-set app :recording-sec 0.0))
                           (egaf-telegram-api-notify
                            app "Microphone recording failed (check audio input permissions)"
                            'danger 2.6))))))))
          (egaf-batch
            (egaf-set app :recording-voice t)
            (egaf-set app :recording-sec 0.0))
          (unless mock-p
            (setf (egaf-telegram-client-record-timer client)
                  (run-at-time
                   0.25 0.25
                   (lambda ()
                     (if (not (and (egaf-live-p app)
                                   (egaf-untracked (egaf-get app :recording-voice))))
                         (when (timerp (egaf-telegram-client-record-timer client))
                           (ignore-errors (cancel-timer (egaf-telegram-client-record-timer client)))
                           (setf (egaf-telegram-client-record-timer client) nil))
                       (egaf-set app :recording-sec
                                 (- (float-time)
                                    (egaf-telegram-client-record-start-time client)))))))))))))

(defun egaf-telegram-api--dispatch-recorded-voice (client app fpath dur target rep-id silent)
  "Send recorded voice note FPATH to TARGET `(CID . TID)' and clean up file."
  (let ((cid (or (car-safe target) (egaf-untracked (egaf-get app :active-chat-id))))
        (tid (or (cdr-safe target) (egaf-untracked (egaf-get app :active-topic-id)) 0)))
    (if (null cid)
        (when (and (stringp fpath) (file-exists-p fpath))
          (ignore-errors (delete-file fpath)))
      (egaf-telegram-api-call
       client "send_voice"
       (list :chat_id cid :path (or fpath "") :duration dur
             :topic_id tid :reply_to_message_id rep-id
             :disable_notification (if silent t :false))
       (lambda (ok data err)
         (when (and (stringp fpath)
                    (not (egaf-telegram-client-mock-p client))
                    (not (egaf-telegram-client-demo-p client))
                    (file-exists-p fpath))
           (ignore-errors (delete-file fpath)))
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Voice send failed") 'danger)
             (when (eql cid (egaf-untracked (egaf-get app :active-chat-id)))
               (egaf-set app :reply-to nil)
               (egaf-telegram-api--append-sent-msg client app (plist-get data :message)))
             (egaf-telegram-api-notify app "Voice message sent" 'success 1.5))))))))

(defun egaf-telegram-api-stop-voice-recording (client app &optional send-p)
  "Stop active voice recording on CLIENT asynchronously; send when SEND-P is t."
  (when (timerp (egaf-telegram-client-record-timer client))
    (ignore-errors (cancel-timer (egaf-telegram-client-record-timer client)))
    (setf (egaf-telegram-client-record-timer client) nil))
  (let* ((proc (egaf-telegram-client-record-proc client))
         (fpath (egaf-telegram-client-record-file client))
         (target (egaf-telegram-client-record-target client))
         (t0 (egaf-telegram-client-record-start-time client))
         (dur (max 1 (round (- (float-time) (if (> t0 0) t0 (float-time))))))
         (rep (and (egaf-live-p app) (egaf-untracked (egaf-get app :reply-to))))
         (rep-id (or (and rep (plist-get rep :id)) 0))
         (silent (and (egaf-live-p app) (egaf-untracked (egaf-get app :silent-send)))))
    (setf (egaf-telegram-client-record-proc client) nil
          (egaf-telegram-client-record-file client) nil
          (egaf-telegram-client-record-target client) nil)
    (when (egaf-live-p app)
      (egaf-batch
        (egaf-set app :recording-voice nil)
        (egaf-set app :recording-sec 0.0)))
    (if (not send-p)
        (progn
          (when (process-live-p proc)
            (set-process-sentinel proc #'ignore)
            (ignore-errors (delete-process proc)))
          (when (and (stringp fpath) (file-exists-p fpath))
            (ignore-errors (delete-file fpath)))
          (when (egaf-live-p app)
            (egaf-telegram-api-notify app "Voice recording cancelled" 'info 1.4)))
      (if (not (process-live-p proc))
          (egaf-telegram-api--dispatch-recorded-voice
           client app fpath dur target rep-id silent)
        (let ((dispatched nil))
          (set-process-sentinel
           proc
           (lambda (p _ev)
             (when (and (not dispatched)
                        (memq (process-status p) '(exit signal failed)))
               (setq dispatched t)
               (egaf-telegram-api--dispatch-recorded-voice
                client app fpath dur target rep-id silent))))
          (ignore-errors (interrupt-process proc))
          (run-at-time
           0.55 nil
           (lambda ()
             (when (process-live-p proc)
               (ignore-errors (delete-process proc)))
             (unless dispatched
               (setq dispatched t)
               (egaf-telegram-api--dispatch-recorded-voice
                client app fpath dur target rep-id silent)))))))))

(defun egaf-telegram-api-on-composer-change (client app txt)
  "Handle composer text change TXT: draft save, typing action, and completion."
  (egaf-telegram-api-schedule-draft-save client app nil txt)
  (let ((cid (egaf-untracked (egaf-get app :active-chat-id)))
        (was-open (egaf-untracked (egaf-get app :completion-open))))
    (when (and cid
               (not (string-empty-p (string-trim (or txt ""))))
               (egaf-untracked (egaf-get app :auto-read))
               (null (egaf-untracked (egaf-get app :editing-msg)))
               (> (- (float-time) (egaf-telegram-client-last-typing-time client)) 4.0))
      (setf (egaf-telegram-client-last-typing-time client) (float-time))
      (egaf-telegram-api-call
       client "send_chat_action"
       (list :chat_id cid
             :topic_id (or (egaf-untracked (egaf-get app :active-topic-id)) 0)
             :action "typing")
       nil))
    (cond
     ((null cid) nil)
     ((string-match "\\`/\\([A-Za-z0-9_]*\\)\\'" txt)
      (let ((q (match-string 1 txt)))
        (egaf-telegram-api-call
         client "get_chat_completions"
         (list :chat_id cid :kind "commands" :query q)
         (lambda (ok data _e)
           (when (egaf-live-p app)
             (let ((items (and ok (plist-get data :items))))
               (egaf-batch
                 (egaf-set app :completion-open (and (consp items) 'commands))
                 (egaf-set app :completion-prefix (concat "/" q))
                 (egaf-set app :completion-items items)
                 (egaf-set app :completion-idx 0))))))))
     ((string-match "\\(?:\\`\\|[ \t\n]\\)\\(@\\([A-Za-z0-9_\u4e00-\u9fff]*\\)\\)\\'" txt)
      (let ((full-tok (match-string 1 txt))
            (q (match-string 2 txt)))
        (egaf-telegram-api-call
         client "get_chat_completions"
         (list :chat_id cid :kind "mentions" :query q)
         (lambda (ok data _e)
           (when (egaf-live-p app)
             (let ((items (and ok (plist-get data :items))))
               (egaf-batch
                 (egaf-set app :completion-open (and (consp items) 'mentions))
                 (egaf-set app :completion-prefix full-tok)
                 (egaf-set app :completion-items items)
                 (egaf-set app :completion-idx 0))))))))
     (was-open
      (egaf-batch
        (egaf-set app :completion-open nil)
        (egaf-set app :completion-items nil)
        (egaf-set app :completion-idx 0))))))

(defun egaf-telegram-api-accept-completion (app &optional item-override)
  "Insert selected `@mention' or `/command' completion into composer on APP."
  (let* ((items (egaf-untracked (egaf-get app :completion-items)))
         (idx (or (egaf-untracked (egaf-get app :completion-idx)) 0))
         (it (or item-override (and (consp items) (nth (min idx (1- (length items))) items))))
         (ins (and it (plist-get it :insert)))
         (pref (or (egaf-untracked (egaf-get app :completion-prefix)) ""))
         (draft (or (egaf-untracked (egaf-get app :draft)) "")))
    (when (and ins (not (string-empty-p ins)))
      (let ((next-txt
             (if (and (not (string-empty-p pref))
                      (string-suffix-p pref draft))
                 (concat (substring draft 0 (- (length draft) (length pref))) ins)
               (concat draft ins))))
        (egaf-batch
          (egaf-set app :draft next-txt)
          (egaf-set app :completion-open nil)
          (egaf-set app :completion-items nil)
          (egaf-set app :completion-idx 0))
        (egaf-focus app 'tg-composer-input)
        (egaf-dispatch-key app "C-e")))))

(defun egaf-telegram-api-open-scheduled-queue (client app)
  "Open Scheduled Messages Queue modal for active conversation."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (egaf-batch
      (egaf-set app :schedule-modal-open nil)
      (egaf-set app :scheduled-messages nil)
      (egaf-set app :scheduled-queue-open t))
    (egaf-telegram-api-call
     client "get_scheduled_messages" (list :chat_id cid)
     (lambda (ok data _e)
       (when (and ok (egaf-live-p app))
         (egaf-set app :scheduled-messages (plist-get data :messages)))))))

(defun egaf-telegram-api-open-pinned-list (client app)
  "Open modal listing all pinned messages in active conversation."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (egaf-batch
      (egaf-set app :pinned-list-items nil)
      (egaf-set app :pinned-list-open t))
    (egaf-telegram-api-call
     client "get_pinned_messages" (list :chat_id cid :limit 50)
     (lambda (ok data _e)
       (when (and ok (egaf-live-p app))
         (egaf-set app :pinned-list-items (plist-get data :messages)))))))

(defun egaf-telegram-api-jump-to-date (client app &optional date-str)
  "Jump active conversation timeline to `YYYY-MM-DD' DATE-STR."
  (let* ((cid (egaf-untracked (egaf-get app :active-chat-id)))
         (raw (string-trim (or date-str (egaf-untracked (egaf-get app :jump-date-str)) ""))))
    (if (not (and cid (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{1,2\\}\\)-\\([0-9]\\{1,2\\}\\)\\'" raw)))
        (egaf-telegram-api-notify app "Enter date as YYYY-MM-DD (e.g. 2026-12-28)" 'warning 2.0)
      (let* ((yr (string-to-number (match-string 1 raw)))
             (mo (string-to-number (match-string 2 raw)))
             (dy (string-to-number (match-string 3 raw)))
             (ts (truncate (float-time (encode-time 0 0 12 dy mo yr)))))
        (egaf-set app :jump-date-open nil)
        (egaf-telegram-api-call
         client "jump_to_date" (list :chat_id cid :timestamp ts)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if (not ok)
                 (egaf-telegram-api-notify app (or err "No messages near that date") 'warning)
               (let ((msgs (plist-get data :messages))
                     (tid (plist-get data :target_id)))
                 (egaf-batch
                   (when msgs
                     (egaf-set app :messages msgs)
                     (egaf-set app :msg-limit (max 60 (length msgs))))
                   (egaf-set app :viewing-history-slice t)
                   (egaf-set app :scrolled-up t))
                 (when (and tid (> tid 0))
                   (egaf-telegram-api-flash-message app tid)))))))))))

(defun egaf-telegram-api-jump-next-mention (client app)
  "Jump to next unread `@mention' in active conversation and clear its badge."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (egaf-telegram-api-call
     client "next_unread_mention" (list :chat_id cid)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "No unread mentions") 'info)
           (let ((tid (or (plist-get data :target_id) 0))
                 (msgs (plist-get data :messages)))
             (egaf-set app :chats
                       (mapcar (lambda (c)
                                 (if (eql (plist-get c :id) cid)
                                     (let ((cp (copy-sequence c)))
                                       (plist-put cp :unread_mentions
                                                  (max 0 (1- (or (plist-get cp :unread_mentions) 0))))
                                       cp)
                                   c))
                               (egaf-untracked (egaf-get app :chats))))
             (when (and (> tid 0) (consp msgs))
               (egaf-batch
                 (egaf-set app :messages msgs)
                 (egaf-set app :msg-limit (max 60 (length msgs)))
                 (egaf-set app :viewing-history-slice t)
                 (egaf-set app :scrolled-up t))
               (egaf-telegram-api-flash-message app tid)))))))))

(defun egaf-telegram-api-jump-next-reaction (client app)
  "Jump to next unread `♥' reaction in active conversation and clear badge."
  (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
    (egaf-telegram-api-call
     client "next_unread_reaction" (list :chat_id cid)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (egaf-telegram-api-notify app (or err "No unread reactions") 'info)
           (let ((tid (or (plist-get data :target_id) 0))
                 (msgs (plist-get data :messages)))
             (egaf-set app :chats
                       (mapcar (lambda (c)
                                 (if (eql (plist-get c :id) cid)
                                     (let ((cp (copy-sequence c)))
                                       (plist-put cp :unread_reactions
                                                  (max 0 (1- (or (plist-get cp :unread_reactions) 0))))
                                       cp)
                                   c))
                               (egaf-untracked (egaf-get app :chats))))
             (when (and (> tid 0) (consp msgs))
               (egaf-batch
                 (egaf-set app :messages msgs)
                 (egaf-set app :msg-limit (max 60 (length msgs)))
                 (egaf-set app :viewing-history-slice t)
                 (egaf-set app :scrolled-up t))
               (egaf-telegram-api-flash-message app tid)))))))))

(defun egaf-telegram-api-translate-message (client app msg &optional to-lang)
  "Translate text of MSG inline below bubble (toggles off if already shown)."
  (let* ((mid (plist-get msg :id))
         (cid (plist-get msg :chat_id))
         (cur (copy-sequence (egaf-untracked (egaf-get app :translations))))
         (existing (assq mid cur))
         (txt (string-trim (or (plist-get (plist-get msg :content) :text)
                               (plist-get msg :preview) ""))))
    (cond
     ((and existing (null to-lang))
      (egaf-set app :translations (assq-delete-all mid cur)))
     ((string-empty-p txt)
      (egaf-telegram-api-notify app "No text to translate on this message" 'warning 1.5))
     (t
      (egaf-set app :translations
                (cons (cons mid (list :loading t)) (assq-delete-all mid cur)))
      (egaf-telegram-api-call
       client "translate_text"
       (append (list :chat_id cid :message_id mid :text txt
                     :allow_external_fallback
                     (if (egaf-untracked (egaf-get app :external-translate)) t :false))
               (when to-lang (list :to_lang to-lang)))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (let ((latest (assq-delete-all
                          mid (copy-sequence (egaf-untracked (egaf-get app :translations))))))
             (if (not ok)
                 (progn
                   (egaf-set app :translations latest)
                   (egaf-telegram-api-notify app (or err "Translation failed") 'danger 2.2))
               (egaf-set app :translations
                         (cons (cons mid (list :text (plist-get data :text)
                                               :lang (plist-get data :to_lang)
                                               :provider (plist-get data :provider)))
                               latest)))))))))))

(defun egaf-telegram-api-transcribe-voice (client app msg)
  "Transcribe voice or video note MSG into text inline inside its bubble."
  (let* ((mid (plist-get msg :id))
         (cid (plist-get msg :chat_id))
         (cur (copy-sequence (egaf-untracked (egaf-get app :transcriptions))))
         (existing (assq mid cur)))
    (if (and existing (stringp (cdr existing)))
        (egaf-set app :transcriptions (assq-delete-all mid cur))
      (egaf-set app :transcriptions
                (cons (cons mid :loading) (assq-delete-all mid cur)))
      (egaf-telegram-api-call
       client "transcribe_voice"
       (list :chat_id cid :message_id mid)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (let ((latest (assq-delete-all
                          mid (copy-sequence (egaf-untracked (egaf-get app :transcriptions))))))
             (if (not ok)
                 (progn
                   (egaf-set app :transcriptions latest)
                   (egaf-telegram-api-notify app (or err "Speech recognition failed") 'warning 2.6))
               (egaf-set app :transcriptions
                         (cons (cons mid (or (plist-get data :text) "")) latest))))))))))

(defun egaf-telegram-api-open-code-block (code &optional lang)
  "Open fenced message CODE snippet in an Emacs buffer with LANG major-mode."
  (let* ((clean-l (downcase (string-trim (or lang ""))))
         (buf (get-buffer-create
               (format "*Telegram Code%s*"
                       (if (string-empty-p clean-l) "" (format ": %s" clean-l)))))
         (mode-cand
          (pcase clean-l
            ((or "elisp" "emacs-lisp" "lisp") 'emacs-lisp-mode)
            ((or "py" "python") 'python-mode)
            ((or "js" "javascript" "mjs" "ts" "typescript") 'js-mode)
            ("json" (if (fboundp 'js-json-mode) 'js-json-mode 'js-mode))
            ((or "sh" "bash" "zsh" "shell") 'sh-mode)
            ((or "rs" "rust") (if (fboundp 'rust-ts-mode) 'rust-ts-mode 'prog-mode))
            ((or "c" "h") 'c-mode)
            ((or "cpp" "c++" "cc" "cxx") 'c++-mode)
            ((or "org") 'org-mode)
            ((or "md" "markdown") (if (fboundp 'markdown-mode) 'markdown-mode 'text-mode))
            (_ 'prog-mode))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or code ""))
        (goto-char (point-min))
        (when (fboundp mode-cand)
          (ignore-errors (funcall mode-cand)))))
    (pop-to-buffer buf)))

(defun egaf-telegram-api-open-who-reacted (client app msg)
  "Open modal displaying users who added emoji reactions on MSG."
  (egaf-batch
    (egaf-set app :reaction-who-items nil)
    (egaf-set app :reaction-who-open t))
  (egaf-telegram-api-call
   client "get_message_reactions"
   (list :chat_id (plist-get msg :chat_id) :message_id (plist-get msg :id))
   (lambda (ok data _e)
     (when (and ok (egaf-live-p app))
       (egaf-set app :reaction-who-items (plist-get data :reactions))))))

(defun egaf-telegram-api-open-folder-editor (client app &optional folder-id)
  "Open Chat Folder creator (`FOLDER-ID' nil/0) or editor modal on APP."
  (let ((fid (or folder-id 0)))
    (egaf-batch
      (egaf-set app :folder-edit-id fid)
      (egaf-set app :folder-edit-title "")
      (egaf-set app :folder-inc-contacts nil)
      (egaf-set app :folder-inc-non-contacts nil)
      (egaf-set app :folder-inc-groups t)
      (egaf-set app :folder-inc-channels nil)
      (egaf-set app :folder-inc-bots nil)
      (egaf-set app :folder-exc-muted nil)
      (egaf-set app :folder-exc-read nil)
      (egaf-set app :folder-inc-cids nil)
      (egaf-set app :folder-modal-open t))
    (when (> fid 0)
      (egaf-telegram-api-call
       client "get_folder_info" (list :folder_id fid)
       (lambda (ok data _e)
         (when (and ok (egaf-live-p app))
           (egaf-batch
             (egaf-set app :folder-edit-title (or (plist-get data :title) ""))
             (egaf-set app :folder-inc-contacts (egaf-telegram-api--json-bool (plist-get data :include_contacts)))
             (egaf-set app :folder-inc-non-contacts (egaf-telegram-api--json-bool (plist-get data :include_non_contacts)))
             (egaf-set app :folder-inc-groups (egaf-telegram-api--json-bool (plist-get data :include_groups)))
             (egaf-set app :folder-inc-channels (egaf-telegram-api--json-bool (plist-get data :include_channels)))
             (egaf-set app :folder-inc-bots (egaf-telegram-api--json-bool (plist-get data :include_bots)))
             (egaf-set app :folder-exc-muted (egaf-telegram-api--json-bool (plist-get data :exclude_muted)))
             (egaf-set app :folder-exc-read (egaf-telegram-api--json-bool (plist-get data :exclude_read)))
             (egaf-set app :folder-inc-cids (plist-get data :included_chat_ids)))))))))

(defun egaf-telegram-api-save-folder (client app)
  "Persist new or edited TDLib Chat Folder from folder modal state."
  (let ((fid (or (egaf-untracked (egaf-get app :folder-edit-id)) 0))
        (title (string-trim (or (egaf-untracked (egaf-get app :folder-edit-title)) ""))))
    (if (string-empty-p title)
        (egaf-telegram-api-notify app "Enter a folder name (up to 12 chars)" 'warning 1.8)
      (egaf-telegram-api-call
       client "save_folder"
       (list :folder_id fid
             :title title
             :included_chat_ids (vconcat (egaf-untracked (egaf-get app :folder-inc-cids)))
             :include_contacts (if (egaf-untracked (egaf-get app :folder-inc-contacts)) t :false)
             :include_non_contacts (if (egaf-untracked (egaf-get app :folder-inc-non-contacts)) t :false)
             :include_groups (if (egaf-untracked (egaf-get app :folder-inc-groups)) t :false)
             :include_channels (if (egaf-untracked (egaf-get app :folder-inc-channels)) t :false)
             :include_bots (if (egaf-untracked (egaf-get app :folder-inc-bots)) t :false)
             :exclude_muted (if (egaf-untracked (egaf-get app :folder-exc-muted)) t :false)
             :exclude_read (if (egaf-untracked (egaf-get app :folder-exc-read)) t :false))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if (not ok)
               (egaf-telegram-api-notify app (or err "Failed to save folder") 'danger)
             (egaf-set app :folder-modal-open nil)
             (egaf-telegram-api--apply-chats-snapshot app data)
             (egaf-telegram-api-notify app "Chat folder saved" 'success 1.6))))))))

(defun egaf-telegram-api-delete-folder (client app folder-id)
  "Delete TDLib Chat Folder FOLDER-ID (without leaving its chats)."
  (egaf-telegram-api-call
   client "delete_folder" (list :folder_id folder-id)
   (lambda (ok data err)
     (when (egaf-live-p app)
       (if (not ok)
           (egaf-telegram-api-notify app (or err "Failed to delete folder") 'danger)
         (when (equal (egaf-untracked (egaf-get app :active-folder))
                      (format "folder:%s" folder-id))
           (egaf-set app :active-folder "main"))
         (egaf-telegram-api--apply-chats-snapshot app data)
         (egaf-telegram-api-notify app "Folder deleted" 'info 1.6))))))

(defun egaf-telegram-api-apply-proxy (client app &optional ping-only)
  "Apply custom proxy parameters on APP and measure round-trip latency."
  (let* ((mode (or (egaf-untracked (egaf-get app :proxy-mode)) "direct"))
         (srv (string-trim (or (egaf-untracked (egaf-get app :proxy-server)) "127.0.0.1")))
         (pstr (string-trim (or (egaf-untracked (egaf-get app :proxy-port-str)) "7890")))
         (prt (let ((n (string-to-number pstr))) (if (> n 0) n 7890)))
         (usr (string-trim (or (egaf-untracked (egaf-get app :proxy-username)) "")))
         (pwd (or (egaf-untracked (egaf-get app :proxy-password)) ""))
         (sec (string-trim (or (egaf-untracked (egaf-get app :proxy-secret)) ""))))
    (egaf-batch
      (egaf-set app :proxy-server (if (string-empty-p srv) "127.0.0.1" srv))
      (egaf-set app :proxy-port prt)
      (egaf-set app :proxy-port-str (number-to-string prt))
      (egaf-set app :proxy-latency "Pinging…"))
    (unless ping-only
      (egaf-telegram-api-save-settings app))
    (egaf-telegram-api-call
     client (if ping-only "ping_proxy" "set_proxy")
     (list :mode mode :server srv :port prt
           :username usr :password pwd :secret sec)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if (not ok)
             (progn
               (egaf-set app :proxy-latency "Unreachable")
               (egaf-telegram-api-notify app (or err "Proxy connection failed") 'danger 2.2))
           (let ((lat (plist-get data :latency_ms)))
             (egaf-set app :proxy-latency
                       (if (and (numberp lat) (> lat 0))
                           (format "%.1f ms" lat)
                         "Connected"))
             (egaf-telegram-api-notify
              app (if (and (numberp lat) (> lat 0))
                      (format "Proxy ready (%.1f ms)" lat)
                    "Connection settings applied")
              'success 1.6))))))))

(defun egaf-telegram-api-refresh-storage-stats (client app)
  "Fetch TDLib media cache & database size statistics into APP."
  (egaf-telegram-api-call
   client "get_storage_stats" nil
   (lambda (ok data _e)
     (when (and ok (egaf-live-p app))
       (egaf-set app :storage-stats data)))))

(defun egaf-telegram-api-clear-media-cache (client app)
  "Run TDLib `optimizeStorage' and clear local Elisp media caches."
  (egaf-telegram-api-call
   client "optimize_storage" nil
   (lambda (ok data err)
     (when (egaf-live-p app)
       (if (not ok)
           (egaf-telegram-api-notify app (or err "Storage cleanup failed") 'danger)
         (clrhash egaf-telegram-api--file-cache)
         (dolist (a (egaf-telegram-api--live-apps client))
           (when (hash-table-p (egaf-app-file-cache a))
             (clrhash (egaf-app-file-cache a))))
         (clrhash (egaf-telegram-client-chat-cache client))
         (egaf-set app :storage-stats data)
         (when-let* ((cid (egaf-untracked (egaf-get app :active-chat-id))))
           (egaf-telegram-api-select-chat
            client app cid (egaf-untracked (egaf-get app :active-topic-id))))
         (egaf-telegram-api-notify
          app (format "Cleared media cache (remaining: %s)"
                      (egaf-telegram-api-format-bytes (plist-get data :files_size)))
          'success 2.2))))))

(defun egaf-telegram-api-open-active-sessions (client app)
  "Open Active Devices (`getActiveSessions') manager modal on APP."
  (egaf-batch
    (egaf-set app :active-sessions nil)
    (egaf-set app :sessions-modal-open t))
  (egaf-telegram-api-call
   client "get_active_sessions" nil
   (lambda (ok data _e)
     (when (and ok (egaf-live-p app))
       (egaf-set app :active-sessions (plist-get data :sessions))))))

(defun egaf-telegram-api-search-in-chat (client app query)
  "Search messages matching QUERY inside active conversation."
  (let ((cid (egaf-untracked (egaf-get app :active-chat-id)))
        (q (string-trim (or query ""))))
    (egaf-set app :chat-search-query query)
    (if (or (null cid) (string-empty-p q))
        (egaf-set app :chat-search-hits nil)
      (egaf-telegram-api-call
       client "search_chat_messages"
       (list :chat_id cid :query q :filter "empty" :limit 30)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((hits (plist-get data :messages)))
             (egaf-batch
               (egaf-set app :chat-search-hits hits)
               (egaf-set app :chat-search-idx 0))
             (when hits
               (egaf-telegram-api-flash-message app (plist-get (car hits) :id))))))))))

(defun egaf-telegram-api-step-chat-search (app delta)
  "Move in-conversation search hit cursor on APP by DELTA steps."
  (let* ((hits (egaf-untracked (egaf-get app :chat-search-hits)))
         (n (length hits)))
    (when (> n 0)
      (let* ((cur (or (egaf-untracked (egaf-get app :chat-search-idx)) 0))
             (nxt (mod (+ cur delta) n))
             (mid (plist-get (nth nxt hits) :id)))
        (egaf-set app :chat-search-idx nxt)
        (when mid
          (egaf-telegram-api-flash-message app mid))))))

;;;; Full-Screen Cinema Media Gallery & 24 FPS In-Emacs GPU Video Engine

(defun egaf-telegram-api-collect-media-entries (messages)
  "Flatten all photo, video, GIF, video_note, and album tiles in MESSAGES."
  (let ((entries nil)
        (seen (make-hash-table :test #'equal)))
    (dolist (m messages)
      (let* ((mid (plist-get m :id))
             (cnt (plist-get m :content))
             (kind (plist-get cnt :kind))
             (sender (or (plist-get m :sender_name) "Telegram"))
             (date (or (plist-get m :date) 0))
             (cap (or (plist-get cnt :text) "")))
        (cond
         ((equal kind "album")
          (cl-loop for it in (plist-get cnt :items)
                   for idx from 0
                   for sub-mid = (or (plist-get it :message_id) mid)
                   for k = (format "%s:%d" sub-mid idx)
                   unless (gethash k seen)
                   do (puthash k t seen)
                   (push (list :key k
                               :msg-id sub-mid
                               :parent-id mid
                               :album-idx idx
                               :kind (or (plist-get it :kind) "photo")
                               :item it
                               :message m
                               :sender sender
                               :date date
                               :caption cap)
                         entries)))
         ((member kind '("photo" "video" "animation" "video_note"))
          (let ((k (format "%s:0" mid)))
            (unless (gethash k seen)
              (puthash k t seen)
              (push (list :key k
                          :msg-id mid
                          :parent-id mid
                          :album-idx 0
                          :kind kind
                          :item cnt
                          :message m
                          :sender sender
                          :date date
                          :caption cap)
                    entries)))))))
    (nreverse entries)))

(defun egaf-telegram-api-stop-video (client &optional app cleanup-dir)
  "Stop any running 24 FPS video frame streamer & audio companion on CLIENT."
  (setf (egaf-telegram-client-video-pending-fid client) nil
        (egaf-telegram-client-video-buf client) "")
  (when (process-live-p (egaf-telegram-client-video-proc client))
    (ignore-errors (delete-process (egaf-telegram-client-video-proc client))))
  (setf (egaf-telegram-client-video-proc client) nil)
  (when (process-live-p (egaf-telegram-client-video-audio-proc client))
    (ignore-errors (delete-process (egaf-telegram-client-video-audio-proc client))))
  (setf (egaf-telegram-client-video-audio-proc client) nil)
  (when (and cleanup-dir
             (stringp (egaf-telegram-client-video-tmp-dir client))
             (file-directory-p (egaf-telegram-client-video-tmp-dir client)))
    (ignore-errors
      (delete-directory (egaf-telegram-client-video-tmp-dir client) t))
    (setf (egaf-telegram-client-video-tmp-dir client) nil))
  (when (and app (egaf-live-p app))
    (egaf-batch
      (egaf-set app :media-video-playing nil)
      (unless cleanup-dir
        (egaf-set app :media-video-pos 0.0)))))

(defun egaf-telegram-api-close-media-viewer (app)
  "Stop active video playback and close the Fullscreen Cinema Media Gallery."
  (when (egaf-live-p app)
    (when-let* ((cl (egaf-untracked (egaf-get app :client))))
      (egaf-telegram-api-stop-video cl app t))
    (egaf-batch
      (egaf-set app :media-open nil)
      (egaf-set app :media-video-frame "")
      (egaf-set app :media-video-pos 0.0)
      (egaf-set app :lightbox-msg nil)
      (egaf-set app :lightbox-items nil))))

(cl-defun egaf-telegram-api-start-video (client app file-path &key (start 0.0) speed loop muted)
  "Start 24 FPS GPU frame stream + synchronized audio for FILE-PATH from START."
  (when (egaf-live-p app)
    (egaf-telegram-api-stop-voice client app)
    (egaf-telegram-api-stop-video client nil nil)
    (let* ((spd (float (or speed (egaf-untracked (egaf-get app :media-video-speed)) 1.0)))
           (loop-p (if (null loop) (egaf-untracked (egaf-get app :media-video-loop)) loop))
           (mute-p (if (null muted) (egaf-untracked (egaf-get app :media-video-muted)) muted))
           (py (egaf-telegram-api--python-executable))
           (script (egaf-telegram-api--video-stream-script))
           (ffmpeg (egaf-telegram-api--ffmpeg-executable))
           (tmp-dir (or (egaf-telegram-client-video-tmp-dir client)
                        (make-temp-file (format "egaf-tg-vid-%d-" (emacs-pid)) t))))
      (setf (egaf-telegram-client-video-tmp-dir client) tmp-dir
            (egaf-telegram-client-video-file-path client) file-path)
      (egaf-batch
        (egaf-set app :media-video-pos (float start))
        (egaf-set app :media-video-speed spd)
        (egaf-set app :media-video-loop (and loop-p t))
        (egaf-set app :media-video-muted (and mute-p t))
        (egaf-set app :media-video-playing t))
      (when (and (not noninteractive)
                 (not (eq egfx-default-backend 'mock))
                 (stringp file-path)
                 (file-exists-p file-path))
        (if (not (and py script ffmpeg))
            (progn
              (egaf-set app :media-video-playing nil)
              (egaf-telegram-api-notify app "ffmpeg not found; press x to open externally" 'warning 2.2))
          ;; 1. Spawn 24 FPS GPU JPEG ring streamer
          (let ((vproc
                 (make-process
                  :name "egaf-tg-video-frames"
                  :buffer nil
                  :noquery t
                  :connection-type 'pipe
                  :command (append (list py script
                                         "--input" (expand-file-name file-path)
                                         "--out-dir" tmp-dir
                                         "--start" (format "%.3f" (float start))
                                         "--speed" (format "%.3f" spd)
                                         "--fps" "24"
                                         "--max-w" "1280")
                                   (when loop-p (list "--loop")))
                  :filter
                  (lambda (proc chunk)
                    (when (and (eq proc (egaf-telegram-client-video-proc client))
                               (egaf-live-p app))
                      (let* ((acc (concat (egaf-telegram-client-video-buf client) chunk))
                             (lines (split-string acc "\n"))
                             (rem (car (last lines)))
                             (complete (butlast lines))
                             (latest-frame nil))
                        (setf (egaf-telegram-client-video-buf client) (or rem ""))
                        (dolist (ln complete)
                          (cond
                           ((string-prefix-p "META " ln)
                            (let ((parts (split-string (substring ln 5) " " t)))
                              (when (>= (length parts) 3)
                                (let ((d (string-to-number (nth 0 parts)))
                                      (w (string-to-number (nth 1 parts)))
                                      (h (string-to-number (nth 2 parts))))
                                  (egaf-batch
                                    (when (> d 0) (egaf-set app :media-video-dur d))
                                    (when (> w 0) (egaf-set app :media-video-w w))
                                    (when (> h 0) (egaf-set app :media-video-h h)))))))
                           ((string-prefix-p "FRAME " ln)
                            (setq latest-frame ln))
                           ((string= (string-trim ln) "EOF")
                            (egaf-set app :media-video-playing nil))))
                        ;; Coalesce burst lines to the newest frame for zero-backlog 24 FPS!
                        (when latest-frame
                          (when (string-match
                                 "\\`FRAME \\([0-9.]+\\) \\([0-9]+\\) \\([0-9]+\\) \\(.+\\)\\'"
                                 (string-trim-right latest-frame))
                            (let ((pos (string-to-number (match-string 1 latest-frame)))
                                  (fw (string-to-number (match-string 2 latest-frame)))
                                  (fh (string-to-number (match-string 3 latest-frame)))
                                  (fpath (match-string 4 latest-frame))
                                  (prev-f (egaf-untracked (egaf-get app :media-video-frame))))
                              (when (and (stringp prev-f)
                                         (not (string-empty-p prev-f))
                                         (not (equal prev-f fpath)))
                                (remhash prev-f egaf-telegram-api--file-cache)
                                (when (hash-table-p (egaf-app-file-cache app))
                                  (remhash prev-f (egaf-app-file-cache app))))
                              (puthash fpath t egaf-telegram-api--file-cache)
                              (when (hash-table-p (egaf-app-file-cache app))
                                (puthash fpath t (egaf-app-file-cache app)))
                              (egaf-batch
                                (egaf-set app :media-video-frame fpath)
                                (egaf-set app :media-video-pos pos)
                                (when (> fw 0) (egaf-set app :media-video-w fw))
                                (when (> fh 0) (egaf-set app :media-video-h fh)))))))))
                  :sentinel
                  (lambda (proc _ev)
                    (when (and (eq proc (egaf-telegram-client-video-proc client))
                               (memq (process-status proc) '(exit signal failed))
                               (egaf-live-p app))
                      (egaf-set app :media-video-playing nil))))))
            (setf (egaf-telegram-client-video-proc client) vproc))
          ;; 2. Spawn synchronized audio companion (unless muted or globally muted)
          (unless (or mute-p (bound-and-true-p egfx-audio-muted))
            (cond
             ((egaf-telegram-api--mpv-executable)
              (let ((mpv (egaf-telegram-api--mpv-executable)))
                (setf (egaf-telegram-client-video-audio-proc client)
                      (make-process
                       :name "egaf-tg-video-audio"
                       :buffer nil
                       :noquery t
                       :command (append (list mpv "--no-video" "--really-quiet"
                                              (format "--start=%.3f" (float start))
                                              (format "--speed=%.3f" spd))
                                        (when loop-p (list "--loop-file=inf"))
                                        (list (expand-file-name file-path)))
                       :sentinel #'ignore))))
             ((egaf-telegram-api--ffplay-executable)
              (let ((ffplay (egaf-telegram-api--ffplay-executable)))
                (setf (egaf-telegram-client-video-audio-proc client)
                      (make-process
                       :name "egaf-tg-video-audio"
                       :buffer nil
                       :noquery t
                       :command (append (list ffplay "-nodisp" "-autoexit" "-loglevel" "quiet"
                                              "-ss" (format "%.3f" (float start)))
                                        (when (> (abs (- spd 1.0)) 0.02)
                                          (list "-af" (format "atempo=%.3f" spd)))
                                        (when loop-p (list "-loop" "0"))
                                        (list (expand-file-name file-path)))
                       :sentinel #'ignore)))))))))))

(defun egaf-telegram-api--activate-media-entry (client app entry)
  "Activate media gallery ENTRY (photo or video/GIF/video_note) inside viewer."
  (egaf-telegram-api-stop-video client app nil)
  (let* ((it (plist-get entry :item))
         (kind (plist-get entry :kind))
         (is-vid (member kind '("video" "animation" "video_note")))
         (dur (float (or (plist-get it :duration) 0)))
         (w (or (plist-get it :width) 800))
         (h (or (plist-get it :height) 600))
         (fobj (plist-get it :file))
         (fid (and (consp fobj) (plist-get fobj :file_id)))
         (fpath (and (consp fobj) (plist-get fobj :path)))
         (completed (and (consp fobj)
                         (egaf-telegram-api--json-bool (plist-get fobj :completed))
                         (or (egaf-telegram-client-mock-p client)
                             (egaf-telegram-client-demo-p client)
                             noninteractive
                             (eq egfx-default-backend 'mock)
                             (and (stringp fpath) (not (string-empty-p fpath))
                                  (file-exists-p fpath))))))
    (egaf-batch
      (egaf-set app :media-zoom 1.0)
      (egaf-set app :media-rotation 0.0)
      (egaf-set app :media-pan-x 0.0)
      (egaf-set app :media-pan-y 0.0)
      (egaf-set app :media-video-frame "")
      (egaf-set app :media-video-pos 0.0)
      (egaf-set app :media-video-dur dur)
      (egaf-set app :media-video-w w)
      (egaf-set app :media-video-h h)
      (egaf-set app :media-video-loop (member kind '("animation" "video_note"))))
    (cond
     ((and is-vid completed)
      (egaf-telegram-api-start-video
       client app (or fpath "")
       :start 0.0
       :loop (member kind '("animation" "video_note"))))
     ((and (not completed) (integerp fid) (> fid 0)
           (not (egaf-telegram-client-mock-p client))
           (not (egaf-telegram-client-demo-p client)))
      (setf (egaf-telegram-client-video-pending-fid client) fid)
      (egaf-telegram-api-call client "download_file" (list :file_id fid) nil)))))

(defun egaf-telegram-api-open-media-viewer (client app msg &optional album-idx)
  "Open Full-Viewport Cinema Media Gallery at MSG (and optional ALBUM-IDX)."
  (when (and msg (equal (plist-get (plist-get msg :content) :kind) "video_note"))
    (egaf-telegram-api-call
     client "open_message_content"
     (list :chat_id (plist-get msg :chat_id) :message_id (plist-get msg :id))
     nil))
  (let* ((aidx (or album-idx 0))
         (local-entries (egaf-telegram-api-collect-media-entries
                         (or (egaf-untracked (egaf-get app :messages)) (list msg))))
         (entries (if (null local-entries)
                      (egaf-telegram-api-collect-media-entries (list msg))
                    local-entries))
         (mid (plist-get msg :id))
         (cnt (plist-get msg :content))
         (target-sub-id (if (and (equal (plist-get cnt :kind) "album")
                                 (< aidx (length (plist-get cnt :items))))
                            (or (plist-get (nth aidx (plist-get cnt :items)) :message_id) mid)
                          mid))
         (idx (or (cl-position-if
                   (lambda (e)
                     (or (and (eql (plist-get e :parent-id) mid)
                              (= (or (plist-get e :album-idx) 0) aidx))
                         (eql (plist-get e :msg-id) target-sub-id)))
                   entries)
                  0))
         (entry (nth idx entries)))
    (when entry
      (egaf-batch
        (egaf-set app :media-items entries)
        (egaf-set app :media-idx idx)
        (egaf-set app :media-open t)
        (egaf-set app :lightbox-msg msg)
        (egaf-set app :lightbox-idx idx))
      (egaf-telegram-api--activate-media-entry client app entry)
      ;; Expand gallery asynchronously across the entire conversation's shared media!
      (when-let* ((cid (plist-get msg :chat_id)))
        (let ((active-key (plist-get entry :key)))
          (egaf-telegram-api-call
           client "get_chat_media" (list :chat_id cid :limit 60)
           (lambda (ok data _err)
             (when (and ok (egaf-live-p app)
                        (egaf-untracked (egaf-get app :media-open)))
               (let* ((remote-entries (egaf-telegram-api-collect-media-entries
                                       (plist-get data :messages)))
                      (cur-entries (egaf-untracked (egaf-get app :media-items)))
                      (seen (make-hash-table :test #'equal))
                      (merged nil))
                 (dolist (e (append remote-entries cur-entries))
                   (let ((emid (plist-get e :msg-id)))
                     (unless (gethash emid seen)
                       (puthash emid t seen)
                       (push e merged))))
                 (setq merged
                       (sort (nreverse merged)
                             (lambda (a b)
                               (let ((da (or (plist-get a :date) 0))
                                     (db (or (plist-get b :date) 0)))
                                 (if (/= da db)
                                     (< da db)
                                   (< (or (plist-get a :msg-id) 0)
                                      (or (plist-get b :msg-id) 0)))))))
                 (when (> (length merged) (length cur-entries))
                   (let ((new-idx (or (cl-position-if
                                       (lambda (e)
                                         (or (equal (plist-get e :key) active-key)
                                             (eql (plist-get e :msg-id) target-sub-id)))
                                       merged)
                                      0)))
                     (egaf-batch
                       (egaf-set app :media-items merged)
                       (egaf-set app :media-idx new-idx)))))))))))))

(defun egaf-telegram-api-media-step (client app delta)
  "Navigate Fullscreen Media Gallery by DELTA items (`-1' prev, `+1' next)."
  (let* ((items (egaf-untracked (egaf-get app :media-items)))
         (n (length items)))
    (when (> n 1)
      (let* ((cur (or (egaf-untracked (egaf-get app :media-idx)) 0))
             (nxt (mod (+ cur delta) n))
             (entry (nth nxt items)))
        (egaf-set app :media-idx nxt)
        (egaf-telegram-api--activate-media-entry client app entry)))))

(defun egaf-telegram-api-media-jump (client app idx)
  "Jump Fullscreen Media Gallery directly to thumbnail index IDX."
  (let* ((items (egaf-untracked (egaf-get app :media-items)))
         (n (length items)))
    (when (and (>= idx 0) (< idx n))
      (egaf-set app :media-idx idx)
      (egaf-telegram-api--activate-media-entry client app (nth idx items)))))

(defun egaf-telegram-api-media-zoom (app delta-or-reset)
  "Adjust Fullscreen Media Gallery zoom by DELTA-OR-RESET (`0' resets 1.0)."
  (if (equal delta-or-reset 0)
      (egaf-batch
        (egaf-set app :media-zoom 1.0)
        (egaf-set app :media-pan-x 0.0)
        (egaf-set app :media-pan-y 0.0))
    (let* ((cur (float (or (egaf-untracked (egaf-get app :media-zoom)) 1.0)))
           (nxt (max 0.5 (min 4.0 (+ cur (float delta-or-reset))))))
      (egaf-batch
        (egaf-set app :media-zoom nxt)
        (when (<= nxt 1.02)
          (egaf-set app :media-pan-x 0.0)
          (egaf-set app :media-pan-y 0.0))))))

(defun egaf-telegram-api-media-rotate (app)
  "Rotate active image/video in Fullscreen Media Gallery by `90' degrees."
  (let ((cur (round (or (egaf-untracked (egaf-get app :media-rotation)) 0.0))))
    (egaf-set app :media-rotation (float (mod (+ cur 90) 360)))))

(defun egaf-telegram-api-video-toggle-play (client app)
  "Toggle Play / Pause on active video in Fullscreen Media Gallery (`SPC')."
  (let* ((items (egaf-untracked (egaf-get app :media-items)))
         (idx (or (egaf-untracked (egaf-get app :media-idx)) 0))
         (entry (and (< idx (length items)) (nth idx items)))
         (it (plist-get entry :item))
         (kind (plist-get entry :kind))
         (fobj (plist-get it :file))
         (fpath (or (and (consp fobj) (plist-get fobj :path))
                    (egaf-telegram-client-video-file-path client))))
    (when (member kind '("video" "animation" "video_note"))
      (if (egaf-untracked (egaf-get app :media-video-playing))
          (egaf-telegram-api-stop-video client app nil)
        (let* ((dur (float (or (egaf-untracked (egaf-get app :media-video-dur)) 0.0)))
               (pos (float (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0)))
               (resume-at (if (and (> dur 0.5) (>= pos (- dur 0.3))) 0.0 pos)))
          (egaf-telegram-api-start-video
           client app (or fpath "")
           :start resume-at
           :loop (egaf-untracked (egaf-get app :media-video-loop))))))))

(defun egaf-telegram-api-video-seek (client app target-sec)
  "Seek active video in Fullscreen Media Gallery to TARGET-SEC."
  (let* ((dur (max 0.1 (float (or (egaf-untracked (egaf-get app :media-video-dur)) 10.0))))
         (clamped (max 0.0 (min (- dur 0.05) (float target-sec))))
         (was-playing (egaf-untracked (egaf-get app :media-video-playing)))
         (fpath (egaf-telegram-client-video-file-path client)))
    (egaf-set app :media-video-pos clamped)
    (when (or was-playing (and (stringp fpath) (not (string-empty-p fpath))))
      (egaf-telegram-api-start-video
       client app (or fpath "")
       :start clamped
       :loop (egaf-untracked (egaf-get app :media-video-loop))))))

(defun egaf-telegram-api-video-toggle-mute (client app)
  "Toggle audio mute on active video (`m')."
  (let ((next (not (egaf-untracked (egaf-get app :media-video-muted)))))
    (egaf-set app :media-video-muted next)
    (when (egaf-untracked (egaf-get app :media-video-playing))
      (egaf-telegram-api-start-video
       client app (or (egaf-telegram-client-video-file-path client) "")
       :start (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0)
       :muted next))))

(defun egaf-telegram-api-video-cycle-speed (client app)
  "Cycle video playback speed across `1.0x -> 1.25x -> 1.5x -> 2.0x' (`v')."
  (let* ((speeds '(1.0 1.25 1.5 2.0))
         (cur (float (or (egaf-untracked (egaf-get app :media-video-speed)) 1.0)))
         (idx (or (cl-position cur speeds :test (lambda (a b) (< (abs (- a b)) 0.05))) 0))
         (nxt (nth (mod (1+ idx) (length speeds)) speeds)))
    (egaf-set app :media-video-speed nxt)
    (when (egaf-untracked (egaf-get app :media-video-playing))
      (egaf-telegram-api-start-video
       client app (or (egaf-telegram-client-video-file-path client) "")
       :start (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0)
       :speed nxt))))

(defun egaf-telegram-api-video-toggle-loop (client app)
  "Toggle continuous loop on active video (`l')."
  (let ((next (not (egaf-untracked (egaf-get app :media-video-loop)))))
    (egaf-set app :media-video-loop next)
    (when (egaf-untracked (egaf-get app :media-video-playing))
      (egaf-telegram-api-start-video
       client app (or (egaf-telegram-client-video-file-path client) "")
       :start (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0)
       :loop next))))

(defun egaf-telegram-api--current-media-path (app)
  "Return local file path for active item in Fullscreen Media Gallery."
  (let* ((items (egaf-untracked (egaf-get app :media-items)))
         (idx (or (egaf-untracked (egaf-get app :media-idx)) 0))
         (entry (and (< idx (length items)) (nth idx items)))
         (it (plist-get entry :item))
         (fobj (plist-get it :file))
         (tobj (plist-get it :thumb)))
    (or (and (consp fobj) (egaf-telegram-api-file-exists-p (plist-get fobj :path))
             (plist-get fobj :path))
        (and (consp tobj) (egaf-telegram-api-file-exists-p (plist-get tobj :path))
             (plist-get tobj :path)))))

(defun egaf-telegram-api-media-save (app)
  "Save currently viewed photo or video to `~/Downloads/'."
  (let ((src (egaf-telegram-api--current-media-path app)))
    (if (not (and (stringp src) (file-exists-p src)))
        (egaf-telegram-api-notify app "Media is still downloading…" 'info 1.6)
      (let* ((dl-dir (expand-file-name "~/Downloads"))
             (ext (or (file-name-extension src) "jpg"))
             (dst (expand-file-name
                   (format "telegram-%s.%s"
                           (format-time-string "%Y%m%d-%H%M%S") ext)
                   dl-dir)))
        (make-directory dl-dir t)
        (copy-file src dst t)
        (egaf-telegram-api-notify app (format "Saved to %s" dst) 'success 2.4)))))

(defun egaf-telegram-api-media-copy (app)
  "Copy currently viewed image or media path to clipboard asynchronously."
  (let ((src (egaf-telegram-api--current-media-path app)))
    (if (not (and (stringp src) (file-exists-p src)))
        (egaf-telegram-api-notify app "Media is still downloading…" 'info 1.6)
      (kill-new src)
      (let ((ext (downcase (or (file-name-extension src) ""))))
        (when (and (not noninteractive)
                   (not (eq egfx-default-backend 'mock))
                   (eq system-type 'darwin)
                   (member ext '("jpg" "jpeg" "png")))
          (let ((cls (if (equal ext "png") "«class PNGf»" "JPEG picture")))
            (egaf-process-run
             (list "osascript" "-e"
                   (format "set the clipboard to (read (POSIX file %S) as %s)"
                           (expand-file-name src) cls))
             :name "egaf-tg-clip-copy"
             :timeout 3.0))))
      (egaf-telegram-api-notify app "Copied media to clipboard" 'success 1.6))))

(defun egaf-telegram-api-media-open-external (client app)
  "Open active video/photo in standalone external `mpv' or OS viewer."
  (let ((src (egaf-telegram-api--current-media-path app)))
    (if (not (and (stringp src) (file-exists-p src)))
        (egaf-telegram-api-notify app "Media is still downloading…" 'info 1.6)
      (egaf-telegram-api-stop-video client app nil)
      (if-let* ((mpv (egaf-telegram-api--mpv-executable)))
          (start-process "egaf-tg-ext-mpv" nil mpv "--force-window=immediate" src)
        (browse-url-of-file src)))))

(defun egaf-telegram-api--copy-to-downloads (src-path &optional preferred-name)
  "Copy existing file SRC-PATH into `~/Downloads/' using PREFERRED-NAME."
  (when (and (stringp src-path) (file-exists-p src-path))
    (let* ((dl-dir (expand-file-name "~/Downloads"))
           (raw-name (file-name-nondirectory
                      (if (and (stringp preferred-name)
                               (not (string-empty-p (string-trim preferred-name))))
                          preferred-name
                        (format "telegram-%s.%s"
                                (format-time-string "%Y%m%d-%H%M%S")
                                (or (file-name-extension src-path) "bin")))))
           (base (file-name-sans-extension raw-name))
           (ext (file-name-extension raw-name))
           (dst (expand-file-name raw-name dl-dir))
           (seq 1))
      (make-directory dl-dir t)
      (while (file-exists-p dst)
        (setq dst (expand-file-name
                   (if ext
                       (format "%s-%d.%s" base seq ext)
                     (format "%s-%d" base seq))
                   dl-dir)
              seq (1+ seq)))
      (copy-file src-path dst t)
      dst)))

(defun egaf-telegram-api-save-message-file (client app msg)
  "Save attachment or media from MSG into `~/Downloads/'."
  (let* ((cnt (plist-get msg :content))
         (kind (plist-get cnt :kind))
         (primary (if (equal kind "album")
                      (car (plist-get cnt :items))
                    cnt))
         (fobj (or (plist-get primary :file) (plist-get primary :thumb)))
         (fid (and (consp fobj) (plist-get fobj :file_id)))
         (fpath (and (consp fobj) (plist-get fobj :path)))
         (pref (or (plist-get primary :file_name)
                   (and (stringp fpath) (not (string-empty-p fpath))
                        (file-name-nondirectory fpath))
                   (format "telegram-%s-%s.%s"
                           (or (plist-get msg :id) "file")
                           (format-time-string "%H%M%S")
                           (pcase kind
                             ("photo" "jpg")
                             ("video" "mp4")
                             ("animation" "mp4")
                             ("voice" "ogg")
                             ("audio" "mp3")
                             (_ "bin"))))))
    (cond
     ((and (stringp fpath) (not (string-empty-p fpath)) (file-exists-p fpath))
      (when-let* ((dst (egaf-telegram-api--copy-to-downloads fpath pref)))
        (egaf-telegram-api-notify
         app (format "Saved to %s" (abbreviate-file-name dst)) 'success 2.4)))
     ((and (integerp fid) (> fid 0)
           (not (egaf-telegram-client-mock-p client))
           (not (egaf-telegram-client-demo-p client)))
      (puthash fid pref (egaf-telegram-client-file-save-pending client))
      (egaf-telegram-api-notify
       app (format "Downloading %s to ~/Downloads…" pref) 'info 1.8)
      (egaf-telegram-api-call client "download_file" (list :file_id fid) nil))
     (t
      (egaf-telegram-api-notify app "No downloadable file on this message" 'warning 1.6)))))

(defun egaf-telegram-api--open-local-document (fpath)
  "Open local file FPATH in Emacs (text/source) or OS viewer (binaries)."
  (let ((ext (downcase (or (file-name-extension fpath) ""))))
    (cond
     ((or noninteractive (eq egfx-default-backend 'mock))
      (find-file-other-window fpath))
     ((or (and (equal ext "pdf") (not (fboundp 'pdf-view-mode)))
          (member ext '("zip" "tar" "gz" "tgz" "bz2" "xz" "7z" "rar"
                        "dmg" "pkg" "exe" "msi" "apk" "ipa"
                        "doc" "docx" "xls" "xlsx" "ppt" "pptx"
                        "pages" "numbers" "key" "Sketch"
                        "mp4" "mov" "mkv" "webm" "mp3" "m4a" "flac" "wav")))
      (cond
       ((eq system-type 'darwin)
        (start-process "egaf-tg-open-doc" nil "open" (expand-file-name fpath)))
       ((and (eq system-type 'windows-nt) (fboundp 'w32-shell-execute))
        (w32-shell-execute "open" (expand-file-name fpath)))
       ((executable-find "xdg-open")
        (start-process "egaf-tg-open-doc" nil "xdg-open" (expand-file-name fpath)))
       (t
        (browse-url-of-file fpath))))
     (t
      (find-file-other-window fpath)))))

(defun egaf-telegram-api-download-or-open (client app msg &optional album-idx)
  "Open photo/video/GIF in Fullscreen Gallery, play voice, or download doc."
  (let* ((cnt (plist-get msg :content))
         (kind (plist-get cnt :kind)))
    (cond
     ((member kind '("photo" "video" "animation" "video_note" "album"))
      (egaf-telegram-api-open-media-viewer client app msg album-idx))
     ((member kind '("voice" "audio"))
      (let* ((fobj (plist-get cnt :file))
             (fid (and (consp fobj) (plist-get fobj :file_id)))
             (fpath (and (consp fobj) (plist-get fobj :path)))
             (done (and (consp fobj) (egaf-telegram-api--json-bool (plist-get fobj :completed)))))
        (if (or done
                (egaf-telegram-client-mock-p client)
                (egaf-telegram-client-demo-p client)
                (and (stringp fpath) (not (string-empty-p fpath)) (file-exists-p fpath)))
            (egaf-telegram-api-toggle-voice client app msg)
          (when (and (integerp fid) (> fid 0))
            (setf (egaf-telegram-client-voice-pending-fid client) fid
                  (egaf-telegram-client-voice-pending-msg client) msg)
            (egaf-telegram-api-notify app "Downloading voice message…" 'info 1.4)
            (egaf-telegram-api-call client "download_file" (list :file_id fid) nil)))))
     (t
      (let* ((fobj (or (plist-get cnt :file) (plist-get cnt :thumb)))
             (fid (and (consp fobj) (plist-get fobj :file_id)))
             (fpath (and (consp fobj) (plist-get fobj :path)))
             (completed (and (consp fobj) (egaf-telegram-api--json-bool (plist-get fobj :completed)))))
        (cond
         ((and completed (stringp fpath) (not (string-empty-p fpath)) (file-exists-p fpath))
          (egaf-telegram-api--open-local-document fpath))
         ((and (integerp fid) (> fid 0)
               (not (egaf-telegram-client-mock-p client))
               (not (egaf-telegram-client-demo-p client)))
          (egaf-telegram-api-notify
           app (format "Downloading %s…" (or (plist-get cnt :file_name) "file")) 'info 1.6)
          (egaf-telegram-api-call client "download_file" (list :file_id fid) nil))
         (t
          (egaf-telegram-api-notify
           app (format "Attachment: %s" (or (plist-get cnt :file_name) "File")) 'info))))))))

;;;; Non-Blocking Voice Note & Audio Player (`mpv` + Timer Progress)

(defun egaf-telegram-api-stop-voice (client &optional app)
  "Stop any playing voice or audio message on CLIENT."
  (when (timerp (egaf-telegram-client-voice-timer client))
    (ignore-errors (cancel-timer (egaf-telegram-client-voice-timer client)))
    (setf (egaf-telegram-client-voice-timer client) nil))
  (when (process-live-p (egaf-telegram-client-mpv-proc client))
    (ignore-errors (delete-process (egaf-telegram-client-mpv-proc client))))
  (setf (egaf-telegram-client-mpv-proc client) nil)
  (when (and app (egaf-live-p app))
    (egaf-batch
      (egaf-set app :voice-msg nil)
      (egaf-set app :voice-playing nil)
      (egaf-set app :voice-pos 0.0))))

(defun egaf-telegram-api--start-voice-clock (client app dur)
  "Drive 5 Hz voice waveform playhead updates on APP across DUR seconds."
  (when (timerp (egaf-telegram-client-voice-timer client))
    (ignore-errors (cancel-timer (egaf-telegram-client-voice-timer client))))
  (setf (egaf-telegram-client-voice-anchor-time client) (float-time)
        (egaf-telegram-client-voice-anchor-pos client)
        (float (or (egaf-untracked (egaf-get app :voice-pos)) 0.0)))
  (unless (or noninteractive (eq egfx-default-backend 'mock))
    (setf (egaf-telegram-client-voice-timer client)
          (run-at-time
           0.2 0.2
           (lambda ()
             (if (not (and (egaf-live-p app)
                           (egaf-untracked (egaf-get app :voice-playing))))
                 (when (timerp (egaf-telegram-client-voice-timer client))
                   (ignore-errors (cancel-timer (egaf-telegram-client-voice-timer client)))
                   (setf (egaf-telegram-client-voice-timer client) nil))
               (let* ((spd (float (or (egaf-untracked (egaf-get app :voice-speed)) 1.0)))
                      (dt (* (- (float-time) (egaf-telegram-client-voice-anchor-time client)) spd))
                      (pos (+ (egaf-telegram-client-voice-anchor-pos client) dt)))
                 (if (>= pos (max 1.0 (float dur)))
                     (egaf-batch
                       (egaf-set app :voice-playing nil)
                       (egaf-set app :voice-pos 0.0))
                   (egaf-set app :voice-pos pos)))))))))

(defun egaf-telegram-api-toggle-voice (client app msg)
  "Play or pause Telegram voice/audio message MSG on APP (`mpv' or `ffplay')."
  (let* ((cur (egaf-untracked (egaf-get app :voice-msg)))
         (same-p (and cur (eql (plist-get cur :id) (plist-get msg :id))))
         (playing-p (egaf-untracked (egaf-get app :voice-playing)))
         (cnt (plist-get msg :content))
         (dur (max 1 (or (plist-get cnt :duration) 15)))
         (fobj (plist-get cnt :file))
         (fpath (and (consp fobj) (plist-get fobj :path)))
         (spd (float (or (egaf-untracked (egaf-get app :voice-speed)) 1.0)))
         (global-mute-p (bound-and-true-p egfx-audio-muted)))
    (cond
     ((and same-p playing-p)
      (when (process-live-p (egaf-telegram-client-mpv-proc client))
        (set-process-sentinel (egaf-telegram-client-mpv-proc client) #'ignore)
        (ignore-errors (delete-process (egaf-telegram-client-mpv-proc client))))
      (setf (egaf-telegram-client-mpv-proc client) nil)
      (egaf-set app :voice-playing nil)
      (egaf-telegram-api--sync-siblings client app '(:voice-playing)))
     (t
      (when (process-live-p (egaf-telegram-client-mpv-proc client))
        (set-process-sentinel (egaf-telegram-client-mpv-proc client) #'ignore)
        (ignore-errors (delete-process (egaf-telegram-client-mpv-proc client))))
      (setf (egaf-telegram-client-mpv-proc client) nil)
      (let* ((raw-pos (if same-p (float (or (egaf-untracked (egaf-get app :voice-pos)) 0.0)) 0.0))
             (start-pos (if (>= raw-pos (max 0.2 (- (float dur) 0.35))) 0.0 raw-pos))
             (mpv (egaf-telegram-api--mpv-executable))
             (ffplay (unless mpv (egaf-telegram-api--ffplay-executable)))
             (real-audio-p (and (not noninteractive)
                                (not (eq egfx-default-backend 'mock))
                                (stringp fpath)
                                (not (string-empty-p fpath))
                                (file-exists-p fpath))))
        (if (and real-audio-p (not global-mute-p) (null mpv) (null ffplay))
            (egaf-telegram-api-notify
             app "Audio player not found (install mpv or ffmpeg/ffplay)" 'warning 2.4)
          (when (and (plist-get msg :chat_id) (plist-get msg :id))
            (egaf-telegram-api-call
             client "open_message_content"
             (list :chat_id (plist-get msg :chat_id) :message_id (plist-get msg :id))
             nil))
          (when (and real-audio-p (not global-mute-p) (or mpv ffplay))
            (let ((cmd (if mpv
                           (list mpv "--no-video" "--really-quiet"
                                 (format "--start=%.2f" start-pos)
                                 (format "--speed=%.2f" spd)
                                 fpath)
                         (append (list ffplay "-nodisp" "-autoexit" "-loglevel" "quiet"
                                       "-ss" (format "%.2f" start-pos))
                                 (when (> (abs (- spd 1.0)) 0.02)
                                   (list "-af" (format "atempo=%.3f" spd)))
                                 (list fpath)))))
              (setf (egaf-telegram-client-mpv-proc client)
                    (make-process
                     :name "egaf-tg-voice"
                     :buffer nil
                     :noquery t
                     :command cmd
                     :sentinel (lambda (p _ev)
                                 (when (and (eq p (egaf-telegram-client-mpv-proc client))
                                            (memq (process-status p) '(exit signal failed)))
                                   (setf (egaf-telegram-client-mpv-proc client) nil)
                                   (when (egaf-live-p app)
                                     (egaf-batch
                                       (egaf-set app :voice-playing nil)
                                       (egaf-set app :voice-pos 0.0))
                                     (egaf-telegram-api--sync-siblings
                                      client app '(:voice-playing :voice-pos)))))))))
          (egaf-batch
            (egaf-set app :voice-msg msg)
            (egaf-set app :voice-dur (float dur))
            (egaf-set app :voice-pos start-pos)
            (egaf-set app :voice-playing t))
          (egaf-telegram-api--sync-siblings
           client app '(:voice-msg :voice-dur :voice-pos :voice-playing))
          (egaf-telegram-api--start-voice-clock client app dur)))))))

(defun egaf-telegram-api--on-global-mute (&optional muted)
  "Silence active voice notes and video audio when `egfx-audio-mute-hook' fires."
  (when (or muted (bound-and-true-p egfx-audio-muted))
    (maphash
     (lambda (_k cl)
       (when (egaf-telegram-client-p cl)
         (when (process-live-p (egaf-telegram-client-video-audio-proc cl))
           (ignore-errors (delete-process (egaf-telegram-client-video-audio-proc cl)))
           (setf (egaf-telegram-client-video-audio-proc cl) nil))
         (when (process-live-p (egaf-telegram-client-mpv-proc cl))
           (set-process-sentinel (egaf-telegram-client-mpv-proc cl) #'ignore)
           (ignore-errors (delete-process (egaf-telegram-client-mpv-proc cl)))
           (setf (egaf-telegram-client-mpv-proc cl) nil))
         (dolist (a (egaf-telegram-api--live-apps cl))
           (egaf-batch
             (when (egaf-untracked (egaf-get a :voice-playing))
               (egaf-set a :voice-playing nil))
             (when (egaf-untracked (egaf-get a :media-open))
               (egaf-set a :media-video-muted t))))))
     egaf-telegram-api--shared-clients)))

(add-hook 'egfx-audio-mute-hook #'egaf-telegram-api--on-global-mute)

(defun egaf-telegram-api-seek-voice (client app ratio)
  "Seek active voice message to normalized RATIO (`0.0..1.0') on APP."
  (when-let* ((msg (egaf-untracked (egaf-get app :voice-msg))))
    (let* ((dur (max 1.0 (float (or (egaf-untracked (egaf-get app :voice-dur)) 15.0))))
           (pos (* (max 0.0 (min 1.0 (float ratio))) dur)))
      (egaf-set app :voice-pos pos)
      (when (egaf-untracked (egaf-get app :voice-playing))
        (egaf-set app :voice-playing nil)
        (egaf-telegram-api-toggle-voice client app msg)))))

(defun egaf-telegram-api-cycle-voice-speed (client app)
  "Cycle Telegram voice playback speed across `1.0x..2.0x'."
  (let* ((speeds '(1.0 1.25 1.5 2.0))
         (cur (float (or (egaf-untracked (egaf-get app :voice-speed)) 1.0)))
         (idx (or (cl-position cur speeds :test (lambda (a b) (< (abs (- a b)) 0.05))) 0))
         (nxt (nth (mod (1+ idx) (length speeds)) speeds)))
    (egaf-set app :voice-speed nxt)
    (when-let* ((msg (egaf-untracked (egaf-get app :voice-msg))))
      (when (egaf-untracked (egaf-get app :voice-playing))
        (egaf-set app :voice-playing nil)
        (egaf-telegram-api-toggle-voice client app msg)))))

(provide 'egaf-telegram-api)
;;; egaf-telegram-api.el ends here
