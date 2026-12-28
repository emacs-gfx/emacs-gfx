;;; egaf-podcast-api.el --- Account-free open RSS & mpv engine for egaf-podcast -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Non-blocking open-RSS podcast bridge, dual-runtime SQLite WAL cache,
;; Podcasting 2.0 chapter/transcript parser, OPML importer/exporter, local
;; listening statistics, and `mpv' audio engine for `egaf-podcast'.  Talks to `scripts/podcast-worker.mjs' over
;; Keep-Alive NDJSON with zero account login and zero third-party private API.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egaf)
(require 'egaf-podcast-db)

(defvar egaf-podcast-state-dir)
(defvar egaf-podcast-download-dir)
(defvar egaf-podcast-node-program)
(defvar egaf-podcast-mpv-program)
(defvar egaf-podcast-seek-backward-seconds)
(defvar egaf-podcast-seek-forward-seconds)
(defvar egaf-podcast-transcribe-command)
(defvar egaf-podcast-font-presets)
(declare-function egaf-podcast-ui-apply-style "egaf-podcast-ui"
                  (app &optional theme font-preset))

(defvar egaf-podcast-state-change-hook nil
  "Hook run with `(APP)' on episode, play-state, or transcript changes.")

(defvar egaf-podcast-episode-change-hook nil
  "Hook run with `(EPISODE-PLIST)' when the active episode changes.")

(defvar egaf-podcast-api--mpv-bin-cache nil
  "Cached resolved `mpv' binary as `(PROG . PATH)'.")

(defvar egaf-podcast-api--node-ready-cache 'unset
  "Cached boolean result of `egaf-podcast-api-node-ready-p'.")

(defun egaf-podcast-api-node-ready-p ()
  "Return non-nil when a Node.js 18+ executable is available (cached)."
  (when (eq egaf-podcast-api--node-ready-cache 'unset)
    (setq egaf-podcast-api--node-ready-cache
          (not (null (egaf-podcast-api--node-executable)))))
  egaf-podcast-api--node-ready-cache)

(add-hook 'egaf-nodejs-ready-hook
          (lambda (&rest _)
            (setq egaf-podcast-api--node-ready-cache t)))

(cl-defstruct (egaf-podcast-client (:constructor egaf-podcast-client-create))
  jobs
  worker-proc
  worker-stderr
  worker-buf
  (worker-seq 0)
  (worker-pending (make-hash-table :test #'eql))
  (response-cache (make-hash-table :test #'equal))
  (cache-epoch 0)
  (inflight-map (make-hash-table :test #'equal))
  status-polling
  (ctrl-gen 0)
  (category-gen 0)
  (detail-gen 0)
  (detail-search-gen 0)
  (search-gen 0)
  (suggest-gen 0)
  suggest-timer
  (transcript-gen 0)
  dl-timer
  (poll-hold-until 0.0)
  clock-timer
  (clock-anchor-time 0.0)
  (clock-anchor-pos 0.0)
  (last-progress-sync-time 0.0)
  last-hook-sig
  last-episode-id
  sleep-timer
  sleep-episode-id
  transcribe-job)

(defun egaf-podcast-api-notify (app msg &optional variant duration)
  "Show a non-blocking toast MSG on APP."
  (when (and app (egaf-live-p app) (not (egaf-headless-p app)))
    (egaf-ui-notify app msg
                    :variant (or variant 'info)
                    :duration (or duration 2.0)
                    :placement 'bottom-center)))

;;;; Paths, Executables & Persistence

(defconst egaf-podcast-api--package-root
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
  "Load-time package root directory for `egaf-podcast'.")

(defun egaf-podcast-api--local-dir ()
  "Return expanded local state directory (`egaf-podcast-state-dir')."
  (expand-file-name
   (or (and (boundp 'egaf-podcast-state-dir)
            (stringp egaf-podcast-state-dir)
            (not (string-empty-p egaf-podcast-state-dir))
            egaf-podcast-state-dir)
       (locate-user-emacs-file "egaf-podcast"))))

(defun egaf-podcast-api-download-dir ()
  "Return expanded local episode download directory."
  (expand-file-name
   (or (and (boundp 'egaf-podcast-download-dir)
            (stringp egaf-podcast-download-dir)
            (not (string-empty-p egaf-podcast-download-dir))
            egaf-podcast-download-dir)
       "~/Music/Podcasts")))

(defun egaf-podcast-api--mpv-sock-path ()
  "Return IPC socket or named-pipe path shared between Emacs and `mpv'."
  (if (eq system-type 'windows-nt)
      (format "\\\\.\\pipe\\egaf-podcast-mpv-%s"
              (replace-regexp-in-string
               "[^a-zA-Z0-9_-]" "_" (or (user-login-name) "user")))
    (let ((cand (expand-file-name "mpv.sock" (egaf-podcast-api--local-dir))))
      (if (< (string-bytes cand) 96)
          cand
        (let ((short-dir (expand-file-name
                          (format "egaf-podcast-%d" (user-uid))
                          temporary-file-directory)))
          (make-directory short-dir t)
          (set-file-modes short-dir #o700)
          (expand-file-name "mpv.sock" short-dir))))))

(defun egaf-podcast-api--find-executable (prog extra-dirs)
  "Locate executable PROG across variable `exec-path' and EXTRA-DIRS."
  (cond
   ((not (and (stringp prog) (not (string-empty-p prog)))) nil)
   ((and (file-name-directory prog)
         (or (executable-find (expand-file-name prog))
             (and (file-executable-p (expand-file-name prog))
                  (expand-file-name prog)))))
   ((executable-find prog))
   (t
    (let* ((dirs (append '("/opt/homebrew/bin"
                           "/usr/local/bin"
                           "~/.volta/bin"
                           "~/.local/bin"
                           "~/.fnm/current/bin"
                           "~/.asdf/shims"
                           "/snap/bin")
                         extra-dirs))
           (exec-path (append (mapcar #'expand-file-name dirs) exec-path)))
      (executable-find prog)))))

(defun egaf-podcast-api--node-executable ()
  "Locate verified Node.js 18+ executable via shared `egaf-nodejs' runtime."
  (egaf-nodejs-executable
   (and (boundp 'egaf-podcast-node-program) egaf-podcast-node-program)
   18))

(defun egaf-podcast-api--mpv-executable ()
  "Locate `mpv' executable across variable `exec-path' and platform dirs."
  (let ((prog (or (and (boundp 'egaf-podcast-mpv-program)
                       egaf-podcast-mpv-program)
                  "mpv")))
    (if (and egaf-podcast-api--mpv-bin-cache
             (equal (car egaf-podcast-api--mpv-bin-cache) prog)
             (or (null (cdr egaf-podcast-api--mpv-bin-cache))
                 (file-executable-p (cdr egaf-podcast-api--mpv-bin-cache))))
        (cdr egaf-podcast-api--mpv-bin-cache)
      (let ((found
             (egaf-podcast-api--find-executable
              prog
              (append
               '("/opt/local/bin"
                 "/Applications/mpv.app/Contents/MacOS")
               (when (eq system-type 'windows-nt)
                 (append
                  (list "C:/Program Files/mpv"
                        "C:/ProgramData/chocolatey/bin"
                        "C:/msys64/ucrt64/bin"
                        "C:/msys64/mingw64/bin"
                        (expand-file-name "scoop/shims" "~")
                        (expand-file-name "scoop/apps/mpv/current" "~")
                        (expand-file-name
                         "AppData/Local/Microsoft/WinGet/Links" "~"))
                  (ignore-errors
                    (file-expand-wildcards
                     (expand-file-name
                      "AppData/Local/Microsoft/WinGet/Packages/*mpv*" "~")))))))))
        (when found
          (setq egaf-podcast-api--mpv-bin-cache (cons prog found)))
        found))))

(defun egaf-podcast-api--worker-path ()
  "Return absolute path to `scripts/podcast-worker.mjs'."
  (egaf-nodejs-locate-script 'egaf-podcast "scripts/podcast-worker.mjs"
                             egaf-podcast-api--package-root))

(defun egaf-podcast-api--write-json-file (path obj &optional modes)
  "Atomically write OBJ as UTF-8 JSON to PATH with optional Unix MODES."
  (let ((dir (file-name-directory path)))
    (when dir (make-directory dir t)))
  (let* ((raw (json-serialize obj))
         (bytes (if (multibyte-string-p raw)
                    (encode-coding-string raw 'utf-8)
                  raw))
         (coding-system-for-write 'binary)
         (tmp (format "%s.tmp.%d.%d" path (emacs-pid) (random 1000000)))
         (eff-modes (or modes #o600)))
    (condition-case err
        (progn
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert bytes)
            (write-region (point-min) (point-max) tmp nil 'silent))
          (when (and eff-modes (not (eq system-type 'windows-nt)))
            (ignore-errors (set-file-modes tmp eff-modes)))
          (rename-file tmp path t))
      (error
       (ignore-errors (when (file-exists-p tmp) (delete-file tmp)))
       (signal (car err) (cdr err))))))

(defun egaf-podcast-api--read-json-file (path)
  "Safely parse JSON file at PATH into plist/list structure, or nil."
  (when (and (stringp path) (file-readable-p path))
    (condition-case nil
        (let ((coding-system-for-read 'utf-8))
          (with-temp-buffer
            (insert-file-contents path)
            (json-parse-buffer :object-type 'plist
                               :array-type 'list
                               :null-object nil
                               :false-object nil)))
      (error nil))))

;;;; Formatting, Shownotes Sanitizer & Timestamp Parser

(defun egaf-podcast-api--id-equal (a b)
  "Return non-nil when podcast/episode IDs A and B match."
  (and a b (string= (format "%s" a) (format "%s" b))))

(defun egaf-podcast-api-format-sec (sec)
  "Format duration SEC in seconds as `MM:SS' or `H:MM:SS' when >= 1 hour."
  (let* ((n (max 0 (round (float (or sec 0.0)))))
         (h (/ n 3600))
         (m (/ (mod n 3600) 60))
         (s (mod n 60)))
    (if (> h 0)
        (format "%d:%02d:%02d" h m s)
      (format "%02d:%02d" m s))))

(defun egaf-podcast-api-format-remaining (pos-sec dur-sec)
  "Format negative remaining time from POS-SEC and DUR-SEC (e.g. `-44:26')."
  (let ((rem (max 0.0 (- (float (or dur-sec 0.0)) (float (or pos-sec 0.0))))))
    (concat "-" (egaf-podcast-api-format-sec rem))))

(defun egaf-podcast-api-format-hours (sec)
  "Format cumulative listening seconds SEC into readable hours/minutes."
  (let* ((n (max 0 (round (float (or sec 0.0)))))
         (h (/ n 3600))
         (m (/ (mod n 3600) 60)))
    (cond
     ((>= h 1) (format "%d 小时 %d 分钟" h m))
     ((> m 0)  (format "%d 分钟" m))
     (t        "0 分钟"))))

(defun egaf-podcast-api-format-count (n)
  "Format integer count N in compact Chinese units."
  (let ((v (float (or n 0))))
    (cond
     ((>= v 100000000.0) (format "%.1f亿" (/ v 100000000.0)))
     ((>= v 10000.0)     (format "%.1f万" (/ v 10000.0)))
     ((> v 0.0)          (format "%d" (round v)))
     (t "0"))))

(defun egaf-podcast-api-format-bytes (bytes)
  "Format byte size BYTES as readable `KB', `MB', or `GB'."
  (let ((b (float (max 0 (or bytes 0)))))
    (cond
     ((>= b (* 1024.0 1024.0 1024.0))
      (format "%.2f GB" (/ b (* 1024.0 1024.0 1024.0))))
     ((>= b (* 1024.0 1024.0))
      (format "%.1f MB" (/ b (* 1024.0 1024.0))))
     ((>= b 1024.0)
      (format "%.0f KB" (/ b 1024.0)))
     ((> b 0.0)
      (format "%.0f B" b))
     (t "0 B"))))

(defun egaf-podcast-api-format-speed (speed)
  "Format playback SPEED accurately (`1.0x', `1.25x', `1.5x', `2.0x')."
  (let* ((sp (float (or speed 1.0)))
         (r100 (round (* sp 100.0))))
    (cond
     ((= (mod r100 100) 0) (format "%.1fx" (/ (float r100) 100.0)))
     ((= (mod r100 10) 0)  (format "%.1fx" (/ (float r100) 100.0)))
     (t                    (format "%.2fx" (/ (float r100) 100.0))))))

(defun egaf-podcast-api-parse-timestamp-str (ts)
  "Parse `HH:MM:SS' or `MM:SS' string TS into float seconds, or nil."
  (when (and (stringp ts)
             (string-match
              "\\`\\([0-9]\\{1,2\\}\\):\\([0-5][0-9]\\)\\(?::\\([0-5][0-9]\\)\\)?\\'"
              (string-trim ts)))
    (let ((a (string-to-number (match-string 1 ts)))
          (b (string-to-number (match-string 2 ts)))
          (c (match-string 3 ts)))
      (if c
          (float (+ (* a 3600) (* b 60) (string-to-number c)))
        (float (+ (* a 60) b))))))

(defun egaf-podcast-api--decode-html-entities (text)
  "Decode common HTML entities in TEXT."
  (let ((s (or text "")))
    (setq s (replace-regexp-in-string "&nbsp;" " " s t t))
    (setq s (replace-regexp-in-string "&quot;" "\"" s t t))
    (setq s (replace-regexp-in-string "&apos;" "'" s t t))
    (setq s (replace-regexp-in-string "&#39;" "'" s t t))
    (setq s (replace-regexp-in-string "&lt;" "<" s t t))
    (setq s (replace-regexp-in-string "&gt;" ">" s t t))
    (setq s (replace-regexp-in-string
             "&#\\([0-9]+\\);"
             (lambda (m)
               (let ((ch (string-to-number (match-string 1 m))))
                 (if (and (> ch 0) (<= ch #x10ffff))
                     (char-to-string ch)
                   m)))
             s t))
    (setq s (replace-regexp-in-string
             "&#[xX]\\([0-9a-fA-F]+\\);"
             (lambda (m)
               (let ((ch (string-to-number (match-string 1 m) 16)))
                 (if (and (> ch 0) (<= ch #x10ffff))
                     (char-to-string ch)
                   m)))
             s t))
    (replace-regexp-in-string "&amp;" "&" s t t)))

(defun egaf-podcast-api-clean-shownotes (html)
  "Convert HTML shownotes string into clean multi-paragraph plain text."
  (if (or (null html) (not (stringp html)) (string-empty-p (string-trim html)))
      ""
    (let ((s html))
      (setq s (replace-regexp-in-string
               "<style[^>]*>[[:ascii:][:nonascii:]]*?</style>" "" s t))
      (setq s (replace-regexp-in-string
               "<script[^>]*>[[:ascii:][:nonascii:]]*?</script>" "" s t))
      (setq s (replace-regexp-in-string
               "<a[^>]+href=[\"']\\(https?://[^\"' >]+\\)[\"'][^>]*>\\(.*?\\)</a>"
               (lambda (m)
                 (let ((url (match-string 1 m))
                       (txt (string-trim
                             (replace-regexp-in-string "<[^>]+>" "" (match-string 2 m)))))
                   (if (or (string-empty-p txt) (string= txt url))
                       url
                     (format "%s (%s)" txt url))))
               s t))
      (setq s (replace-regexp-in-string "<br[ \t\r\n]*/?>" "\n" s t))
      (setq s (replace-regexp-in-string
               "</\\(p\\|div\\|li\\|h[1-6]\\|blockquote\\|section\\)>" "\n" s t))
      (setq s (replace-regexp-in-string "<li[^>]*>" "• " s t))
      (setq s (replace-regexp-in-string "<[^>]+>" "" s t))
      (setq s (egaf-podcast-api--decode-html-entities s))
      (setq s (replace-regexp-in-string "\r\n?" "\n" s t))
      (setq s (replace-regexp-in-string "[ \t]+\n" "\n" s t))
      (setq s (replace-regexp-in-string "\n\\{3,\\}" "\n\n" s t))
      (string-trim s))))

(defun egaf-podcast-api-extract-timestamps (shownotes-text &optional max-dur)
  "Extract chapter outline plists from SHOWNOTES-TEXT within MAX-DUR."
  (let ((clean (egaf-podcast-api-clean-shownotes shownotes-text))
        (seen (make-hash-table :test #'eql))
        (out nil))
    (dolist (raw-line (split-string clean "\n" t))
      (let ((ln (string-trim raw-line)))
        (when (string-match
               "\\(?:\\[\\|(\\|【\\|\\b\\)\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)\\(?:\\]\\|)\\|】\\|\\b\\)"
               ln)
          (let* ((mb (match-beginning 0))
                 (me (match-end 0))
                 (ts-str (match-string 1 ln))
                 (sec (egaf-podcast-api-parse-timestamp-str ts-str))
                 (before (string-trim (substring ln 0 mb)))
                 (after (string-trim
                         (replace-regexp-in-string
                          "\\`[-:：·—，。,.、|;； \t]+" ""
                          (substring ln me))))
                 (clean-before (replace-regexp-in-string
                                "\\`[•*0-9.、 \t-]+" "" before))
                 (label (cond
                         ((not (string-empty-p after)) after)
                         ((not (string-empty-p clean-before)) clean-before)
                         (t "章节节点"))))
            (when (and sec
                       (or (null max-dur) (<= max-dur 0) (<= sec (+ max-dur 30)))
                       (not (gethash (round sec) seen)))
              (puthash (round sec) t seen)
              (push (list :sec sec :time ts-str :label label) out))))))
    (sort (nreverse out) (lambda (a b) (< (plist-get a :sec) (plist-get b :sec))))))

(defun egaf-podcast-api-active-transcript-index (segments pos-sec)
  "Return 0-based active transcript index in SEGMENTS at POS-SEC, or -1."
  (let ((idx -1)
        (i 0)
        (p (float (or pos-sec 0.0))))
    (dolist (seg segments)
      (when (<= (car seg) (+ p 0.35))
        (setq idx i))
      (cl-incf i))
    idx))

(defun egaf-podcast-api-parse-srt-or-md (content)
  "Parse timestamped Markdown, WebVTT, or SRT CONTENT into `((SEC . TEXT) ...)'."
  (when (and (stringp content) (not (string-empty-p content)))
    (let ((out nil))
      (dolist (ln (split-string content "\n"))
        (let ((trim (string-trim ln)))
          (when (string-match
                 "\\`\\(?:\\*\\*\\)?\\[\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)\\]\\(?:\\*\\*\\)?[ \t]*\\(.+\\)\\'"
                 trim)
            (let ((sec (egaf-podcast-api-parse-timestamp-str (match-string 1 trim)))
                  (txt (string-trim (match-string 2 trim))))
              (when (and sec (not (string-empty-p txt)))
                (push (cons sec txt) out))))))
      (if out
          (nreverse out)
        (let ((blocks (split-string content "\n\n+" t)))
          (dolist (blk blocks)
            (let ((lines (split-string (string-trim blk) "\n" t)))
              (when (>= (length lines) 2)
                (let ((hdr (if (string-match-p "-->" (car lines))
                               (car lines)
                             (cadr lines)))
                      (body (if (string-match-p "-->" (car lines))
                                (cdr lines)
                              (cddr lines))))
                  (when (and (stringp hdr)
                             (string-match
                              "\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)"
                              hdr))
                    (let ((sec (egaf-podcast-api-parse-timestamp-str
                                (match-string 1 hdr)))
                          (txt (string-trim (string-join body " "))))
                      (when (and sec (not (string-empty-p txt)))
                        (push (cons sec txt) out))))))))
          (nreverse out))))))

;;;; Normalizers

(defun egaf-podcast-api--norm-chapters (raw-chs)
  "Normalize structured Podlove / Podcasting 2.0 chapter plists RAW-CHS."
  (when (listp raw-chs)
    (let ((out nil))
      (dolist (c raw-chs)
        (when (listp c)
          (let* ((raw-sec (or (plist-get c :sec)
                              (plist-get c :startTime)
                              (and (stringp (plist-get c :time))
                                   (egaf-podcast-api-parse-timestamp-str
                                    (plist-get c :time)))))
                 (sec (and (numberp raw-sec) (max 0.0 (float raw-sec))))
                 (lbl (string-trim (or (plist-get c :label)
                                       (plist-get c :title) ""))))
            (when sec
              (push (list :sec sec
                          :time (or (plist-get c :time)
                                    (egaf-podcast-api-format-sec sec))
                          :label (if (string-empty-p lbl) "章节节点" lbl))
                    out)))))
      (sort (nreverse out)
            (lambda (a b) (< (plist-get a :sec) (plist-get b :sec)))))))

(defun egaf-podcast-api--norm-episode (raw &optional idx)
  "Normalize episode plist RAW from worker or disk into canonical Elisp shape."
  (when (and (listp raw) (or (plist-get raw :eid) (plist-get raw :id)))
    (let* ((eid (format "%s" (or (plist-get raw :eid) (plist-get raw :id))))
           (dur (round (float (or (plist-get raw :duration) 0))))
           (prog (round (float (or (plist-get raw :progress-sec)
                                   (plist-get raw :progressSec) 0))))
           (shownotes (or (plist-get raw :shownotes) ""))
           (tx-url (or (plist-get raw :transcript-url)
                       (plist-get raw :transcriptUrl) ""))
           (tx-type (or (plist-get raw :transcript-type)
                        (plist-get raw :transcriptType) ""))
           (raw-sum (string-trim
                     (replace-regexp-in-string
                      "[ \t\r\n]+" " " (or (plist-get raw :summary) ""))))
           (summary
            (if (not (string-empty-p raw-sum))
                raw-sum
              (let ((flat (string-trim
                           (replace-regexp-in-string
                            "[ \t\r\n]+" " "
                            (egaf-podcast-api-clean-shownotes shownotes)))))
                (if (> (length flat) 120)
                    (concat (substring flat 0 119) "…")
                  flat)))))
      (list :eid eid
            :id eid
            :idx (or idx (plist-get raw :idx) 0)
            :pid (format "%s" (or (plist-get raw :pid) ""))
            :feed-url (or (plist-get raw :feed-url) (plist-get raw :feedUrl) "")
            :title (or (plist-get raw :title) "未命名单集")
            :podcast-title (or (plist-get raw :podcast-title)
                               (plist-get raw :podcastTitle) "")
            :podcast-color (or (plist-get raw :podcast-color)
                               (plist-get raw :podcastColor) "")
            :category (or (plist-get raw :category) "")
            :author (or (plist-get raw :author) "")
            :duration dur
            :duration-str (egaf-podcast-api-format-sec dur)
            :pub-date (or (plist-get raw :pub-date) (plist-get raw :pubDate) "")
            :cover (or (plist-get raw :cover) "")
            :audio-url (or (plist-get raw :audio-url) (plist-get raw :audioUrl) "")
            :share-url (or (plist-get raw :share-url) (plist-get raw :shareUrl) "")
            :favorited (not (null (plist-get raw :favorited)))
            :is-finished (not (null (or (plist-get raw :is-finished)
                                        (plist-get raw :isFinished))))
            :is-played (not (null (or (plist-get raw :is-played)
                                      (plist-get raw :isPlayed))))
            :progress-sec prog
            :summary summary
            :shownotes shownotes
            :chapters (egaf-podcast-api--norm-chapters (plist-get raw :chapters))
            :transcript-url tx-url
            :transcript-type tx-type
            :has-transcript (not (null (or (plist-get raw :has-transcript)
                                           (plist-get raw :hasTranscript)
                                           (not (string-empty-p tx-url)))))
            :local-file (or (plist-get raw :local-file) (plist-get raw :localFile) "")
            :bytes (or (plist-get raw :bytes) 0)
            :pick-comment (or (plist-get raw :pick-comment)
                              (plist-get raw :pickComment) "")))))

(defun egaf-podcast-api--norm-podcast (raw)
  "Normalize podcast plist RAW from worker into canonical Elisp shape."
  (when (and (listp raw) (plist-get raw :pid))
    (let ((pid (format "%s" (plist-get raw :pid)))
          (psec (or (plist-get raw :played-seconds)
                    (plist-get raw :playedSeconds))))
      (list :pid pid
            :id pid
            :itunes-id (format "%s" (or (plist-get raw :itunes-id)
                                        (plist-get raw :itunesId) ""))
            :feed-url (or (plist-get raw :feed-url) (plist-get raw :feedUrl) "")
            :title (or (plist-get raw :title) "未命名播客")
            :author (or (plist-get raw :author) "")
            :brief (or (plist-get raw :brief) "")
            :description (or (plist-get raw :description) (plist-get raw :brief) "")
            :cover (or (plist-get raw :cover) "")
            :category (or (plist-get raw :category) "")
            :episode-count (or (plist-get raw :episode-count)
                               (plist-get raw :episodeCount) 0)
            :subscribed (not (null (plist-get raw :subscribed)))
            :starred (not (null (plist-get raw :starred)))
            :has-unread (not (null (or (plist-get raw :has-unread)
                                       (plist-get raw :hasUnread))))
            :latest-pub-date (or (plist-get raw :latest-pub-date)
                                 (plist-get raw :latestPubDate) "")
            :played-seconds (and (numberp psec) (> psec 0) (round psec))
            :color (or (plist-get raw :color) "")))))

(defun egaf-podcast-api--norm-bookmark-hub-item (raw)
  "Normalize cross-episode bookmark hub entry RAW."
  (when (and (listp raw) (plist-get raw :eid))
    (let* ((sec (round (float (or (plist-get raw :sec) 0))))
           (ep (egaf-podcast-api--norm-episode (plist-get raw :episode)))
           (eid (format "%s" (plist-get raw :eid))))
      (list :id (or (plist-get raw :id) (format "%s@%d" eid sec))
            :eid eid
            :sec sec
            :time (or (plist-get raw :time) (egaf-podcast-api-format-sec sec))
            :label (or (plist-get raw :label) "")
            :created-at (or (plist-get raw :created-at) (plist-get raw :createdAt) 0)
            :episode (or ep
                         (list :eid eid
                               :id eid
                               :title (or (plist-get raw :episodeTitle) eid)
                               :podcast-title (or (plist-get raw :podcastTitle) "")))))))

(defun egaf-podcast-api--bins-from-bookmarks (bookmarks dur-sec &optional bin-count)
  "Build BIN-COUNT histogram bins from BOOKMARKS across DUR-SEC."
  (let* ((n (or bin-count 40))
         (dur (max 1.0 (float (or dur-sec 1.0))))
         (vec (make-vector n 8)))
    (dotimes (i n)
      (aset vec i (+ 6 (mod (+ (* i 7) 3) 9))))
    (dolist (c bookmarks)
      (let* ((sec (float (or (plist-get c :sec) 0.0)))
             (score (max 8 (round (float (or (plist-get c :score) 20.0)))))
             (idx (min (1- n) (max 0 (floor (* (/ sec dur) n))))))
        (aset vec idx (+ (aref vec idx) score))))
    (append vec nil)))

;;;; Deterministic Offline Mock Fixtures (Headless ERT & Clean-Room Verify)

(defun egaf-podcast-api--mock-p ()
  "Return non-nil when running in headless mock test mode."
  (or noninteractive (eq egfx-default-backend 'mock)))

(defun egaf-podcast-api--mock-podcasts ()
  "Return deterministic open-RSS podcast plists."
  (list
   (list :pid "itunes:928916244" :id "itunes:928916244"
         :itunes-id "928916244" :feed-url "https://pan.icu/feed"
         :title "内核恐慌" :author "吴涛、Rio" :category "科技"
         :brief "号称硬核却没什么干货的信息技术主题娱乐节目"
         :description "探讨软件工程、开源编译器、操作系统与极客日常的技术播客。"
         :cover "https://is1-ssl.mzstatic.com/image/thumb/Podcasts115/v4/42/29/85/422985a5-7649-67e9-bb86-16e69db62528/mza_17711615031769451067.png/600x600bb.jpg"
         :episode-count 72 :subscribed t :starred t :has-unread t
         :latest-pub-date "2026-12-25" :played-seconds 184000 :color "#FC7C04")
   (list :pid "itunes:1498541229" :id "itunes:1498541229"
         :itunes-id "1498541229" :feed-url "https://feeds.fireside.fm/sv101/rss"
         :title "硅谷 101" :author "泓君Jane" :category "科技"
         :brief "分享当下最新鲜的技术、知识与思想的科技播客"
         :description "深度访谈一线 AI 研究员、系统架构师与科技创业者。"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :episode-count 265 :subscribed t :starred t :has-unread t
         :latest-pub-date "2026-12-24" :played-seconds 136800 :color "#FB5B05")
   (list :pid "itunes:1573189055" :id "itunes:1573189055"
         :itunes-id "1573189055" :feed-url "https://feed.xyzfm.space/xxg76492768l"
         :title "声动早咖啡" :author "声动活泼" :category "商业"
         :brief "用一杯咖啡的时间同步商业科技新知"
         :description "工作清晨十五分钟高密度商业与技术焦点解读。"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :episode-count 640 :subscribed t :starred nil :has-unread nil
         :latest-pub-date "2026-12-26" :played-seconds 82800 :color "#B8672E")
   (list :pid "itunes:1580865185" :id "itunes:1580865185"
         :itunes-id "1580865185" :feed-url "https://feed.xyzfm.space/9c8ad6434k9e"
         :title "无人知晓" :author "孟岩" :category "文化与社会"
         :brief "聊聊投资、技术、创作与人心"
         :description "聚焦长期主义思考、工程哲学与深度人物对谈。"
         :cover "https://image.xyzcdn.net/FrJquLUC5yZR0tQrShVB857O8J8g.jpg@small"
         :episode-count 46 :subscribed nil :starred nil :has-unread nil
         :latest-pub-date "2026-12-20" :played-seconds 39600 :color "#1E2F84")
   (list :pid "itunes:1553655972" :id "itunes:1553655972"
         :itunes-id "1553655972" :feed-url "https://feed.xyzfm.space/bb36dq94p33d"
         :title "知行小酒馆" :author "有知有行" :category "商业"
         :brief "关注投资理财，更关注怎样更好地生活"
         :description "有知有行出品的一档分享投资与生活洞察的播客节目。"
         :cover "https://image.xyzcdn.net/Fso6ZPHSi62eZJOLhorcqpx8TEwv.jpg@small"
         :episode-count 264 :subscribed t :starred nil :has-unread t
         :latest-pub-date "2026-12-23" :played-seconds 18800 :color "#BA3B2E")))

(defun egaf-podcast-api--mock-episodes ()
  "Return deterministic mock episode plists."
  (list
   (list :eid "ep:mock0001" :id "ep:mock0001" :idx 0
         :pid "itunes:928916244" :feed-url "https://pan.icu/feed"
         :title "Vol.92 为什么我们在 2026 年把 GPU 渲染器塞进了 Emacs"
         :podcast-title "内核恐慌" :podcast-color "#FC7C04"
         :category "科技" :author "吴涛、Rio"
         :duration 3420 :duration-str "57:00" :pub-date "2026-12-25"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :audio-url "https://example.org/mock-92.m4a"
         :favorited t :is-finished nil :is-played t :progress-sec 754
         :has-transcript t :local-file ""
         :pick-comment "当可编程文本缓冲区遇上 60 FPS SDF 矢量合成，编辑器边界被彻底改写。"
         :summary "本期我们聊一聊声明式 GPU 界面与 Emacs 缓冲区同构设计：空间文本同构如何直接在 GPU 界面按 C-s 与 C-x C-q。"
         :shownotes "<p>本期我们聊一聊声明式 GPU 界面与 Emacs 缓冲区同构设计，开源地址 https://github.com/emacs-gfx/emacs-gfx 。</p><ul><li>00:00 开场与近期工具链变化</li><li>04:15 为什么传统终端 TUI 和 Electron 都差一口气</li><li>12:34 空间文本同构：直接在 GPU 界面按 C-s 与 C-x C-q</li><li>28:50 开放 RSS 订阅与 Org 时间戳笔记工作流</li><li>46:10 听友问答与下期预告</li></ul>")
   (list :eid "ep:mock0002" :id "ep:mock0002" :idx 1
         :pid "itunes:1498541229" :feed-url "https://feeds.fireside.fm/sv101/rss"
         :title "E265 AI 十倍速的一周：端侧推理与桌面工作站跨过临界点"
         :podcast-title "硅谷 101" :podcast-color "#FB5B05"
         :category "科技" :author "泓君Jane"
         :duration 4180 :duration-str "1:09:40" :pub-date "2026-12-24"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :audio-url "https://example.org/mock-188.m4a"
         :favorited nil :is-finished nil :is-played nil :progress-sec 0
         :has-transcript t :local-file ""
         :pick-comment "拆解桌面级统一内存架构如何改变本地语音转写与代码辅助。"
         :summary "深度拆解桌面级大统一内存架构：43 倍实时本地语音转写意味着什么。"
         :shownotes "<p>00:00 嘉宾介绍<br/>08:20 43 倍实时本地语音转写意味着什么<br/>24:15 延迟、隐私与离线工作流<br/>51:00 2027 硬件展望</p>")
   (list :eid "ep:mock0003" :id "ep:mock0003" :idx 2
         :pid "itunes:1573189055" :feed-url "https://feed.xyzfm.space/xxg76492768l"
         :title "早咖啡｜开源协议新博弈与小团队自托管基础设施"
         :podcast-title "声动早咖啡" :podcast-color "#B8672E"
         :category "商业" :author "声动活泼"
         :duration 1040 :duration-str "17:20" :pub-date "2026-12-26"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :audio-url "https://example.org/mock-640.m4a"
         :favorited nil :is-finished t :is-played t :progress-sec 1040
         :has-transcript nil :local-file "/tmp/mock-coffee.m4a" :bytes 24600000
         :pick-comment "十五分钟算清云服务退潮与自托管工具回潮背后的工程成本账。"
         :summary "今日商业科技焦点：为什么越来越多中小技术团队开始把核心知识库与音频归档迁回自托管服务器。"
         :shownotes "<p>00:00 今日头条速览<br/>05:40 自托管工具回潮背后的成本账<br/>13:10 结语</p>")
   (list :eid "ep:mock0004" :id "ep:mock0004" :idx 3
         :pid "itunes:1580865185" :feed-url "https://feed.xyzfm.space/9c8ad6434k9e"
         :title "E46 Lisp 活系统的百年复利：工程师的初心与持守"
         :podcast-title "无人知晓" :podcast-color "#1E2F84"
         :category "文化与社会" :author "孟岩"
         :duration 2960 :duration-str "49:20" :pub-date "2026-12-20"
         :cover "https://image.xyzcdn.net/FrJquLUC5yZR0tQrShVB857O8J8g.jpg@small"
         :audio-url "https://example.org/mock-54.m4a"
         :favorited t :is-finished nil :is-played nil :progress-sec 180
         :has-transcript t :local-file ""
         :pick-comment "可检查、可热改、零黑盒的交互式软件哲学。"
         :summary "从 Symbolics Lisp Machine 聊到现代可编程环境。"
         :shownotes "<p>00:00 引言：什么是活系统<br/>11:20 符号自省与命令面板<br/>31:45 用最小核心长出完整生态</p>")))

(defun egaf-podcast-api--mock-transcript ()
  "Return deterministic mock `((SEC . TEXT) ...)' transcript lines."
  '((0.0   . "大家好，欢迎来到新一期内核恐慌，今天我们来聊一个非常纯粹的开放协议工程实践。")
    (255.0 . "很多人在终端里写 TUI，或者干脆开一个几百兆的 Electron 窗口，但这两者在 Emacs 里都有割裂感。")
    (754.0 . "最妙的地方在于空间文本同构：眼睛看到的是 60 帧 GPU 排版，底下依然是真实的 Emacs 缓冲区。")
    (1730.0 . "所有订阅都走开放 RSS 与 OPML 标准，零账号绑定、零封号风险，收听记录完全归自己掌控。")
    (2770.0 . "按一下 O 键还能把当前单集和秒数直接写成一条 Org 链接嵌进今日笔记，回车随时跳回来重听。")))

(defun egaf-podcast-api--mock-bookmarks ()
  "Return deterministic mock timestamp bookmarks."
  '((:sec 255 :score 26 :label "TUI vs Electron")
    (:sec 754 :score 48 :label "空间文本同构")
    (:sec 1730 :score 36 :label "开放 RSS 与 OPML")
    (:sec 2770 :score 41 :label "Org 时间戳笔记")))

(defun egaf-podcast-api--mock-all-bookmarks ()
  "Return deterministic cross-episode bookmark hub items."
  (let ((ep1 (car (egaf-podcast-api--mock-episodes)))
        (ep4 (nth 3 (egaf-podcast-api--mock-episodes))))
    (list
     (list :id "ep:mock0001@754" :eid "ep:mock0001" :sec 754 :time "12:34"
           :label "空间文本同构" :episode ep1)
     (list :id "ep:mock0001@1730" :eid "ep:mock0001" :sec 1730 :time "28:50"
           :label "开放 RSS 与 OPML" :episode ep1)
     (list :id "ep:mock0004@680" :eid "ep:mock0004" :sec 680 :time "11:20"
           :label "符号自省与命令面板" :episode ep4))))

(defun egaf-podcast-api--mock-waveform-bins ()
  "Return deterministic 40-bin waveform histogram."
  '(14 8 7 26 11 7 8 15 24 48
    19 10 13 11 7 9 8 10 12 21
    36 16 9 11 8 10 11 10 13 11
    9 18 41 25 11 7 8 12 9 16))

(defun egaf-podcast-api--mock-categories ()
  "Return deterministic podcast category tabs."
  '((:id "1318" :name "科技")
    (:id "1321" :name "商业")
    (:id "1324" :name "文化与社会")
    (:id "1489" :name "新闻")
    (:id "1304" :name "教育")
    (:id "1301" :name "艺术")
    (:id "1303" :name "喜剧")
    (:id "1545" :name "历史")))

(defun egaf-podcast-api--mock-search-presets (&optional country)
  "Return deterministic hot search preset keywords for COUNTRY."
  (if (equal country "US")
      '("AI Agents" "Systems Engineering" "Open Source" "Macro Economics" "Design")
    '("AI 与大模型" "开源软件" "科技创业" "独立开发" "商业洞察" "长期主义")))

;;;; Persistent Worker IPC, TTL Cache & Lifecycle

(defun egaf-podcast-api--deliver-safe (cb data err)
  "Invoke CB with `(DATA ERR)', deferring if inside EGAF render/observer."
  (when (functionp cb)
    (if (or (bound-and-true-p egaf--render-phase-p)
            (bound-and-true-p egaf--observer))
        (run-at-time 0 nil (lambda () (funcall cb data err)))
      (funcall cb data err))))

(defun egaf-podcast-api-clear-cache (client)
  "Clear CLIENT's TTL response cache and advance cache epoch."
  (when (egaf-podcast-client-p client)
    (cl-incf (egaf-podcast-client-cache-epoch client))
    (when (hash-table-p (egaf-podcast-client-response-cache client))
      (clrhash (egaf-podcast-client-response-cache client)))))

(defun egaf-podcast-api--worker-filter (client _proc chunk)
  "Accumulate NDJSON CHUNK from CLIENT worker and resolve pending callbacks."
  (let ((buf (egaf-podcast-client-worker-buf client)))
    (when (buffer-live-p buf)
      (let ((lines nil))
        (with-current-buffer buf
          (goto-char (point-max))
          (insert chunk)
          (goto-char (point-min))
          (while (search-forward "\n" nil t)
            (let ((ln (buffer-substring-no-properties (point-min) (1- (point)))))
              (delete-region (point-min) (point))
              (unless (string-empty-p ln)
                (push ln lines)))))
        (dolist (ln (nreverse lines))
          (let ((parsed (condition-case nil
                            (json-parse-string ln :object-type 'plist
                                               :array-type 'list
                                               :null-object nil
                                               :false-object nil)
                          (error nil))))
            (when (and parsed (numberp (plist-get parsed :id)))
              (let* ((rid (plist-get parsed :id))
                     (pend (egaf-podcast-client-worker-pending client))
                     (entry (gethash rid pend)))
                (when entry
                  (remhash rid pend)
                  (when (timerp (cdr entry))
                    (ignore-errors (cancel-timer (cdr entry))))
                  (if (plist-get parsed :ok)
                      (egaf-podcast-api--deliver-safe
                       (car entry) (plist-get parsed :data) nil)
                    (egaf-podcast-api--deliver-safe
                     (car entry) nil
                     (or (plist-get parsed :error) "播客源请求失败"))))))))))))

(defun egaf-podcast-api--ensure-worker (client)
  "Return live Keep-Alive Node worker for CLIENT, spawning if needed."
  (let ((proc (egaf-podcast-client-worker-proc client)))
    (if (process-live-p proc)
        proc
      (when-let* ((node-bin (egaf-podcast-api--node-executable))
                  (wpath (egaf-podcast-api--worker-path)))
        (let* ((st-dir (egaf-podcast-api--local-dir))
               (sock (egaf-podcast-api--mpv-sock-path))
               (mpv-bin (or (egaf-podcast-api--mpv-executable) "mpv"))
               (db-mod (and (fboundp 'egaf-db-node-module)
                            (ignore-errors (egaf-db-node-module))))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (concat "EGAF_DB_MODULE=" db-mod) process-environment)
                  process-environment))
               (buf (generate-new-buffer " *egaf-podcast-worker*" t))
               (err-proc nil)
               (p nil))
          (condition-case nil
              (progn
                (setq err-proc (make-pipe-process
                                :name "egaf-podcast-worker-stderr"
                                :buffer nil
                                :noquery t
                                :filter #'ignore
                                :sentinel #'ignore))
                (setq p
                      (make-process
                       :name "egaf-podcast-worker"
                       :buffer nil
                       :stderr err-proc
                       :command (list node-bin wpath
                                      "--state-dir" st-dir
                                      "--mpv-sock" sock
                                      "--mpv-bin" mpv-bin)
                       :connection-type 'pipe
                       :noquery t
                       :coding 'utf-8-unix
                       :filter (lambda (pr chunk)
                                 (egaf-podcast-api--worker-filter client pr chunk))
                       :sentinel
                       (lambda (pr _ev)
                         (when (memq (process-status pr) '(exit signal failed))
                           (when (eq pr (egaf-podcast-client-worker-proc client))
                             (let ((pend (egaf-podcast-client-worker-pending client))
                                   (cbs nil))
                               (maphash
                                (lambda (_id pair)
                                  (when (timerp (cdr pair))
                                    (ignore-errors (cancel-timer (cdr pair))))
                                  (push (car pair) cbs))
                                pend)
                               (clrhash pend)
                               (setf (egaf-podcast-client-worker-proc client) nil)
                               (when (process-live-p err-proc)
                                 (ignore-errors (delete-process err-proc)))
                               (setf (egaf-podcast-client-worker-stderr client) nil)
                               (when (buffer-live-p buf)
                                 (let ((kill-buffer-query-functions nil))
                                   (ignore-errors (kill-buffer buf))))
                               (setf (egaf-podcast-client-worker-buf client) nil)
                               (dolist (cb cbs)
                                 (egaf-podcast-api--deliver-safe
                                  cb nil "Worker exited"))))))))
                (setf (egaf-podcast-client-worker-buf client) buf
                      (egaf-podcast-client-worker-stderr client) err-proc
                      (egaf-podcast-client-worker-proc client) p)
                p)
            (error
             (when (process-live-p err-proc)
               (ignore-errors (delete-process err-proc)))
             (when (buffer-live-p buf)
               (let ((kill-buffer-query-functions nil))
                 (ignore-errors (kill-buffer buf))))
             nil)))))))

(defun egaf-podcast-api--stop-worker (client)
  "Terminate CLIENT's persistent Keep-Alive Node worker."
  (when (egaf-podcast-client-p client)
    (let ((pend (egaf-podcast-client-worker-pending client))
          (cbs nil))
      (when (hash-table-p pend)
        (maphash (lambda (_id pair)
                   (when (timerp (cdr pair))
                     (ignore-errors (cancel-timer (cdr pair))))
                   (push (car pair) cbs))
                 pend)
        (clrhash pend))
      (when (hash-table-p (egaf-podcast-client-inflight-map client))
        (clrhash (egaf-podcast-client-inflight-map client)))
      (when (process-live-p (egaf-podcast-client-worker-proc client))
        (ignore-errors (delete-process (egaf-podcast-client-worker-proc client))))
      (setf (egaf-podcast-client-worker-proc client) nil)
      (when (process-live-p (egaf-podcast-client-worker-stderr client))
        (ignore-errors (delete-process (egaf-podcast-client-worker-stderr client))))
      (setf (egaf-podcast-client-worker-stderr client) nil)
      (when (buffer-live-p (egaf-podcast-client-worker-buf client))
        (let ((kill-buffer-query-functions nil))
          (ignore-errors (kill-buffer (egaf-podcast-client-worker-buf client)))))
      (setf (egaf-podcast-client-worker-buf client) nil)
      (dolist (cb cbs)
        (egaf-podcast-api--deliver-safe cb nil "Worker stopped")))))

(defun egaf-podcast-api-cancel-all (client)
  "Cancel all active subprocesses, worker, and timers tracked by CLIENT."
  (when (egaf-podcast-client-p client)
    (egaf-podcast-api--stop-worker client)
    (when (egaf-process-live-p (egaf-podcast-client-transcribe-job client))
      (egaf-process-cancel (egaf-podcast-client-transcribe-job client)))
    (setf (egaf-podcast-client-transcribe-job client) nil)
    (dolist (j (egaf-podcast-client-jobs client))
      (when (egaf-process-live-p j)
        (egaf-process-cancel j)))
    (setf (egaf-podcast-client-jobs client) nil)
    (dolist (tm (list (egaf-podcast-client-clock-timer client)
                      (egaf-podcast-client-sleep-timer client)
                      (egaf-podcast-client-dl-timer client)
                      (egaf-podcast-client-suggest-timer client)))
      (when (timerp tm) (ignore-errors (cancel-timer tm))))
    (setf (egaf-podcast-client-clock-timer client) nil
          (egaf-podcast-client-sleep-timer client) nil
          (egaf-podcast-client-dl-timer client) nil
          (egaf-podcast-client-suggest-timer client) nil
          (egaf-podcast-client-sleep-episode-id client) nil
          (egaf-podcast-client-status-polling client) nil)))

(defun egaf-podcast-api--cache-policy (cmd)
  "Return TTL seconds for read CMD, `'invalidate' for writes, or nil."
  (cond
   ((member cmd '("subscribe" "subscription-star" "add-feed" "import-opml"
                  "favorite-toggle" "bookmark-add" "bookmark-delete"
                  "mark-finished" "transcript-save" "download-episode"
                  "download-cancel" "delete-download" "refresh-home"))
    'invalidate)
   ((member cmd '("podcast-detail" "episode-detail" "transcript-read")) 120.0)
   ((member cmd '("category-content" "subscriptions" "favorites" "history"
                  "bookmarks-list" "search" "search-suggest"))
    45.0)
   (t nil)))

(defun egaf-podcast-api--rpc (client args callback &optional timeout)
  "Send NDJSON RPC ARGS over CLIENT worker with TTL cache and dedupe."
  (let* ((cmd (car args))
         (policy (egaf-podcast-api--cache-policy cmd))
         (ttl (and (numberp policy) policy))
         (cache (and (egaf-podcast-client-p client)
                     (egaf-podcast-client-response-cache client)))
         (inflight (and (egaf-podcast-client-p client)
                        (egaf-podcast-client-inflight-map client)))
         (now (float-time)))
    (when (eq policy 'invalidate)
      (egaf-podcast-api-clear-cache client))
    (let ((start-epoch (and (egaf-podcast-client-p client)
                            (egaf-podcast-client-cache-epoch client))))
      (cond
       ((and ttl cache
             (let ((hit (gethash args cache)))
               (and hit (> (car hit) now))))
        (egaf-podcast-api--deliver-safe callback (cdr (gethash args cache)) nil))
       ((and ttl inflight (gethash args inflight))
        (puthash args (cons callback (gethash args inflight)) inflight))
       (t
        (when (and ttl inflight)
          (puthash args (list callback) inflight))
        (let* ((finish
                (lambda (data err)
                  (when (and (eq policy 'invalidate) (null err)
                             (egaf-podcast-client-p client))
                    (egaf-podcast-api-clear-cache client))
                  (when (and ttl cache (null err) data
                             (eql start-epoch
                                  (egaf-podcast-client-cache-epoch client)))
                    (puthash args (cons (+ (float-time) ttl) data) cache))
                  (let ((waiters (if (and ttl inflight)
                                     (prog1 (nreverse (gethash args inflight))
                                       (remhash args inflight))
                                   (list callback))))
                    (dolist (cb waiters)
                      (egaf-podcast-api--deliver-safe cb data err)))))
               (worker (and (egaf-podcast-client-p client)
                            (egaf-podcast-api--ensure-worker client))))
          (if (process-live-p worker)
              (let* ((rid (cl-incf (egaf-podcast-client-worker-seq client)))
                     (pend (egaf-podcast-client-worker-pending client))
                     (eff-timeout (float (or timeout 25.0)))
                     (tm (run-at-time
                          eff-timeout nil
                          (lambda ()
                            (when-let* ((entry (gethash rid pend)))
                              (remhash rid pend)
                              (egaf-podcast-api--deliver-safe
                               (car entry) nil "请求超时，请稍后重试")))))
                     (line (concat (json-encode
                                    `((id . ,rid)
                                      (args . ,(vconcat args))
                                      (stateDir . ,(egaf-podcast-api--local-dir))
                                      (downloadDir . ,(egaf-podcast-api-download-dir))
                                      (mpvSock . ,(egaf-podcast-api--mpv-sock-path))
                                      (mpvBin . ,(or (egaf-podcast-api--mpv-executable)
                                                     "mpv"))))
                                   "\n")))
                (puthash rid (cons finish tm) pend)
                (condition-case err
                    (process-send-string worker line)
                  (error
                   (remhash rid pend)
                   (when (timerp tm) (ignore-errors (cancel-timer tm)))
                   (funcall finish nil (error-message-string err)))))
            (funcall finish nil
                     (if (null (egaf-podcast-api--node-executable))
                         (let ((ninfo (egaf-nodejs-info
                                       (and (boundp 'egaf-podcast-node-program)
                                            egaf-podcast-node-program)
                                       18)))
                           (format
                            "%s（可运行 M-x egaf-nodejs-install 一键安装内置运行时）"
                            (or (plist-get ninfo :detail)
                                "未检测到 Node.js 18+ 运行时")))
                       "播客后台服务启动失败")))))))))

;;;; Local SQLite WAL Persistence, Cross-View Optimistic Patching & Prefs

(defun egaf-podcast-api--set-current-episode (app ep)
  "Set `:current-episode' and primitive `:current-eid' together on APP."
  (let ((eid (and ep (plist-get ep :eid))))
    (egaf-set app :current-episode ep)
    (unless (equal eid (egaf-untracked (egaf-get app :current-eid)))
      (egaf-set app :current-eid eid))))

(defun egaf-podcast-api--map-if-changed (lst match-fn patch-fn)
  "Map PATCH-FN over items in LST where MATCH-FN holds; return `(CHANGED . NEXT)'."
  (let ((changed nil)
        (out nil))
    (dolist (item lst)
      (if (and item (funcall match-fn item))
          (let ((nxt (funcall patch-fn item)))
            (unless (equal nxt item)
              (setq changed t))
            (push nxt out))
        (push item out)))
    (if changed
        (cons t (nreverse out))
      (cons nil lst))))

(defun egaf-podcast-api--patch-podcast-everywhere (app pid patch-fn &optional next-subs)
  "Apply PATCH-FN to every podcast matching PID across all views on APP."
  (when (and app (egaf-live-p app) (stringp pid) (not (string-empty-p pid)))
    (let ((match-p (lambda (p) (equal (plist-get p :pid) pid)))
          (det (egaf-untracked (egaf-get app :podcast-detail)))
          (st (egaf-untracked (egaf-get app :user-stats))))
      (egaf-batch
        (if (consp next-subs)
            (egaf-set app :subscriptions next-subs)
          (if (eq next-subs 'empty)
              (egaf-set app :subscriptions nil)
            (let ((res (egaf-podcast-api--map-if-changed
                        (egaf-untracked (egaf-get app :subscriptions))
                        match-p patch-fn)))
              (when (car res)
                (egaf-set app :subscriptions (cdr res))))))
        (dolist (slot '(:discover-podcasts :discover-tech-podcasts
                        :category-podcasts :search-podcasts
                        :search-suggest-podcasts
                        :mileage-total :mileage-30d :mileage-7d))
          (let ((res (egaf-podcast-api--map-if-changed
                      (egaf-untracked (egaf-get app slot))
                      match-p patch-fn)))
            (when (car res)
              (egaf-set app slot (cdr res)))))
        (when det
          (let* ((dpod (plist-get det :podcast))
                 (pod-hit (and dpod (funcall match-p dpod)))
                 (rel-res (egaf-podcast-api--map-if-changed
                           (plist-get det :related) match-p patch-fn)))
            (when (or pod-hit (car rel-res))
              (let ((cp (copy-sequence det)))
                (when pod-hit
                  (plist-put cp :podcast (funcall patch-fn dpod)))
                (when (car rel-res)
                  (plist-put cp :related (cdr rel-res)))
                (egaf-set app :podcast-detail cp)))))
        (when st
          (let ((sub-cnt (length (egaf-untracked (egaf-get app :subscriptions)))))
            (unless (eql sub-cnt (plist-get st :subscription-count))
              (let ((cp-st (copy-sequence st)))
                (plist-put cp-st :subscription-count sub-cnt)
                (egaf-set app :user-stats cp-st)))))))))

(defun egaf-podcast-api--patch-episode-everywhere (app match-fn patch-fn)
  "Apply PATCH-FN to every episode matching MATCH-FN across all views on APP."
  (when (and app (egaf-live-p app))
    (let ((cur (egaf-untracked (egaf-get app :current-episode)))
          (det (egaf-untracked (egaf-get app :podcast-detail)))
          (bms (egaf-untracked (egaf-get app :all-bookmarks))))
      (egaf-batch
        (when (and cur (funcall match-fn cur))
          (let ((nxt (funcall patch-fn cur)))
            (unless (equal nxt cur)
              (egaf-podcast-api--set-current-episode app nxt))))
        (dolist (slot '(:inbox :queue :discover-episodes :editor-picks
                        :chart-hot :chart-trending :chart-new-star
                        :category-episodes :search-episodes
                        :favorites :history :downloads
                        :detail-search-episodes))
          (let ((res (egaf-podcast-api--map-if-changed
                      (egaf-untracked (egaf-get app slot))
                      match-fn patch-fn)))
            (when (car res)
              (egaf-set app slot (cdr res)))))
        (when det
          (let ((res (egaf-podcast-api--map-if-changed
                      (plist-get det :episodes) match-fn patch-fn)))
            (when (car res)
              (let ((cp (copy-sequence det)))
                (plist-put cp :episodes (cdr res))
                (egaf-set app :podcast-detail cp)))))
        (when bms
          (let ((bm-changed nil)
                (bm-out nil))
            (dolist (bm bms)
              (let ((bep (plist-get bm :episode)))
                (if (and bep (funcall match-fn bep))
                    (let ((cp (copy-sequence bm)))
                      (plist-put cp :episode (funcall patch-fn bep))
                      (setq bm-changed t)
                      (push cp bm-out))
                  (push bm bm-out))))
            (when bm-changed
              (egaf-set app :all-bookmarks (nreverse bm-out)))))))))

(defun egaf-podcast-api--merge-inbox-episodes (app new-eps)
  "Merge NEW-EPS into APP's `:inbox' sorted descending by `:pub-date'."
  (when (and app (egaf-live-p app) new-eps)
    (let ((seen (make-hash-table :test #'equal))
          (combined nil))
      (dolist (e (append new-eps (egaf-untracked (egaf-get app :inbox))))
        (when-let* ((eid (and e (plist-get e :eid))))
          (unless (gethash eid seen)
            (puthash eid t seen)
            (push e combined))))
      (let* ((sorted (sort (nreverse combined)
                           (lambda (a b)
                             (string> (or (plist-get a :pub-date) "")
                                      (or (plist-get b :pub-date) "")))))
             (capped (if (> (length sorted) 120)
                         (cl-subseq sorted 0 120)
                       sorted)))
        (egaf-set app :inbox
                  (cl-loop for e in capped for i from 0
                           collect (plist-put (copy-sequence e) :idx i)))))))

(defun egaf-podcast-api--queue-file ()
  "Return path to legacy fallback `queue.json'."
  (expand-file-name "queue.json" (egaf-podcast-api--local-dir)))

(defun egaf-podcast-api-save-local-queue (app)
  "Persist active queue, current episode, search history & region to SQLite WAL."
  (unless (egaf-podcast-api--mock-p)
    (when (and app (egaf-live-p app))
      (let* ((q (egaf-untracked (egaf-get app :queue)))
             (cur (egaf-untracked (egaf-get app :current-episode)))
             (cur-eid (or (and cur (plist-get cur :eid)) ""))
             (hist (egaf-untracked (egaf-get app :search-history)))
             (country (or (egaf-untracked (egaf-get app :directory-country)) "CN")))
        (if (egaf-db-available-p)
            (ignore-errors
              (egaf-podcast-db-save-queue-state cur-eid country hist q))
          (let* ((seen (egaf-untracked (egaf-get app :seen-podcasts)))
                 (prefs (egaf-untracked (egaf-get app :podcast-prefs)))
                 (seen-obj (let ((ht (make-hash-table :test #'equal)))
                             (dolist (pair seen)
                               (when (and (stringp (car pair)) (stringp (cdr pair)))
                                 (puthash (car pair) (cdr pair) ht)))
                             ht))
                 (prefs-obj (let ((ht (make-hash-table :test #'equal)))
                              (dolist (pair prefs)
                                (when (and (stringp (car pair)) (listp (cdr pair)))
                                  (puthash (car pair) (cdr pair) ht)))
                              ht)))
            (ignore-errors
              (egaf-podcast-api--write-json-file
               (egaf-podcast-api--queue-file)
               `(:currentEid ,cur-eid
                 :directoryCountry ,country
                 :searchHistory ,(vconcat (cl-remove-if-not #'stringp hist))
                 :seenPodcasts ,seen-obj
                 :podcastPrefs ,prefs-obj
                 :episodes ,(vconcat
                             (mapcar (lambda (e)
                                       `(:eid ,(plist-get e :eid)
                                         :pid ,(plist-get e :pid)
                                         :feedUrl ,(or (plist-get e :feed-url) "")
                                         :title ,(plist-get e :title)
                                         :podcastTitle ,(plist-get e :podcast-title)
                                         :podcastColor ,(or (plist-get e :podcast-color) "")
                                         :author ,(plist-get e :author)
                                         :duration ,(or (plist-get e :duration) 0)
                                         :pubDate ,(or (plist-get e :pub-date) "")
                                         :cover ,(or (plist-get e :cover) "")
                                         :audioUrl ,(or (plist-get e :audio-url) "")
                                         :shareUrl ,(or (plist-get e :share-url) "")
                                         :progressSec ,(or (plist-get e :progress-sec) 0)
                                         :isFinished ,(if (plist-get e :is-finished)
                                                          t :json-false)
                                         :localFile ,(or (plist-get e :local-file) "")))
                                     q)))
               #o600))))))))

(defvar egaf-podcast-api--save-timers (make-hash-table :test #'eq :weakness 'key)
  "Coalesced timers for non-blocking queue state writes in live GUI mode.")

(defun egaf-podcast-api-save-local-queue-async (app)
  "Schedule coalesced `egaf-podcast-api-save-local-queue'."
  (if (or noninteractive (egaf-podcast-api--mock-p))
      (egaf-podcast-api-save-local-queue app)
    (when (and app (egaf-live-p app))
      (when-let* ((old (gethash app egaf-podcast-api--save-timers)))
        (when (timerp old) (ignore-errors (cancel-timer old))))
      (puthash app
               (run-at-time
                0.12 nil
                (lambda ()
                  (remhash app egaf-podcast-api--save-timers)
                  (when (egaf-live-p app)
                    (egaf-podcast-api-save-local-queue app))))
               egaf-podcast-api--save-timers))))

(defun egaf-podcast-api--annotate-unread (podcasts seen-alist &optional inbox-eps)
  "Annotate PODCASTS `:has-unread' from SEEN-ALIST and unplayed INBOX-EPS."
  (let ((unplayed-pids (make-hash-table :test #'equal)))
    (dolist (ep inbox-eps)
      (let ((pid (plist-get ep :pid)))
        (when (and (stringp pid) (not (string-empty-p pid))
                   (not (plist-get ep :is-finished))
                   (<= (or (plist-get ep :progress-sec) 0) 10))
          (puthash pid (or (plist-get ep :pub-date) "") unplayed-pids))))
    (mapcar
     (lambda (pod)
       (let* ((pid (plist-get pod :pid))
              (latest (or (plist-get pod :latest-pub-date) ""))
              (seen (cdr (assoc pid seen-alist)))
              (inbox-latest (gethash pid unplayed-pids))
              (unread
               (cond
                ((and (stringp seen) (not (string-empty-p seen)))
                 (and (not (string-empty-p latest)) (string> latest seen)))
                ((plist-get pod :has-unread) t)
                (inbox-latest
                 (or (string-empty-p latest) (not (string< latest inbox-latest))))
                (t nil))))
         (if (eq (not (null (plist-get pod :has-unread))) (not (null unread)))
             pod
           (plist-put (copy-sequence pod) :has-unread (not (null unread))))))
     podcasts)))

(defun egaf-podcast-api-mark-podcast-seen (app pid &optional pub-date)
  "Record podcast PID as seen up to PUB-DATE (or today) and clear unread dot."
  (when (and app (egaf-live-p app) (stringp pid) (not (string-empty-p pid)))
    (let* ((stamp (if (and (stringp pub-date) (not (string-empty-p pub-date)))
                      pub-date
                    (format-time-string "%Y-%m-%d")))
           (seen (copy-alist (egaf-untracked (egaf-get app :seen-podcasts))))
           (cur (assoc pid seen))
           (changed nil))
      (if cur
          (when (string> stamp (or (cdr cur) ""))
            (setcdr cur stamp)
            (setq changed t))
        (push (cons pid stamp) seen)
        (setq changed t))
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-mark-podcast-seen pid stamp)))
      (let* ((subs (egaf-untracked (egaf-get app :subscriptions)))
             (had-unread nil)
             (next-subs
              (mapcar (lambda (p)
                        (if (and (equal (plist-get p :pid) pid)
                                 (plist-get p :has-unread))
                            (progn (setq had-unread t)
                                   (plist-put (copy-sequence p) :has-unread nil))
                          p))
                      subs)))
        (when (or changed had-unread)
          (egaf-batch
            (egaf-set app :seen-podcasts seen)
            (when had-unread (egaf-set app :subscriptions next-subs))))))))

(defun egaf-podcast-api-podcast-pref (app pid)
  "Return per-podcast preference plist `(:speed :skip-intro :skip-outro)'."
  (when (and app (stringp pid) (not (string-empty-p pid)))
    (cdr (assoc pid (egaf-untracked (egaf-get app :podcast-prefs))))))

(defun egaf-podcast-api-set-podcast-pref (app pid key val)
  "Update per-podcast preference KEY (`:speed', `:skip-intro', `:skip-outro')."
  (when (and app (egaf-live-p app) (stringp pid) (not (string-empty-p pid)))
    (let* ((prefs (copy-alist (egaf-untracked (egaf-get app :podcast-prefs))))
           (cur (copy-sequence (cdr (assoc pid prefs))))
           (next (if val
                     (plist-put cur key val)
                   (let ((out nil) (p cur))
                     (while p
                       (unless (eq (car p) key)
                         (setq out (cons (cadr p) (cons (car p) out))))
                       (setq p (cddr p)))
                     (nreverse out))))
           (cleaned (cl-remove pid prefs :key #'car :test #'equal))
           (final (if next (cons (cons pid next) cleaned) cleaned)))
      (egaf-set app :podcast-prefs final)
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-set-podcast-pref pid next)))
      (when (and (eq key :speed) (numberp val))
        (let ((cur-ep (egaf-untracked (egaf-get app :current-episode))))
          (when (and cur-ep (equal (plist-get cur-ep :pid) pid))
            (egaf-podcast-api-set-speed (egaf-untracked (egaf-get app :client))
                                        app val))))
      (egaf-podcast-api-notify
       app (if next "已保存本节目专属播放偏好" "已恢复本节目默认播放设置")
       'success 1.6))))

(defun egaf-podcast-api--sync-derived-indices (app &optional pos-override)
  "Update discrete `:active-tx-idx' and `:active-ch-idx' ONLY when changed."
  (when (and app (egaf-live-p app))
    (let* ((pos (float (or pos-override
                           (egaf-untracked (egaf-get app :pos-sec))
                           0.0)))
           (tlines (egaf-untracked (egaf-get app :transcript-lines)))
           (next-tx (if tlines
                        (egaf-podcast-api-active-transcript-index tlines pos)
                      -1))
           (cur-tx (egaf-untracked (egaf-get app :active-tx-idx -1)))
           (chs (egaf-untracked (egaf-get app :current-chapters)))
           (next-ch
            (let ((hit -1) (i 0))
              (dolist (ch chs)
                (when (<= (plist-get ch :sec) (+ pos 1.0))
                  (setq hit i))
                (setq i (1+ i)))
              hit))
           (cur-ch (egaf-untracked (egaf-get app :active-ch-idx -1))))
      (when (or (not (eql next-tx cur-tx))
                (not (eql next-ch cur-ch)))
        (egaf-batch
          (unless (eql next-tx cur-tx)
            (egaf-set app :active-tx-idx next-tx))
          (unless (eql next-ch cur-ch)
            (egaf-set app :active-ch-idx next-ch)))))))

(defun egaf-podcast-api--refresh-current-chapters (app episode)
  "Recompute and cache `:current-chapters' on APP for EPISODE."
  (when (and app (egaf-live-p app))
    (let* ((podlove (and episode (plist-get episode :chapters)))
           (raw (and episode (plist-get episode :shownotes)))
           (clean (if (and (stringp raw) (not (string-empty-p raw)))
                      (egaf-podcast-api-clean-shownotes raw)
                    ""))
           (chs (or (and podlove (consp podlove) podlove)
                    (if (string-empty-p clean)
                        nil
                      (egaf-podcast-api-extract-timestamps
                       clean (plist-get episode :duration))))))
      (egaf-set app :current-chapters chs)
      (egaf-podcast-api--sync-derived-indices app))))

(defvar egaf-podcast-api--mirroring nil
  "Guard preventing recursive state mirroring between main app and sidebar.")

(defun egaf-podcast-api--mirror-sibling (app)
  "Mirror live playback, queue, and style state to sibling GUI instance."
  (unless egaf-podcast-api--mirroring
    (let* ((egaf-podcast-api--mirroring t)
           (my-name (and (egaf-live-p app) (egaf-app-name app)))
           (other-name (cond ((eq my-name 'egaf-podcast) 'egaf-podcast-sidebar)
                             ((eq my-name 'egaf-podcast-sidebar) 'egaf-podcast)
                             (t nil)))
           (other (and other-name (egaf-app-find other-name))))
      (when (and other (egaf-live-p other) (not (eq other app))
                 (or (egaf-untracked (egaf-get app :local-hydrated))
                     (egaf-untracked (egaf-get app :current-episode))
                     (egaf-untracked (egaf-get app :queue))))
        (let ((keys '(:current-episode :current-eid :queue :play-state :pos-sec
                      :dur-sec :playback-speed :volume :muted :trim-silence
                      :voice-boost :sleep-mode :bookmarks :all-bookmarks
                      :waveform-bins :transcript-lines :transcript-status
                      :current-chapters :active-tx-idx :active-ch-idx)))
          (egaf-batch
            (egaf-set other :local-hydrated t)
            (dolist (k keys)
              (let ((v (egaf-untracked (egaf-get app k))))
                (unless (equal v (egaf-untracked (egaf-get other k)))
                  (egaf-set other k v))))))
        (let ((thm (egaf-untracked (egaf-get app :theme)))
              (fnt (egaf-untracked (egaf-get app :font-preset))))
          (when (or (not (eq thm (egaf-untracked (egaf-get other :theme))))
                    (not (eq fnt (egaf-untracked (egaf-get other :font-preset)))))
            (egaf-podcast-ui-apply-style other thm fnt)))))))

(defun egaf-podcast-api--default-categories (&optional country)
  "Return built-in regional directory genre tabs for COUNTRY (`\"CN\"' or `\"US\"')."
  (if (equal country "US")
      '((:id "1318" :name "Technology")
        (:id "1321" :name "Business")
        (:id "1489" :name "News")
        (:id "1324" :name "Society & Culture")
        (:id "1533" :name "Science")
        (:id "1304" :name "Education")
        (:id "1487" :name "History")
        (:id "1301" :name "Arts")
        (:id "1512" :name "Health & Fitness")
        (:id "1303" :name "Comedy"))
    '((:id "1318" :name "科技")
      (:id "1321" :name "商业")
      (:id "1324" :name "社会与文化")
      (:id "1489" :name "新闻")
      (:id "1304" :name "教育")
      (:id "1487" :name "历史")
      (:id "1301" :name "艺术")
      (:id "1512" :name "健康与生活")
      (:id "1303" :name "喜剧与闲聊")
      (:id "1488" :name "故事与纪实")
      (:id "1309" :name "影视")
      (:id "1310" :name "音乐"))))

(defun egaf-podcast-api-hydrate-local (client app)
  "Hydrate APP's initial state in `< 2 ms' from C SQLite WAL (`podcast.sqlite')."
  (when (and app (egaf-live-p app))
    (egaf-set app :local-hydrated t))
  (if (egaf-podcast-api--mock-p)
      (let* ((pods (egaf-podcast-api--mock-podcasts))
             (subs (cl-remove-if-not (lambda (p) (plist-get p :subscribed)) pods))
             (eps (egaf-podcast-api--mock-episodes))
             (first-ep (car eps)))
        (egaf-batch
          (egaf-set app :user-stats
                    (list :total-played-seconds 462000
                          :last-seven-day-seconds 31200
                          :last-thirty-day-seconds 118800
                          :subscription-count (length subs)))
          (egaf-set app :mileage-total pods)
          (egaf-set app :mileage-30d (cl-subseq pods 0 4))
          (egaf-set app :mileage-7d (cl-subseq pods 0 3))
          (egaf-set app :categories (egaf-podcast-api--mock-categories))
          (egaf-set app :search-presets (egaf-podcast-api--mock-search-presets "CN"))
          (egaf-set app :subscriptions subs)
          (egaf-set app :inbox eps)
          (egaf-set app :discover-episodes eps)
          (egaf-set app :discover-podcasts pods)
          (egaf-set app :discover-tech-podcasts (cl-subseq pods 0 3))
          (egaf-set app :editor-picks (cl-subseq eps 0 3))
          (egaf-set app :chart-hot eps)
          (egaf-set app :chart-trending (reverse eps))
          (egaf-set app :chart-new-star (cl-subseq eps 0 2))
          (egaf-set app :favorites
                    (cl-remove-if-not (lambda (e) (plist-get e :favorited)) eps))
          (egaf-set app :history eps)
          (egaf-set app :downloads (list (nth 2 eps)))
          (egaf-set app :queue (copy-sequence eps))
          (egaf-podcast-api--set-current-episode app first-ep)
          (egaf-set app :pos-sec (float (or (plist-get first-ep :progress-sec) 0)))
          (egaf-set app :dur-sec (float (max 1 (or (plist-get first-ep :duration) 1))))
          (egaf-set app :bookmarks (egaf-podcast-api--mock-bookmarks))
          (egaf-set app :all-bookmarks (egaf-podcast-api--mock-all-bookmarks))
          (egaf-set app :waveform-bins (egaf-podcast-api--mock-waveform-bins))
          (egaf-set app :transcript-lines (egaf-podcast-api--mock-transcript))
          (egaf-set app :transcript-status 'available)
          (egaf-set app :loading nil))
        (egaf-podcast-api--refresh-current-chapters app first-ep))
    (if (egaf-podcast-db-open)
        (let* ((qstate (egaf-podcast-db-queue-state))
               (pseen (egaf-podcast-db-prefs-and-seen))
               (seen-alist (plist-get pseen :seen))
               (prefs-alist (plist-get pseen :prefs))
               (country (let ((c (or (plist-get qstate :country)
                                     (egaf-untracked (egaf-get app :directory-country))
                                     "CN")))
                          (if (member c '("CN" "US")) c "CN")))
               (sub-sort (egaf-untracked (egaf-get app :sub-sort 'updated)))
               (inbox (egaf-podcast-db-inbox 120))
               (raw-subs (egaf-podcast-db-subscriptions sub-sort))
               (subs (egaf-podcast-api--annotate-unread raw-subs seen-alist inbox))
               (sub-map (let ((ht (make-hash-table :test #'equal)))
                          (dolist (s subs) (puthash (plist-get s :pid) s ht))
                          ht))
               (patch-sub
                (lambda (p)
                  (let* (( norm (egaf-podcast-api--norm-podcast p))
                         (hit (and norm (gethash (plist-get norm :pid) sub-map))))
                    (if hit
                        (let ((cp (copy-sequence norm)))
                          (plist-put cp :subscribed t)
                          (plist-put cp :starred (plist-get hit :starred))
                          cp)
                      norm))))
               (favs (egaf-podcast-db-favorites 200))
               (hist (egaf-podcast-db-history 200))
               (dls (egaf-podcast-db-downloads))
               (all-bms (egaf-podcast-db-all-bookmarks))
               (lstats (egaf-podcast-db-listening-stats))
               (disc-pair (egaf-podcast-db-directory-cache (format "discover:%s" country)))
               (disc-pl (cdr disc-pair))
               (disc-pods (delq nil (mapcar patch-sub (plist-get disc-pl :podcasts))))
               (tech-pods (delq nil (mapcar patch-sub (plist-get disc-pl :techPodcasts))))
               (hot (cl-loop for e in (plist-get disc-pl :hotEpisodes)
                             for i from 0
                             for n = (egaf-podcast-api--norm-episode e i)
                             when n collect n))
               (trend (cl-loop for e in (plist-get disc-pl :trendingEpisodes)
                               for i from 0
                               for n = (egaf-podcast-api--norm-episode e i)
                               when n collect n))
               (star (cl-loop for e in (plist-get disc-pl :newStarEpisodes)
                              for i from 0
                              for n = (egaf-podcast-api--norm-episode e i)
                              when n collect n))
               (q-eps (or (plist-get qstate :episodes)
                          (and (or inbox hot)
                               (cl-subseq (or inbox hot)
                                          0 (min 8 (length (or inbox hot)))))))
               (cid (plist-get qstate :current-eid))
               (base-cur (or (and (stringp cid) (not (string-empty-p cid))
                                  (cl-find cid q-eps
                                           :key (lambda (e) (plist-get e :eid))
                                           :test #'equal))
                             (car q-eps)))
               (cur (or (and base-cur
                             (egaf-podcast-db-episode-full (plist-get base-cur :eid)))
                        base-cur))
               (cur-bms (and cur (egaf-podcast-db-episode-bookmarks
                                  (plist-get cur :eid))))
               (cur-tx (and cur (egaf-podcast-db-transcript
                                 (plist-get cur :eid)))))
          (egaf-batch
            (egaf-set app :directory-country country)
            (egaf-set app :categories (egaf-podcast-api--default-categories country))
            (egaf-set app :search-presets (egaf-podcast-api--mock-search-presets country))
            (when (plist-get qstate :search-history)
              (egaf-set app :search-history (plist-get qstate :search-history)))
            (when seen-alist (egaf-set app :seen-podcasts seen-alist))
            (when prefs-alist (egaf-set app :podcast-prefs prefs-alist))
            (when lstats
              (egaf-set app :user-stats (plist-get lstats :stats))
              (egaf-set app :mileage-total (plist-get lstats :mileage-total))
              (egaf-set app :mileage-30d (plist-get lstats :mileage-30d))
              (egaf-set app :mileage-7d (plist-get lstats :mileage-7d)))
            (egaf-set app :subscriptions subs)
            (egaf-set app :inbox inbox)
            (egaf-set app :favorites favs)
            (egaf-set app :history hist)
            (egaf-set app :downloads dls)
            (egaf-set app :all-bookmarks all-bms)
            (when (or hot inbox)
              (let (( src (or hot inbox)))
                (egaf-set app :discover-episodes src)
                (egaf-set app :editor-picks
                          (cl-subseq src 0 (min 6 (length src))))))
            (when disc-pods (egaf-set app :discover-podcasts disc-pods))
            (when tech-pods (egaf-set app :discover-tech-podcasts tech-pods))
            (when hot (egaf-set app :chart-hot hot))
            (when (or trend hot) (egaf-set app :chart-trending (or trend hot)))
            (when (or star hot) (egaf-set app :chart-new-star (or star hot)))
            (when q-eps (egaf-set app :queue q-eps))
            (when cur
              (egaf-podcast-api--set-current-episode app cur)
              (egaf-set app :pos-sec (float (or (plist-get cur :progress-sec) 0)))
              (egaf-set app :dur-sec
                        (float (max 1 (or (plist-get cur :duration) 1))))
              (egaf-set app :bookmarks cur-bms)
              (egaf-set app :waveform-bins
                        (egaf-podcast-api--bins-from-bookmarks
                         cur-bms (or (plist-get cur :duration) 1800)))
              (when cur-tx
                (egaf-set app :transcript-lines cur-tx)
                (egaf-set app :transcript-status 'available)))
            (when (or subs inbox disc-pods)
              (egaf-set app :loading nil)))
          (when cur
            (egaf-podcast-api--refresh-current-chapters app cur)
            (when (or (string-empty-p (or (plist-get cur :shownotes) ""))
                      (and (null cur-tx)
                           (not (string-empty-p
                                 (or (plist-get cur :transcript-url) "")))))
              (egaf-podcast-api-load-episode-extras client app cur))))
      (when-let* ((saved (egaf-podcast-api--read-json-file
                          (egaf-podcast-api--queue-file))))
        (let* ((eps (cl-loop for raw in (plist-get saved :episodes)
                             for i from 0
                             for n = (egaf-podcast-api--norm-episode raw i)
                             when n collect n))
               (cid (plist-get saved :currentEid))
               (country (plist-get saved :directoryCountry))
               (cur (or (and (stringp cid) (not (string-empty-p cid))
                             (cl-find cid eps :key (lambda (e) (plist-get e :eid))
                                      :test #'equal))
                        (car eps))))
          (egaf-batch
            (when (member country '("CN" "US"))
              (egaf-set app :directory-country country))
            (when eps (egaf-set app :queue eps))
            (when cur
              (egaf-podcast-api--set-current-episode app cur)
              (egaf-set app :pos-sec (float (or (plist-get cur :progress-sec) 0)))
              (egaf-set app :dur-sec
                        (float (max 1 (or (plist-get cur :duration) 1))))))
          (when cur
            (egaf-podcast-api--refresh-current-chapters app cur)
            (egaf-podcast-api-load-episode-extras client app cur)))))
    (egaf-podcast-api-poll-status client app #'ignore)))

(defun egaf-podcast-api--fire-hooks (client app)
  "Run episode/state hooks and mirror state to sibling GUI instance."
  (when (and (egaf-podcast-client-p client) app (egaf-live-p app))
    (egaf-podcast-api--sync-derived-indices app)
    (let* ((ep (egaf-untracked (egaf-get app :current-episode)))
           (eid (and ep (plist-get ep :eid)))
           (st (egaf-untracked (egaf-get app :play-state)))
           (tidx (egaf-untracked (egaf-get app :active-tx-idx -1)))
           (spd (egaf-untracked (egaf-get app :playback-speed)))
           (vol (egaf-untracked (egaf-get app :volume)))
           (muted (egaf-untracked (egaf-get app :muted)))
           (sig (list st eid tidx spd vol muted)))
      (when (and eid (not (equal eid (egaf-podcast-client-last-episode-id client))))
        (setf (egaf-podcast-client-last-episode-id client) eid)
        (run-hook-with-args 'egaf-podcast-episode-change-hook ep))
      (egaf-podcast-api--mirror-sibling app)
      (unless (equal sig (egaf-podcast-client-last-hook-sig client))
        (setf (egaf-podcast-client-last-hook-sig client) sig)
        (run-hook-with-args 'egaf-podcast-state-change-hook app)))))

;;;; Data Hydration, RSS Feeds, OPML & Discovery

(defun egaf-podcast-api--sub-sort-string (sort-mode)
  "Map Elisp subscription SORT-MODE symbol to worker `sortBy' parameter."
  (pcase sort-mode
    ('subscribed "subscribedAt")
    ('starred    "starred")
    (_           "latestEpisodePubDate")))

(defun egaf-podcast-api-load-subscriptions (client app sort-mode)
  "Sort subscribed podcasts on APP by SORT-MODE (`< 0.3 ms' via C SQLite)."
  (let* ((eff (if (memq sort-mode '(updated subscribed starred))
                  sort-mode 'updated))
         (sort-str (egaf-podcast-api--sub-sort-string eff)))
    (egaf-batch
      (egaf-set app :sub-sort eff)
      (egaf-set app :inbox-limit 24))
    (cond
     ((egaf-podcast-api--mock-p)
      (let* ((cur (copy-sequence (egaf-untracked (egaf-get app :subscriptions))))
             (sorted
              (pcase eff
                ('subscribed (reverse cur))
                ('starred
                 (append (cl-remove-if-not (lambda (p) (plist-get p :starred)) cur)
                         (cl-remove-if (lambda (p) (plist-get p :starred)) cur)))
                (_ (cl-remove-if-not (lambda (p) (plist-get p :subscribed))
                                     (egaf-podcast-api--mock-podcasts))))))
        (egaf-set app :subscriptions sorted)))
     ((egaf-podcast-db-open)
      (let* ((raw-subs (egaf-podcast-db-subscriptions eff))
             (subs (egaf-podcast-api--annotate-unread
                    raw-subs
                    (egaf-untracked (egaf-get app :seen-podcasts))
                    (egaf-untracked (egaf-get app :inbox)))))
        (egaf-batch
          (egaf-set app :sub-sort-loading nil)
          (egaf-set app :subscriptions subs))))
     (t
      (egaf-set app :sub-sort-loading t)
      (egaf-podcast-api--rpc
       client (list "subscriptions" (json-encode `((sortBy . ,sort-str))))
       (lambda (data err)
         (when (egaf-live-p app)
           (egaf-set app :sub-sort-loading nil)
           (if err
               (egaf-podcast-api-notify
                app (format "订阅排序加载失败：%s" err) 'warning 2.2)
             (when (eq (egaf-untracked (egaf-get app :sub-sort)) eff)
               (let* ((raw-subs (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                  (plist-get data :podcasts))))
                      (subs (egaf-podcast-api--annotate-unread
                             raw-subs
                             (egaf-untracked (egaf-get app :seen-podcasts))
                             (egaf-untracked (egaf-get app :inbox)))))
                 (egaf-set app :subscriptions subs)))))))))))

(defun egaf-podcast-api-load-home (client app &optional force)
  "Hydrate from SQLite WAL immediately, then background-revalidate only if stale."
  (if (egaf-podcast-api--mock-p)
      (egaf-podcast-api-hydrate-local client app)
    (unless (egaf-untracked (egaf-get app :local-hydrated))
      (egaf-podcast-api-hydrate-local client app))
    (let* ((country (or (egaf-untracked (egaf-get app :directory-country)) "CN"))
           (now-ms (floor (* 1000.0 (float-time))))
           (min-sub-ts (egaf-podcast-db-min-sub-fetched-at))
           (disc-hit (egaf-podcast-db-directory-cache (format "discover:%s" country)))
           (subs-fresh (or (= min-sub-ts -1)
                           (and (> min-sub-ts 0)
                                (< (- now-ms min-sub-ts) (* 15 60 1000)))))
           (disc-fresh (and disc-hit
                            (> (car disc-hit) 0)
                            (< (- now-ms (car disc-hit)) (* 2 60 60 1000))))
           (has-warm-ui (or (egaf-untracked (egaf-get app :discover-podcasts))
                            (egaf-untracked (egaf-get app :inbox)))))
      (if (and (not force) subs-fresh disc-fresh has-warm-ui)
          (egaf-batch
            (egaf-set app :loading nil)
            (egaf-set app :home-error nil))
        (egaf-batch
          (unless has-warm-ui
            (egaf-set app :loading t))
          (egaf-set app :home-error nil))
        (let ((sort-str (egaf-podcast-api--sub-sort-string
                         (egaf-untracked (egaf-get app :sub-sort 'updated))))
              (cmd (if force "refresh-home" "home-bundle")))
          (egaf-podcast-api--rpc
           client (list cmd (json-encode `((subSortBy . ,sort-str)
                                           (country . ,country))))
           (lambda (data err)
             (when (egaf-live-p app)
               (egaf-set app :loading nil)
               (if err
                   (unless (or has-warm-ui
                               (member err '("Worker stopped" "Worker exited")))
                     (egaf-set app :home-error err)
                     (egaf-podcast-api-notify
                      app (format "加载失败：%s" err) 'warning 2.8))
                 (egaf-set app :home-error nil)
                 (let* ((st (plist-get data :stats))
                        (mileage (plist-get data :mileage))
                        (m-total (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                   (plist-get mileage :total))))
                        (m-30d (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                 (plist-get mileage :thirtyDays))))
                        (m-7d (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                (plist-get mileage :sevenDays))))
                        (inbox (cl-loop for e in (plist-get data :inbox)
                                        for i from 0
                                        for n = (egaf-podcast-api--norm-episode e i)
                                        when n collect n))
                        (disc (plist-get data :discover))
                        (disc-eps (cl-loop for e in (plist-get disc :episodes)
                                           for i from 0
                                           for n = (egaf-podcast-api--norm-episode e i)
                                           when n collect n))
                        (disc-pods (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                     (plist-get disc :podcasts))))
                        (tech-pods (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                     (plist-get disc :techPodcasts))))
                        (picks (cl-loop for e in (plist-get disc :editorPicks)
                                        for i from 0
                                        for n = (egaf-podcast-api--norm-episode e i)
                                        when n collect n))
                        (charts (plist-get data :charts))
                        (hot (cl-loop for e in (plist-get charts :hot)
                                      for i from 0
                                      for n = (egaf-podcast-api--norm-episode e i)
                                      when n collect n))
                        (trend (cl-loop for e in (plist-get charts :trending)
                                        for i from 0
                                        for n = (egaf-podcast-api--norm-episode e i)
                                        when n collect n))
                        (star (cl-loop for e in (plist-get charts :newStar)
                                       for i from 0
                                       for n = (egaf-podcast-api--norm-episode e i)
                                       when n collect n))
                        (raw-subs (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                    (plist-get data :subscriptions))))
                        (subs (egaf-podcast-api--annotate-unread
                               raw-subs
                               (egaf-untracked (egaf-get app :seen-podcasts))
                               inbox))
                        (cats (cl-loop for c in (plist-get data :categories)
                                       for nm = (plist-get c :name)
                                       for cid = (format "%s" (or (plist-get c :id) ""))
                                       when (and (stringp nm) (not (string-empty-p nm)))
                                       collect (list :id cid :name nm)))
                        (presets (cl-loop for p in (plist-get data :searchPresets)
                                          for s = (cond ((stringp p) p)
                                                        ((listp p)
                                                         (or (plist-get p :text)
                                                             (plist-get p :keyword)))
                                                        (t nil))
                                          when (and (stringp s)
                                                    (not (string-empty-p s)))
                                          collect s))
                        (favs (cl-loop for e in (plist-get data :favorites)
                                       for i from 0
                                       for n = (egaf-podcast-api--norm-episode e i)
                                       when n collect n))
                        (hist (cl-loop for e in (plist-get data :history)
                                       for i from 0
                                       for n = (egaf-podcast-api--norm-episode e i)
                                       when n collect n))
                        (all-bms (delq nil (mapcar
                                            #'egaf-podcast-api--norm-bookmark-hub-item
                                            (plist-get data :allBookmarks))))
                        (dls (cl-loop for e in (plist-get data :downloads)
                                      for i from 0
                                      for n = (egaf-podcast-api--norm-episode e i)
                                      when n collect n))
                        (cur-q (egaf-untracked (egaf-get app :queue)))
                        (prev-cur (egaf-untracked (egaf-get app :current-episode))))
                   (egaf-batch
                     (egaf-set app :user-stats
                               (and st
                                    (list :total-played-seconds
                                          (or (plist-get st :totalPlayedSeconds) 0)
                                          :last-seven-day-seconds
                                          (or (plist-get st :lastSevenDaySeconds) 0)
                                          :last-thirty-day-seconds
                                          (or (plist-get st :lastThirtyDaySeconds) 0)
                                          :subscription-count
                                          (or (plist-get st :subscriptionCount)
                                              (length subs)))))
                     (egaf-set app :mileage-total m-total)
                     (egaf-set app :mileage-30d m-30d)
                     (egaf-set app :mileage-7d m-7d)
                     (when cats (egaf-set app :categories cats))
                     (when presets (egaf-set app :search-presets presets))
                     (egaf-set app :inbox inbox)
                     (when disc-eps (egaf-set app :discover-episodes disc-eps))
                     (when disc-pods (egaf-set app :discover-podcasts disc-pods))
                     (when tech-pods (egaf-set app :discover-tech-podcasts tech-pods))
                     (when picks (egaf-set app :editor-picks picks))
                     (when hot (egaf-set app :chart-hot hot))
                     (when trend (egaf-set app :chart-trending trend))
                     (when star (egaf-set app :chart-new-star star))
                     (egaf-set app :subscriptions subs)
                     (egaf-set app :favorites favs)
                     (egaf-set app :history hist)
                     (egaf-set app :all-bookmarks all-bms)
                     (egaf-set app :downloads dls)
                     (when (and (null cur-q) (or inbox hot))
                       (egaf-set app :queue
                                 (cl-subseq (or inbox hot)
                                            0 (min 8 (length (or inbox hot))))))
                     (when (and (null (egaf-untracked (egaf-get app :current-episode)))
                                (or inbox hot))
                       (let ((fe (car (or inbox hot))))
                         (egaf-podcast-api--set-current-episode app fe)
                         (egaf-set app :pos-sec
                                   (float (or (plist-get fe :progress-sec) 0)))
                         (egaf-set app :dur-sec
                                   (float (max 1 (or (plist-get fe :duration) 1)))))))
                   (let ((now-cur (egaf-untracked (egaf-get app :current-episode))))
                     (when (and now-cur (null prev-cur))
                       (egaf-podcast-api--refresh-current-chapters app now-cur)
                       (egaf-podcast-api-load-episode-extras client app now-cur)))
                   (when force
                     (egaf-podcast-api-notify
                      app "订阅与发现页已更新" 'success 1.8))))))
           40.0))))))

(defun egaf-podcast-api-switch-country (client app &optional country)
  "Toggle or set public podcast directory COUNTRY (`\"CN\"' or `\"US\"')."
  (let* ((cur (or (egaf-untracked (egaf-get app :directory-country)) "CN"))
         (next (cond
                ((member country '("CN" "US")) country)
                ((equal cur "US") "CN")
                (t "US"))))
    (egaf-batch
      (egaf-set app :directory-country next)
      (egaf-set app :search-presets (egaf-podcast-api--mock-search-presets next)))
    (egaf-podcast-api-save-local-queue-async app)
    (if (egaf-podcast-api--mock-p)
        (egaf-set app :discover-podcasts
                  (reverse (egaf-untracked (egaf-get app :discover-podcasts))))
      (egaf-podcast-api-clear-cache client)
      (egaf-podcast-api-load-home client app t)
      (when (and (eq (egaf-untracked (egaf-get app :discover-sub)) 'categories)
                 (egaf-untracked (egaf-get app :discover-cat-id)))
        (egaf-podcast-api-load-category
         client app
         (egaf-untracked (egaf-get app :discover-cat-id))
         (egaf-untracked (egaf-get app :discover-cat))))
      (when (and (eq (egaf-untracked (egaf-get app :nav)) 'search)
                 (not (string-empty-p
                       (or (egaf-untracked (egaf-get app :search-query)) ""))))
        (egaf-podcast-api-search
         client app (egaf-untracked (egaf-get app :search-query)))))
    (egaf-podcast-api-notify
     app (format "已切换至%s开放播客目录"
                 (if (equal next "US") "全球 (Global)" "中文"))
     'info 1.8)))

(defun egaf-podcast-api-refresh-discover (client app)
  "Rotate or refresh recommended podcast episodes on APP."
  (let ((cur (egaf-untracked (egaf-get app :discover-episodes))))
    (if (> (length cur) 2)
        (let ((rotated (append (nthcdr 2 cur) (cl-subseq cur 0 2))))
          (egaf-set app :discover-episodes rotated)
          (egaf-podcast-api-notify app "已换一批精选单集" 'info 1.5))
      (egaf-podcast-api-load-home client app t))))

(defun egaf-podcast-api-load-category (client app cat-id cat-name &optional tab-sym)
  "Load podcasts and featured episodes for directory genre CAT-ID / CAT-NAME."
  (if (or (null cat-id) (equal cat-id "") (equal cat-id "all"))
      (egaf-batch
        (egaf-set app :discover-cat "全部")
        (egaf-set app :discover-cat-id nil)
        (egaf-set app :category-loading nil))
    (let* ((eff-tab (or tab-sym (egaf-untracked (egaf-get app :category-tab)) 'hot))
           (api-tab (pcase eff-tab
                      ('recommend "RECOMMEND")
                      ('all       "ALL")
                      (_          "HOT")))
           (country (or (egaf-untracked (egaf-get app :directory-country)) "CN"))
           (gen (cl-incf (egaf-podcast-client-category-gen client))))
      (if (egaf-podcast-api--mock-p)
          (let* ((all-pods (egaf-podcast-api--mock-podcasts))
                 (all-eps (egaf-podcast-api--mock-episodes))
                 (ord-eps (if (eq eff-tab 'recommend) (reverse all-eps) all-eps))
                 (ord-pods (if (eq eff-tab 'all) (reverse all-pods) all-pods)))
            (egaf-batch
              (egaf-set app :discover-cat (or cat-name "分类"))
              (egaf-set app :discover-cat-id cat-id)
              (egaf-set app :category-tab eff-tab)
              (egaf-set app :category-podcasts ord-pods)
              (egaf-set app :category-episodes ord-eps)
              (egaf-set app :category-loading nil)))
        (let* ((ckey (format "category:%s:%s:%s" country cat-id api-tab))
               (cached (egaf-podcast-db-directory-cache ckey))
               (now-ms (floor (* 1000.0 (float-time))))
               (fresh-p (and cached
                             (> (car cached) 0)
                             (< (- now-ms (car cached)) (* 2 60 60 1000))))
               (subs (egaf-untracked (egaf-get app :subscriptions)))
               (sub-map (let ((ht (make-hash-table :test #'equal)))
                          (dolist (s subs) (puthash (plist-get s :pid) s ht))
                          ht))
               (norm-cat-pod
                (lambda (p)
                  (let* ((n (egaf-podcast-api--norm-podcast p))
                         (hit (and n (gethash (plist-get n :pid) sub-map))))
                    (if hit
                        (let ((cp (copy-sequence n)))
                          (plist-put cp :subscribed t)
                          (plist-put cp :starred (plist-get hit :starred))
                          cp)
                      n)))))
          (if cached
              (let ((c-pods (delq nil (mapcar norm-cat-pod
                                              (plist-get (cdr cached) :podcasts))))
                    (c-eps (cl-loop for e in (plist-get (cdr cached) :episodes)
                                    for i from 0
                                    for n = (egaf-podcast-api--norm-episode e i)
                                    when n collect n)))
                (egaf-batch
                  (egaf-set app :discover-cat (or cat-name "分类"))
                  (egaf-set app :discover-cat-id cat-id)
                  (egaf-set app :category-tab eff-tab)
                  (egaf-set app :category-podcasts c-pods)
                  (egaf-set app :category-episodes c-eps)
                  (egaf-set app :category-loading nil)))
            (egaf-batch
              (egaf-set app :discover-cat (or cat-name "分类"))
              (egaf-set app :discover-cat-id cat-id)
              (egaf-set app :category-tab eff-tab)
              (egaf-set app :category-loading t)))
          (unless fresh-p
            (egaf-podcast-api--rpc
             client (list "category-content"
                          (json-encode `((categoryId . ,cat-id)
                                         (tab . ,api-tab)
                                         (country . ,country))))
             (lambda (data err)
               (when (and (egaf-live-p app)
                          (eql gen (egaf-podcast-client-category-gen client)))
                 (egaf-set app :category-loading nil)
                 (if err
                     (unless cached
                       (egaf-podcast-api-notify app err 'warning 2.4))
                   (egaf-batch
                     (egaf-set app :category-podcasts
                               (delq nil (mapcar norm-cat-pod
                                                 (plist-get data :podcasts))))
                     (egaf-set app :category-episodes
                               (cl-loop for e in (plist-get data :episodes)
                                        for i from 0
                                        for n = (egaf-podcast-api--norm-episode e i)
                                        when n collect n)))))))))))))

(defun egaf-podcast-api-add-feed (client app url-or-link)
  "Subscribe to an RSS feed URL or play a public episode URL-OR-LINK."
  (let ((clean (string-trim (or url-or-link ""))))
    (if (string-empty-p clean)
        (egaf-podcast-api-notify app "请输入 RSS 地址或公开单集链接" 'warning 2.0)
      (if (egaf-podcast-api--mock-p)
          (let ((pod (car (egaf-podcast-api--mock-podcasts))))
            (egaf-set app :add-feed-open nil)
            (egaf-set app :nav 'podcast-detail)
            (egaf-podcast-api-open-podcast client app pod))
        (egaf-podcast-api-notify app "正在解析播客 RSS 或公开链接…" 'info 2.0)
        (egaf-podcast-api--rpc
         client (list "add-feed" (json-encode `((url . ,clean))))
         (lambda (data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-podcast-api-notify app err 'danger 2.8)
               (egaf-batch
                 (egaf-set app :add-feed-open nil)
                 (egaf-set app :add-feed-draft ""))
               (if (equal (plist-get data :kind) "episode")
                   (when-let* ((ep (egaf-podcast-api--norm-episode
                                    (plist-get data :episode))))
                     (egaf-podcast-api-play-episode client app ep))
                 (let ((pod (egaf-podcast-api--norm-podcast
                             (plist-get data :podcast)))
                       (eps (cl-loop for e in (plist-get data :episodes)
                                     for i from 0
                                     for n = (egaf-podcast-api--norm-episode e i)
                                     when n collect n)))
                   (when pod
                     (let ((subs (egaf-untracked (egaf-get app :subscriptions))))
                       (egaf-batch
                         (egaf-set app :subscriptions
                                   (cons pod
                                         (cl-remove (plist-get pod :pid) subs
                                                    :key (lambda (p)
                                                           (plist-get p :pid))
                                                    :test #'equal)))
                         (egaf-set app :podcast-detail
                                   (list :podcast pod :episodes eps :order "desc"))
                         (egaf-set app :nav 'podcast-detail)))
                     (egaf-podcast-api-notify
                      app (format "已订阅开放源「%s」（%d 集）"
                                  (plist-get pod :title) (length eps))
                      'success 2.4))))))))))))

(defun egaf-podcast-api-import-opml (client app file)
  "Import subscriptions from OPML 2.0 FILE into local library."
  (let ((expanded (expand-file-name file)))
    (if (egaf-podcast-api--mock-p)
        (egaf-podcast-api-notify app "已导入 OPML 订阅源" 'success 2.0)
      (egaf-podcast-api-notify app "正在导入 OPML 并同步 RSS…" 'info 2.4)
      (egaf-podcast-api--rpc
       client (list "import-opml" (json-encode `((file . ,expanded))))
       (lambda (data err)
         (when (egaf-live-p app)
           (if err
               (egaf-podcast-api-notify
                app (format "OPML 导入失败：%s" err) 'danger 2.8)
             (egaf-set app :add-feed-open nil)
             (egaf-podcast-api-notify
              app (format "成功导入 %d 档新播客（共 %d 档）"
                          (or (plist-get data :added) 0)
                          (or (plist-get data :total) 0))
              'success 2.6)
             (egaf-podcast-api-load-home client app t))))
       60.0))))

(defun egaf-podcast-api-export-opml (client app file)
  "Export local RSS subscriptions to standard OPML 2.0 FILE."
  (let ((expanded (expand-file-name file)))
    (if (egaf-podcast-api--mock-p)
        (progn
          (with-temp-file expanded
            (insert "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\"><body/></opml>\n"))
          (egaf-podcast-api-notify app (format "已导出 OPML：%s" expanded) 'success 2.2))
      (egaf-podcast-api--rpc
       client (list "export-opml" (json-encode `((file . ,expanded))))
       (lambda (data err)
         (if err
             (when (egaf-live-p app)
               (egaf-podcast-api-notify
                app (format "导出失败：%s" err) 'danger 2.6))
           (let ((msg (format "已导出 %d 档播客至 %s"
                              (or (plist-get data :count) 0)
                              (or (plist-get data :file) expanded))))
             (message "%s" msg)
             (when (egaf-live-p app)
               (egaf-podcast-api-notify app msg 'success 2.4)))))))))

;;;; Podcast Detail, Search, Favorites, Finished Triage, Bookmarks & Whisper

(defun egaf-podcast-api-open-podcast (client app podcast-or-pid &optional order force)
  "Load podcast detail in `< 0.6 ms' from SQLite WAL, background-syncing if stale."
  (let* ((pod-plist (and (listp podcast-or-pid) podcast-or-pid))
         (pid (if pod-plist
                  (plist-get pod-plist :pid)
                (format "%s" podcast-or-pid)))
         (eff-order (or order "desc"))
         (gen (cl-incf (egaf-podcast-client-detail-gen client))))
    (when (and (stringp pid) (not (string-empty-p pid)))
      (egaf-podcast-api-mark-podcast-seen
       app pid (and pod-plist (plist-get pod-plist :latest-pub-date)))
      (egaf-batch
        (egaf-set app :detail-limit 16)
        (egaf-set app :detail-query "")
        (egaf-set app :detail-search-episodes nil)
        (egaf-set app :detail-search-loading nil))
      (if (egaf-podcast-api--mock-p)
          (let* ((pods (egaf-podcast-api--mock-podcasts))
                 (pod (or (cl-find pid pods :key (lambda (p) (plist-get p :pid))
                                   :test #'equal)
                          pod-plist
                          (car pods)))
                 (related (cl-remove (plist-get pod :pid) pods
                                     :key (lambda (p) (plist-get p :pid))
                                     :test #'equal))
                 (eps (or (cl-remove-if-not
                           (lambda (e)
                             (equal (plist-get e :pid) (plist-get pod :pid)))
                           (egaf-podcast-api--mock-episodes))
                          (egaf-podcast-api--mock-episodes))))
            (egaf-batch
              (egaf-set app :podcast-detail
                        (list :podcast pod
                              :episodes (if (equal eff-order "asc") (reverse eps) eps)
                              :related (cl-subseq related 0 (min 3 (length related)))
                              :order eff-order))
              (egaf-set app :detail-loading nil)))
        (let* ((db-det (egaf-podcast-db-podcast-detail pid eff-order))
               (db-eps (plist-get db-det :episodes))
               (db-pod (or (plist-get db-det :podcast) pod-plist))
               (fetched-at (or (plist-get db-det :fetched-at) 0))
               (now-ms (floor (* 1000.0 (float-time))))
               (fresh-p (and (not force)
                             (consp db-eps)
                             (> fetched-at 0)
                             (< (- now-ms fetched-at) (* 15 60 1000)))))
          (egaf-batch
            (when db-pod
              (egaf-set app :podcast-detail
                        (list :podcast db-pod
                              :episodes db-eps
                              :related (plist-get db-det :related)
                              :order eff-order)))
            (egaf-set app :detail-loading (null db-eps)))
          (unless fresh-p
            (when force (egaf-podcast-api-clear-cache client))
            (egaf-podcast-api--rpc
             client (list "podcast-detail"
                          (json-encode
                           `((pid . ,pid)
                             (feedUrl . ,(or (and db-pod (plist-get db-pod :feed-url)) ""))
                             (itunesId . ,(or (and db-pod (plist-get db-pod :itunes-id)) ""))
                             (order . ,eff-order)
                             (force . ,(if force t :json-false))
                             (podcast . ((pid . ,pid)
                                         (title . ,(or (and db-pod (plist-get db-pod :title)) ""))
                                         (author . ,(or (and db-pod (plist-get db-pod :author)) ""))
                                         (cover . ,(or (and db-pod (plist-get db-pod :cover)) ""))
                                         (color . ,(or (and db-pod (plist-get db-pod :color)) "")))))))
             (lambda (data err)
               (when (and (egaf-live-p app)
                          (eql gen (egaf-podcast-client-detail-gen client)))
                 (egaf-set app :detail-loading nil)
                 (if err
                     (unless db-eps
                       (egaf-podcast-api-notify app err 'warning 2.6))
                   (let ((pod (or (egaf-podcast-api--norm-podcast
                                   (plist-get data :podcast))
                                  db-pod))
                         (eps (cl-loop for e in (plist-get data :episodes)
                                       for i from 0
                                       for n = (egaf-podcast-api--norm-episode e i)
                                       when n collect n))
                         (related (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                    (plist-get data :related)))))
                     (egaf-set app :podcast-detail
                               (list :podcast pod
                                     :episodes eps
                                     :related related
                                     :order eff-order))
                     (when force
                       (egaf-podcast-api-notify
                        app (format "已同步 RSS 源（共 %d 集）" (length eps))
                        'success 1.6)))))))))))))

(defun egaf-podcast-api-search-in-podcast (client app podcast query)
  "Filter or search episodes inside PODCAST matching QUERY (`< 0.4 ms' via SQLite)."
  (let* ((kw (string-trim (or query "")))
         (pid (and podcast (plist-get podcast :pid)))
         (det (egaf-untracked (egaf-get app :podcast-detail)))
         (eps (plist-get det :episodes)))
    (egaf-batch
      (egaf-set app :detail-query kw)
      (egaf-set app :detail-limit 16))
    (if (string-empty-p kw)
        (egaf-batch
          (egaf-set app :detail-search-episodes nil)
          (egaf-set app :detail-search-loading nil))
      (let* ((sql-hits (and (not (egaf-podcast-api--mock-p))
                            pid
                            (egaf-podcast-db-open)
                            (egaf-podcast-db-search-in-podcast pid kw)))
             (lkw (downcase kw))
             (mem-hits
              (cl-remove-if-not
               (lambda (e)
                 (or (string-search lkw (downcase (or (plist-get e :title) "")))
                     (string-search lkw (downcase (or (plist-get e :summary) "")))
                     (string-search lkw (downcase (or (plist-get e :shownotes) "")))))
               eps))
             (hits (or sql-hits mem-hits)))
        (if (or (egaf-podcast-api--mock-p) eps sql-hits)
            (egaf-batch
              (egaf-set app :detail-search-episodes hits)
              (egaf-set app :detail-search-loading nil))
          (let ((gen (cl-incf (egaf-podcast-client-detail-search-gen client))))
            (egaf-set app :detail-search-loading t)
            (egaf-podcast-api--rpc
             client (list "podcast-detail"
                          (json-encode
                           `((pid . ,pid)
                             (feedUrl . ,(or (plist-get podcast :feed-url) ""))
                             (filter . ,kw))))
             (lambda (data err)
               (when (and (egaf-live-p app)
                          (eql gen (egaf-podcast-client-detail-search-gen client)))
                 (egaf-set app :detail-search-loading nil)
                 (unless err
                   (egaf-set app :detail-search-episodes
                             (cl-loop for e in (plist-get data :episodes)
                                      for i from 0
                                      for n = (egaf-podcast-api--norm-episode e i)
                                      when n collect n))))))))))))

(defun egaf-podcast-api-toggle-subscribe (client app podcast)
  "Optimistically toggle subscription status for PODCAST in `0 ms' + SQLite WAL."
  (when-let* ((pid (plist-get podcast :pid)))
    (let* ((next-sub (not (plist-get podcast :subscribed)))
           (updated (let ((cp (copy-sequence podcast)))
                      (plist-put cp :subscribed next-sub)
                      (unless next-sub (plist-put cp :starred nil))
                      cp))
           (subs (egaf-untracked (egaf-get app :subscriptions)))
           (next-subs
            (if next-sub
                (cons updated
                      (cl-remove pid subs
                                 :key (lambda (p) (plist-get p :pid))
                                 :test #'equal))
              (cl-remove pid subs
                         :key (lambda (p) (plist-get p :pid))
                         :test #'equal))))
      ;; 1. 0ms synchronous optimistic UI update across EVERY view!
      (egaf-batch
        (egaf-podcast-api--patch-podcast-everywhere
         app pid
         (lambda (p)
           (let ((cp (copy-sequence p)))
             (plist-put cp :subscribed next-sub)
             (unless next-sub (plist-put cp :starred nil))
             cp))
         (or next-subs 'empty))
        (unless next-sub
          (egaf-set app :inbox
                    (cl-loop for e in (egaf-untracked (egaf-get app :inbox))
                             unless (equal (plist-get e :pid) pid)
                             collect e))))
      ;; 2. Immediate C SQLite WAL write + cached inbox hydration (`< 0.5 ms')
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-set-subscribed updated next-sub))
        (when (and next-sub (egaf-podcast-db-open))
          (when-let* ((cached-inbox (egaf-podcast-db-inbox 120)))
            (egaf-set app :inbox cached-inbox))))
      (egaf-podcast-api-notify
       app (format "%s「%s」" (if next-sub "已订阅" "已取消订阅")
                   (or (plist-get podcast :title) ""))
       'success 1.6)
      ;; 3. Non-blocking background RSS warm-up & episode merge
      (unless (egaf-podcast-api--mock-p)
        (egaf-podcast-api--rpc
         client (list "subscribe"
                      (json-encode
                       `((pid . ,pid)
                         (subscribe . ,(if next-sub t :json-false))
                         (podcast . ((pid . ,pid)
                                     (itunesId . ,(or (plist-get podcast :itunes-id) ""))
                                     (feedUrl . ,(or (plist-get podcast :feed-url) ""))
                                     (title . ,(or (plist-get podcast :title) ""))
                                     (author . ,(or (plist-get podcast :author) ""))
                                     (brief . ,(or (plist-get podcast :brief) ""))
                                     (description . ,(or (plist-get podcast :description) ""))
                                     (cover . ,(or (plist-get podcast :cover) ""))
                                     (category . ,(or (plist-get podcast :category) ""))
                                     (color . ,(or (plist-get podcast :color) ""))
                                     (episodeCount . ,(or (plist-get podcast :episode-count) 0))
                                     (latestPubDate . ,(or (plist-get podcast :latest-pub-date) "")))))))
         (lambda (data err)
           (when (and (egaf-live-p app) (null err) next-sub)
             (let ((srv-pod (egaf-podcast-api--norm-podcast
                             (plist-get data :podcast)))
                   (warm-eps (cl-loop for e in (plist-get data :episodes)
                                      for i from 0
                                      for n = (egaf-podcast-api--norm-episode e i)
                                      when n collect n)))
               (when srv-pod
                 (egaf-podcast-api--patch-podcast-everywhere
                  app pid (lambda (_p) srv-pod)))
               (when warm-eps
                 (egaf-podcast-api--merge-inbox-episodes app warm-eps))))))))))

(defun egaf-podcast-api-toggle-star (client app podcast)
  "Optimistically toggle starred priority status for subscribed PODCAST in `0 ms'."
  (when-let* ((pid (plist-get podcast :pid)))
    (let* ((next-star (not (plist-get podcast :starred)))
           (subs (egaf-untracked (egaf-get app :subscriptions)))
           (patched (mapcar (lambda (p)
                              (if (equal (plist-get p :pid) pid)
                                  (let ((cp (copy-sequence p)))
                                    (plist-put cp :subscribed t)
                                    (plist-put cp :starred next-star)
                                    cp)
                                p))
                            subs))
           (starred (cl-remove-if-not (lambda (p) (plist-get p :starred)) patched))
           (regular (cl-remove-if (lambda (p) (plist-get p :starred)) patched)))
      (egaf-podcast-api--patch-podcast-everywhere
       app pid
       (lambda (p)
         (let ((cp (copy-sequence p)))
           (plist-put cp :subscribed t)
           (plist-put cp :starred next-star)
           cp))
       (or (append starred regular) 'empty))
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-set-starred pid next-star))
        (egaf-podcast-api--rpc
         client (list "subscription-star"
                      (json-encode `((pid . ,pid)
                                     (starred . ,(if next-star t :json-false)))))
         #'ignore))
      (egaf-podcast-api-notify
       app (format "%s「%s」" (if next-star "已设为星标常听" "已取消星标")
                   (or (plist-get podcast :title) ""))
       'success 1.6))))

(defun egaf-podcast-api-search-suggest (client app draft)
  "Schedule debounced live podcast suggestions for search bar DRAFT."
  (when (timerp (egaf-podcast-client-suggest-timer client))
    (ignore-errors (cancel-timer (egaf-podcast-client-suggest-timer client)))
    (setf (egaf-podcast-client-suggest-timer client) nil))
  (let ((kw (string-trim (or draft ""))))
    (if (or (< (length kw) 2)
            (string-prefix-p "http://" kw)
            (string-prefix-p "https://" kw))
        (egaf-set app :search-suggest-podcasts nil)
      (if (egaf-podcast-api--mock-p)
          (let* ((lkw (downcase kw))
                 (hits (cl-remove-if-not
                        (lambda (p)
                          (or (string-search lkw (downcase (plist-get p :title)))
                              (string-search lkw (downcase (plist-get p :brief)))))
                        (egaf-podcast-api--mock-podcasts))))
            (egaf-set app :search-suggest-podcasts hits))
        (let ((gen (cl-incf (egaf-podcast-client-suggest-gen client)))
              (country (or (egaf-untracked (egaf-get app :directory-country))
                           "CN")))
          (setf (egaf-podcast-client-suggest-timer client)
                (run-at-time
                 0.24 nil
                 (lambda ()
                   (setf (egaf-podcast-client-suggest-timer client) nil)
                   (when (egaf-live-p app)
                     (egaf-podcast-api--rpc
                      client (list "search-suggest"
                                   (json-encode `((keyword . ,kw)
                                                  (country . ,country))))
                      (lambda (data err)
                        (when (and (egaf-live-p app)
                                   (null err)
                                   (eql gen (egaf-podcast-client-suggest-gen
                                             client)))
                          (egaf-set app :search-suggest-podcasts
                                    (delq nil
                                          (mapcar #'egaf-podcast-api--norm-podcast
                                                  (plist-get data :podcasts))))))
                      8.0))))))))))

(defun egaf-podcast-api-search (client app query)
  "Search public podcast directory for QUERY, or resolve pasted RSS/share URL."
  (let ((kw (string-trim (or query ""))))
    (if (string-empty-p kw)
        (let ((cur-nav (egaf-untracked (egaf-get app :nav))))
          (unless (eq cur-nav 'search)
            (egaf-set app :nav-history
                      (cons cur-nav (egaf-untracked (egaf-get app :nav-history)))))
          (egaf-set app :nav 'search))
      (if (or (string-prefix-p "http://" kw)
              (string-prefix-p "https://" kw)
              (string-match-p "\\(?:xiaoyuzhoufm\\.com\\|podcasts\\.apple\\.com\\)/" kw))
          (egaf-podcast-api-add-feed client app kw)
        (let ((gen (cl-incf (egaf-podcast-client-search-gen client)))
              (country (or (egaf-untracked (egaf-get app :directory-country)) "CN"))
              (cur-nav (egaf-untracked (egaf-get app :nav)))
              (hist (cons kw (delete kw (copy-sequence
                                         (egaf-untracked
                                          (egaf-get app :search-history)))))))
          (egaf-batch
            (unless (eq cur-nav 'search)
              (egaf-set app :nav-history
                        (cons cur-nav
                              (egaf-untracked (egaf-get app :nav-history)))))
            (egaf-set app :search-draft kw)
            (egaf-set app :search-query kw)
            (egaf-set app :search-history (cl-subseq hist 0 (min 10 (length hist))))
            (egaf-set app :search-loading t)
            (egaf-set app :nav 'search))
          (egaf-podcast-api-save-local-queue-async app)
          (if (egaf-podcast-api--mock-p)
              (let* ((lkw (downcase kw))
                     (pods (or (cl-remove-if-not
                                (lambda (p)
                                  (or (string-search lkw (downcase (plist-get p :title)))
                                      (string-search lkw (downcase (plist-get p :brief)))))
                                (egaf-podcast-api--mock-podcasts))
                               (egaf-podcast-api--mock-podcasts)))
                     (eps (or (cl-remove-if-not
                               (lambda (e)
                                 (or (string-search lkw (downcase (plist-get e :title)))
                                     (string-search lkw (downcase (plist-get e :podcast-title)))))
                               (egaf-podcast-api--mock-episodes))
                              (egaf-podcast-api--mock-episodes))))
                (egaf-batch
                  (egaf-set app :search-podcasts pods)
                  (egaf-set app :search-episodes eps)
                  (egaf-set app :search-loading nil)))
            (egaf-podcast-api--rpc
             client (list "search" (json-encode `((keyword . ,kw)
                                                  (limit . 25)
                                                  (country . ,country))))
             (lambda (data err)
               (when (and (egaf-live-p app)
                          (eql gen (egaf-podcast-client-search-gen client)))
                 (egaf-set app :search-loading nil)
                 (if err
                     (egaf-podcast-api-notify app err 'warning 2.4)
                   (egaf-batch
                     (egaf-set app :search-podcasts
                               (delq nil (mapcar #'egaf-podcast-api--norm-podcast
                                                 (plist-get data :podcasts))))
                     (egaf-set app :search-episodes
                               (cl-loop for e in (plist-get data :episodes)
                                        for i from 0
                                        for n = (egaf-podcast-api--norm-episode e i)
                                        when n collect n)))))))))))))

(defun egaf-podcast-api-mark-finished (client app episodes-or-ep &optional finished silent)
  "Optimistically mark EPISODES-OR-EP as FINISHED (default t) across all views."
  (let* ((fin (if (null finished) nil t))
         (eps (if (and (consp episodes-or-ep)
                       (consp (car episodes-or-ep))
                       (plist-get (car episodes-or-ep) :eid))
                  episodes-or-ep
                (and (plist-get episodes-or-ep :eid) (list episodes-or-ep))))
         (eids (delq nil (mapcar (lambda (e) (plist-get e :eid)) eps))))
    (when eids
      (let* ((id-set (let ((ht (make-hash-table :test #'equal)))
                       (dolist (id eids) (puthash id t ht))
                       ht)))
        (egaf-podcast-api--patch-episode-everywhere
         app
         (lambda (e) (gethash (plist-get e :eid) id-set))
         (lambda (e)
           (let ((cp (copy-sequence e)))
             (plist-put cp :is-finished fin)
             (plist-put cp :is-played fin)
             (unless fin (plist-put cp :progress-sec 0))
             cp)))
        (egaf-podcast-api-save-local-queue-async app)
        (unless (egaf-podcast-api--mock-p)
          (ignore-errors (egaf-podcast-db-mark-finished eids fin))
          (egaf-podcast-api--rpc
           client (list "mark-finished"
                        (json-encode `((eids . ,(vconcat eids))
                                       (finished . ,(if fin t :json-false)))))
           #'ignore))
        (unless silent
          (egaf-podcast-api-notify
           app (if (> (length eids) 1)
                   (format "已将 %d 集%s" (length eids)
                           (if fin "全部标为已听完" "重置为未听"))
                 (if fin "已标记为已听完" "已重置为未听"))
           'success 1.6))))))

(defun egaf-podcast-api-toggle-favorite (client app episode)
  "Optimistically toggle favorite status on EPISODE across all views + SQLite."
  (when-let* ((eid (plist-get episode :eid)))
    (let* ((next-fav (not (plist-get episode :favorited)))
           (patched-self (plist-put (copy-sequence episode) :favorited next-fav))
           (favs (egaf-untracked (egaf-get app :favorites))))
      (egaf-batch
        (egaf-podcast-api--patch-episode-everywhere
         app
         (lambda (e) (equal (plist-get e :eid) eid))
         (lambda (e) (plist-put (copy-sequence e) :favorited next-fav)))
        (egaf-set app :favorites
                  (if next-fav
                      (cons patched-self
                            (cl-remove eid favs
                                       :key (lambda (x) (plist-get x :eid))
                                       :test #'equal))
                    (cl-remove eid favs
                               :key (lambda (x) (plist-get x :eid))
                               :test #'equal))))
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-set-favorited patched-self next-fav))
        (egaf-podcast-api--rpc
         client (list "favorite-toggle"
                      (json-encode
                       `((eid . ,eid)
                         (favorited . ,(if next-fav t :json-false))
                         (episode . ((eid . ,eid)
                                     (pid . ,(or (plist-get episode :pid) ""))
                                     (feedUrl . ,(or (plist-get episode :feed-url) ""))
                                     (title . ,(or (plist-get episode :title) ""))
                                     (podcastTitle . ,(or (plist-get episode :podcast-title) ""))
                                     (podcastColor . ,(or (plist-get episode :podcast-color) ""))
                                     (duration . ,(or (plist-get episode :duration) 0))
                                     (pubDate . ,(or (plist-get episode :pub-date) ""))
                                     (cover . ,(or (plist-get episode :cover) ""))
                                     (audioUrl . ,(or (plist-get episode :audio-url) ""))
                                     (summary . ,(or (plist-get episode :summary) ""))
                                     (shownotes . ,(or (plist-get episode :shownotes) "")))))))
         #'ignore))
      (egaf-podcast-api-notify
       app (if next-fav "已收藏单集" "已取消收藏") 'success 1.6))))

(defun egaf-podcast-api-add-bookmark (client app &optional label)
  "Save current playback timestamp as a local episode bookmark in SQLite WAL."
  (when-let* ((ep (egaf-untracked (egaf-get app :current-episode)))
              (eid (plist-get ep :eid)))
    (let* ((pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
           (dur (max 1 (round (float (or (egaf-untracked (egaf-get app :dur-sec))
                                         (plist-get ep :duration) 1)))))
           (eff-label
            (or label
                (let* ((tlines (egaf-untracked (egaf-get app :transcript-lines)))
                       (tidx (and tlines
                                  (egaf-podcast-api-active-transcript-index
                                   tlines pos)))
                       (seg (and tidx (>= tidx 0) (nth tidx tlines))))
                  (if seg
                      (let ((s (string-trim (cdr seg))))
                        (if (> (length s) 42) (concat (substring s 0 41) "…") s))
                    ""))))
           (cur-bms (egaf-untracked (egaf-get app :bookmarks)))
           (all-bms (egaf-untracked (egaf-get app :all-bookmarks)))
           (bm-id (format "%s@%d" eid pos))
           (hub-entry (list :id bm-id :eid eid :sec pos
                            :time (egaf-podcast-api-format-sec pos)
                            :label eff-label :episode ep))
           (cur-bins (or (egaf-untracked (egaf-get app :waveform-bins))
                         (egaf-podcast-api--bins-from-bookmarks cur-bms dur)))
           (n (max 1 (length cur-bins)))
           (bidx (min (1- n) (max 0 (floor (* (/ (float pos) (float dur)) n)))))
           (next-bins (cl-loop for v in cur-bins
                               for i from 0
                               collect (if (= i bidx) (+ v 16) v))))
      (egaf-batch
        (egaf-set app :bookmarks
                  (sort (cons (list :sec pos :score 25 :label eff-label)
                              (cl-remove-if
                               (lambda (b) (<= (abs (- (plist-get b :sec) pos)) 2))
                               (copy-sequence cur-bms)))
                        (lambda (a b) (< (plist-get a :sec) (plist-get b :sec)))))
        (egaf-set app :all-bookmarks
                  (cons hub-entry
                        (cl-remove-if
                         (lambda (b)
                           (and (equal (plist-get b :eid) eid)
                                (<= (abs (- (plist-get b :sec) pos)) 2)))
                         (copy-sequence all-bms))))
        (egaf-set app :waveform-bins next-bins))
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-add-bookmark ep pos eff-label))
        (egaf-podcast-api--rpc
         client (list "bookmark-add"
                      (json-encode
                       `((eid . ,eid)
                         (sec . ,pos)
                         (label . ,eff-label)
                         (episode . ((eid . ,eid)
                                     (pid . ,(or (plist-get ep :pid) ""))
                                     (feedUrl . ,(or (plist-get ep :feed-url) ""))
                                     (title . ,(or (plist-get ep :title) ""))
                                     (podcastTitle . ,(or (plist-get ep :podcast-title) ""))
                                     (podcastColor . ,(or (plist-get ep :podcast-color) ""))
                                     (duration . ,dur)
                                     (cover . ,(or (plist-get ep :cover) ""))
                                     (audioUrl . ,(or (plist-get ep :audio-url) "")))))))
         #'ignore))
      (egaf-podcast-api-notify
       app (format "已添加时间点书签 %s" (egaf-podcast-api-format-sec pos))
       'success 1.8))))

(defun egaf-podcast-api-delete-bookmark (client app eid sec)
  "Delete local timestamp bookmark at EID and SEC."
  (when (and eid (numberp sec))
    (let* ((cur-ep (egaf-untracked (egaf-get app :current-episode)))
           (same-ep (and cur-ep (equal (plist-get cur-ep :eid) eid))))
      (egaf-batch
        (when same-ep
          (egaf-set app :bookmarks
                    (cl-remove-if
                     (lambda (b) (<= (abs (- (plist-get b :sec) sec)) 2))
                     (egaf-untracked (egaf-get app :bookmarks)))))
        (egaf-set app :all-bookmarks
                  (cl-remove-if
                   (lambda (b)
                     (and (equal (plist-get b :eid) eid)
                          (<= (abs (- (plist-get b :sec) sec)) 2)))
                   (egaf-untracked (egaf-get app :all-bookmarks)))))
      (unless (egaf-podcast-api--mock-p)
        (ignore-errors (egaf-podcast-db-delete-bookmark eid sec))
        (egaf-podcast-api--rpc
         client (list "bookmark-delete"
                      (json-encode `((eid . ,eid) (sec . ,(round sec)))))
         #'ignore))
      (egaf-podcast-api-notify app "已删除时间点书签" 'info 1.5))))

(defun egaf-podcast-api-load-episode-extras (client app episode)
  "Hydrate shownotes, chapters, bookmarks & transcript in `< 0.3 ms' via SQLite."
  (when-let* ((eid (plist-get episode :eid)))
    (if (egaf-podcast-api--mock-p)
        (progn
          (egaf-batch
            (egaf-set app :bookmarks (egaf-podcast-api--mock-bookmarks))
            (egaf-set app :waveform-bins (egaf-podcast-api--mock-waveform-bins))
            (if (plist-get episode :has-transcript)
                (progn
                  (egaf-set app :transcript-lines (egaf-podcast-api--mock-transcript))
                  (egaf-set app :transcript-status 'available))
              (egaf-set app :transcript-lines nil)
              (egaf-set app :transcript-status 'unavailable)))
          (egaf-podcast-api--refresh-current-chapters app episode)
          (egaf-podcast-api--sync-derived-indices app))
      (let* ((gen (cl-incf (egaf-podcast-client-transcript-gen client)))
             (db-ep (egaf-podcast-db-episode-full eid))
             (db-bms (egaf-podcast-db-episode-bookmarks eid))
             (db-tx (egaf-podcast-db-transcript eid))
             (eff-ep (if (and db-ep (not (string-empty-p
                                          (or (plist-get db-ep :shownotes) ""))))
                         (let ((cp (copy-sequence db-ep)))
                           (when (string-empty-p (or (plist-get cp :cover) ""))
                             (plist-put cp :cover (or (plist-get episode :cover) "")))
                           (when (string-empty-p (or (plist-get cp :podcast-color) ""))
                             (plist-put cp :podcast-color
                                        (or (plist-get episode :podcast-color) "")))
                           cp)
                       episode))
             (has-notes (not (string-empty-p (or (plist-get eff-ep :shownotes) ""))))
             (tx-url (or (plist-get eff-ep :transcript-url)
                         (plist-get episode :transcript-url) ""))
             (tx-type (or (plist-get eff-ep :transcript-type)
                          (plist-get episode :transcript-type) "")))
        (egaf-batch
          (when (and has-notes
                     (equal eid (egaf-untracked (egaf-get app :current-eid))))
            (egaf-podcast-api--set-current-episode app eff-ep))
          (egaf-set app :bookmarks db-bms)
          (egaf-set app :waveform-bins
                    (egaf-podcast-api--bins-from-bookmarks
                     db-bms (or (plist-get eff-ep :duration) 1800)))
          (egaf-set app :tx-window-start nil)
          (cond
           (db-tx
            (egaf-set app :transcript-lines db-tx)
            (egaf-set app :transcript-status 'available))
           ((not (string-empty-p tx-url))
            (egaf-set app :transcript-lines nil)
            (egaf-set app :active-tx-idx -1)
            (egaf-set app :transcript-status 'loading))
           (t
            (egaf-set app :transcript-lines nil)
            (egaf-set app :active-tx-idx -1)
            (egaf-set app :transcript-status
                      (if has-notes 'unavailable 'loading)))))
        (when has-notes
          (egaf-podcast-api--refresh-current-chapters app eff-ep))
        (when db-tx
          (egaf-podcast-api--sync-derived-indices app))
        ;; Only hit worker RPC when shownotes or remote Podcasting 2.0 transcript are not yet in SQLite!
        (when (or (not has-notes) (and (null db-tx) (not (string-empty-p tx-url))))
          (let ((fetch-tx
                 (lambda (u tp)
                   (if (and (null db-tx) (not (string-empty-p u)))
                       (egaf-podcast-api--rpc
                        client (list "transcript-read"
                                     (json-encode `((eid . ,eid)
                                                    (transcriptUrl . ,u)
                                                    (transcriptType . ,tp))))
                        (lambda (tr terr)
                          (when (and (egaf-live-p app)
                                     (eql gen (egaf-podcast-client-transcript-gen client)))
                            (if (or terr (not (equal (plist-get tr :status) "available")))
                                (egaf-batch
                                  (egaf-set app :transcript-lines nil)
                                  (egaf-set app :active-tx-idx -1)
                                  (egaf-set app :transcript-status 'unavailable))
                              (let ((segs (cl-loop for s in (plist-get tr :segments)
                                                   for sec = (float (or (plist-get s :sec) 0.0))
                                                   for txt = (plist-get s :text)
                                                   when (and (stringp txt)
                                                             (not (string-empty-p txt)))
                                                   collect (cons sec txt))))
                                (egaf-batch
                                  (egaf-set app :transcript-lines segs)
                                  (egaf-set app :transcript-status
                                            (if segs 'available 'unavailable)))
                                (egaf-podcast-api--sync-derived-indices app))))))
                     (unless db-tx
                       (egaf-set app :transcript-status 'unavailable))))))
            (if has-notes
                (funcall fetch-tx tx-url tx-type)
              (egaf-podcast-api--rpc
               client (list "episode-detail"
                            (json-encode
                             `((eid . ,eid)
                               (pid . ,(or (plist-get episode :pid) ""))
                               (feedUrl . ,(or (plist-get episode :feed-url) ""))
                               (episode . ((eid . ,eid)
                                           (pid . ,(or (plist-get episode :pid) ""))
                                           (title . ,(or (plist-get episode :title) ""))
                                           (podcastTitle . ,(or (plist-get episode :podcast-title) ""))
                                           (podcastColor . ,(or (plist-get episode :podcast-color) ""))
                                           (cover . ,(or (plist-get episode :cover) ""))
                                           (pubDate . ,(or (plist-get episode :pub-date) ""))
                                           (shareUrl . ,(or (plist-get episode :share-url) ""))
                                           (duration . ,(or (plist-get episode :duration) 0))
                                           (audioUrl . ,(or (plist-get episode :audio-url) ""))
                                           (transcriptUrl . ,tx-url)
                                           (transcriptType . ,tx-type))))))
               (lambda (data err)
                 (when (and (egaf-live-p app)
                            (eql gen (egaf-podcast-client-transcript-gen client)))
                   (let ((u tx-url) (tp tx-type))
                     (unless err
                       (let* ((raw-full (egaf-podcast-api--norm-episode
                                         (plist-get data :episode)))
                              (cur (egaf-untracked (egaf-get app :current-episode)))
                              (full-ep
                               (and raw-full
                                    (let ((cp (copy-sequence raw-full)))
                                      (when (and cur (string-empty-p
                                                      (or (plist-get cp :cover) "")))
                                        (plist-put cp :cover (or (plist-get cur :cover) "")))
                                      (when (and cur (string-empty-p
                                                      (or (plist-get cp :podcast-color) "")))
                                        (plist-put cp :podcast-color
                                                   (or (plist-get cur :podcast-color) "")))
                                      cp)))
                              (bms (or (plist-get data :bookmarks) db-bms))
                              (raw-bins (plist-get data :waveformBins))
                              (bins (if (and (listp raw-bins) (> (length raw-bins) 4))
                                        raw-bins
                                      (egaf-podcast-api--bins-from-bookmarks
                                       bms (or (and full-ep (plist-get full-ep :duration))
                                               (plist-get episode :duration) 1800)))))
                         (when (and full-ep
                                    (not (string-empty-p
                                          (or (plist-get full-ep :transcript-url) ""))))
                           (setq u (plist-get full-ep :transcript-url)
                                 tp (or (plist-get full-ep :transcript-type) "")))
                         (egaf-batch
                           (when (and full-ep cur (equal (plist-get cur :eid) eid))
                             (egaf-podcast-api--set-current-episode app full-ep))
                           (egaf-set app :bookmarks bms)
                           (egaf-set app :waveform-bins bins))
                         (when (and full-ep cur (equal (plist-get cur :eid) eid))
                           (egaf-podcast-api--refresh-current-chapters app full-ep))))
                     (funcall fetch-tx u tp))))))))))))

(defun egaf-podcast-api-transcribe-episode (client app &optional episode)
  "Run external Whisper transcription on CLIENT/APP for EPISODE and cache."
  (when-let* ((ep (or episode (egaf-untracked (egaf-get app :current-episode))))
              (eid (plist-get ep :eid)))
    (if (egaf-podcast-api--mock-p)
        (progn
          (egaf-batch
            (egaf-set app :transcript-lines (egaf-podcast-api--mock-transcript))
            (egaf-set app :transcript-status 'available))
          (egaf-podcast-api-notify app "已完成单集语音转写并加载时间轴" 'success 2.0))
      (let* ((custom-cmd (and (boundp 'egaf-podcast-transcribe-command)
                              egaf-podcast-transcribe-command))
             (audio-src (or (and (not (string-empty-p
                                       (or (plist-get ep :local-file) "")))
                                 (plist-get ep :local-file))
                            (plist-get ep :audio-url)
                            ""))
             (out-dir (make-temp-file "egaf-podcast-asr-" t))
             (cmd (cond
                   ((functionp custom-cmd)
                    (funcall custom-cmd audio-src out-dir ep))
                   ((and (consp custom-cmd) (stringp (car custom-cmd)))
                    (mapcar (lambda (arg)
                              (replace-regexp-in-string
                               "{audio}" audio-src
                               (replace-regexp-in-string
                                "{out}" out-dir
                                (replace-regexp-in-string "{eid}" eid arg t t)
                                t t)
                               t t))
                            custom-cmd))
                   (t nil))))
        (if (null cmd)
            (progn
              (ignore-errors (delete-directory out-dir t))
              (egaf-podcast-api-notify
               app
               "请先配置 `egaf-podcast-transcribe-command' 以接入本机或远端 Whisper 转写"
               'warning 3.2))
          (when (egaf-process-live-p (egaf-podcast-client-transcribe-job client))
            (egaf-process-cancel (egaf-podcast-client-transcribe-job client)))
          (egaf-set app :transcript-status 'transcribing)
          (egaf-podcast-api-notify
           app "已启动后台语音转写，完成后自动缓存并加载逐字稿…" 'info 2.6)
          (setf (egaf-podcast-client-transcribe-job client)
                (egaf-process-run
                 cmd
                 :timeout 1800.0
                 :output 'string
                 :callback
                 (lambda (res)
                   (setf (egaf-podcast-client-transcribe-job client) nil)
                   (when (egaf-live-p app)
                     (let* ((files (and (file-directory-p out-dir)
                                        (append (directory-files-recursively
                                                 out-dir "\\.md\\'")
                                                (directory-files-recursively
                                                 out-dir "\\.vtt\\'")
                                                (directory-files-recursively
                                                 out-dir "\\.srt\\'"))))
                            (segs (and files
                                       (with-temp-buffer
                                         (insert-file-contents (car files))
                                         (egaf-podcast-api-parse-srt-or-md
                                          (buffer-string))))))
                       (ignore-errors (delete-directory out-dir t))
                       (if (and (eq (plist-get res :status) 'exit)
                                (= (or (plist-get res :exit) -1) 0)
                                segs)
                           (progn
                             (egaf-podcast-api--rpc
                              client
                              (list "transcript-save"
                                    (json-encode
                                     `((eid . ,eid)
                                       (segments . ,(vconcat
                                                     (mapcar (lambda (s)
                                                               `((sec . ,(car s))
                                                                 (text . ,(cdr s))))
                                                             segs))))))
                              #'ignore)
                             (egaf-batch
                               (egaf-set app :transcript-lines segs)
                               (egaf-set app :transcript-status 'available))
                             (egaf-podcast-api-notify
                              app "转写完成，已保存并加载时间轴逐字稿" 'success 2.4))
                         (egaf-set app :transcript-status 'unavailable)
                         (egaf-podcast-api-notify
                          app "后台语音转写未生成有效文稿" 'warning 2.6))))))))))))

;;;; Downloads Management

(defun egaf-podcast-api--stop-dl-poll (client)
  "Stop active download progress poll timer on CLIENT."
  (when (and (egaf-podcast-client-p client)
             (timerp (egaf-podcast-client-dl-timer client)))
    (ignore-errors (cancel-timer (egaf-podcast-client-dl-timer client)))
    (setf (egaf-podcast-client-dl-timer client) nil)))

(defun egaf-podcast-api--start-dl-poll (client app eid)
  "Poll live download byte progress for EID onto APP."
  (egaf-podcast-api--stop-dl-poll client)
  (setf (egaf-podcast-client-dl-timer client)
        (run-at-time
         0.6 0.6
         (lambda ()
           (if (and (egaf-live-p app)
                    (equal (egaf-untracked (egaf-get app :downloading-eid)) eid))
               (egaf-podcast-api--rpc
                client '("download-status")
                (lambda (res _err)
                  (when (and (egaf-live-p app)
                             (equal (egaf-untracked (egaf-get app :downloading-eid))
                                    eid))
                    (when-let* ((rec (cl-find eid (plist-get res :active)
                                              :key (lambda (x) (plist-get x :eid))
                                              :test #'equal)))
                      (egaf-set app :download-progress
                                (list :eid eid
                                      :title (or (plist-get rec :title) "")
                                      :bytes (or (plist-get rec :bytes) 0)
                                      :total (or (plist-get rec :totalBytes) 0)
                                      :percent (or (plist-get rec :percent) 0))))))
                2.0)
             (egaf-podcast-api--stop-dl-poll client))))))

(defun egaf-podcast-api-download-episode (client app episode)
  "Download EPISODE to local `egaf-podcast-download-dir' asynchronously."
  (when-let* ((eid (plist-get episode :eid)))
    (if (egaf-podcast-api--mock-p)
        (let* ((mock-file (expand-file-name "mock-ep.m4a" temporary-file-directory))
               (dl-ep (let ((cp (copy-sequence episode)))
                        (plist-put cp :local-file mock-file)
                        (plist-put cp :bytes 48200000)
                        cp))
               (dls (egaf-untracked (egaf-get app :downloads))))
          (egaf-set app :downloads
                    (cons dl-ep (cl-remove eid dls
                                           :key (lambda (e) (plist-get e :eid))
                                           :test #'equal)))
          (egaf-podcast-api-notify
           app (format "已缓存单集「%s」" (plist-get episode :title)) 'success 2.0))
      (egaf-batch
        (egaf-set app :downloading-eid eid)
        (egaf-set app :download-progress
                  (list :eid eid :title (or (plist-get episode :title) "")
                        :bytes 0 :total 0 :percent 0)))
      (egaf-podcast-api--start-dl-poll client app eid)
      (egaf-podcast-api-notify
       app (format "开始后台下载「%s」…" (plist-get episode :title)) 'info 2.2)
      (egaf-podcast-api--rpc
       client (list "download-episode"
                    (json-encode `((eid . ,eid)
                                   (pid . ,(plist-get episode :pid))
                                   (title . ,(plist-get episode :title))
                                   (podcastTitle . ,(plist-get episode :podcast-title))
                                   (duration . ,(or (plist-get episode :duration) 0))
                                   (pubDate . ,(or (plist-get episode :pub-date) ""))
                                   (cover . ,(or (plist-get episode :cover) ""))
                                   (audioUrl . ,(or (plist-get episode :audio-url) "")))))
       (lambda (data err)
         (egaf-podcast-api--stop-dl-poll client)
         (when (egaf-live-p app)
           (egaf-batch
             (egaf-set app :downloading-eid nil)
             (egaf-set app :download-progress nil))
           (if err
               (unless (string-search "取消" err)
                 (egaf-podcast-api-notify
                  app (format "下载失败：%s" err) 'danger 2.8))
             (let* ((file (plist-get data :file))
                    (bytes (or (plist-get data :bytes) 0))
                    (dl-ep (let ((cp (copy-sequence episode)))
                             (plist-put cp :local-file file)
                             (plist-put cp :bytes bytes)
                             cp))
                    (dls (egaf-untracked (egaf-get app :downloads))))
               (egaf-set app :downloads
                         (cons dl-ep (cl-remove eid dls
                                                :key (lambda (e) (plist-get e :eid))
                                                :test #'equal)))
               (egaf-podcast-api-notify
                app (format "单集已离线缓存至 %s" (file-name-nondirectory file))
                'success 2.4)))))
       1200.0))))

(defun egaf-podcast-api-cancel-download (client app &optional eid)
  "Cancel in-flight download EID (or current `:downloading-eid') on APP."
  (let ((target (or eid (egaf-untracked (egaf-get app :downloading-eid)))))
    (egaf-podcast-api--stop-dl-poll client)
    (egaf-batch
      (egaf-set app :downloading-eid nil)
      (egaf-set app :download-progress nil))
    (when (and target (not (egaf-podcast-api--mock-p)))
      (egaf-podcast-api--rpc
       client (list "download-cancel" (json-encode `((eid . ,target))))
       #'ignore))
    (egaf-podcast-api-notify app "已取消后台下载" 'info 1.6)))

(defun egaf-podcast-api-delete-download (client app episode)
  "Delete local cached audio file for EPISODE across all views."
  (when-let* ((eid (plist-get episode :eid)))
    (egaf-batch
      (egaf-set app :downloads
                (cl-remove eid (egaf-untracked (egaf-get app :downloads))
                           :key (lambda (e) (plist-get e :eid))
                           :test #'equal))
      (egaf-podcast-api--patch-episode-everywhere
       app
       (lambda (e) (equal (plist-get e :eid) eid))
       (lambda (e)
         (let ((cp (copy-sequence e)))
           (plist-put cp :local-file "")
           (plist-put cp :bytes 0)
           cp))))
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "delete-download" (json-encode `((eid . ,eid))))
       #'ignore))
    (egaf-podcast-api-notify app "已删除离线缓存文件" 'info 1.6)))

;;;; Podcast Playback, Zero-Thrash SQLite Progress Sync & Smooth Clock

(defun egaf-podcast-api--record-progress (client app &optional force)
  "Persist playback position to SQLite WAL without 0.5s page rebuild thrash.
During 0.5s playback ticks (`FORCE' nil), never mutates `:current-episode' or
`:queue' references so episode sheets render 0 times.  Flushes in-memory
`:progress-sec' and `:user-stats' only when `FORCE' is non-nil."
  (when (and (egaf-podcast-client-p client) app (egaf-live-p app))
    (when-let* ((ep (egaf-untracked (egaf-get app :current-episode)))
                (eid (plist-get ep :eid)))
      (let* ((pid (or (plist-get ep :pid) ""))
             (pos (max 0 (round (float (or (egaf-untracked (egaf-get app :pos-sec))
                                           0.0)))))
             (dur (max 0 (round (float (or (egaf-untracked (egaf-get app :dur-sec))
                                           (plist-get ep :duration) 0)))))
             (now (float-time))
             (due (or force
                      (>= (- now (egaf-podcast-client-last-progress-sync-time client))
                          15.0))))
        (when (> pos 2)
          (when due
            (setf (egaf-podcast-client-last-progress-sync-time client) now)
            (unless (egaf-podcast-api--mock-p)
              (if (egaf-podcast-db-open)
                  (ignore-errors
                    (egaf-podcast-db-record-progress ep pos dur force))
                (egaf-podcast-api-save-local-queue app)
                (egaf-podcast-api--rpc
                 client
                 (list "progress-update"
                       (json-encode
                        `((eid . ,eid)
                          (pid . ,pid)
                          (progress . ,pos)
                          (duration . ,dur)
                          (episode . ((eid . ,eid)
                                      (pid . ,pid)
                                      (feedUrl . ,(or (plist-get ep :feed-url) ""))
                                      (title . ,(or (plist-get ep :title) ""))
                                      (podcastTitle . ,(or (plist-get ep :podcast-title) ""))
                                      (podcastColor . ,(or (plist-get ep :podcast-color) ""))
                                      (duration . ,dur)
                                      (pubDate . ,(or (plist-get ep :pub-date) ""))
                                      (cover . ,(or (plist-get ep :cover) ""))
                                      (audioUrl . ,(or (plist-get ep :audio-url) ""))
                                      (summary . ,(or (plist-get ep :summary) "")))))))
                 #'ignore))))
          (when force
            (egaf-batch
              (egaf-podcast-api--patch-episode-everywhere
               app
               (lambda (x) (equal (plist-get x :eid) eid))
               (lambda (x)
                 (let ((cp (copy-sequence x)))
                   (plist-put cp :progress-sec pos)
                   (plist-put cp :is-played t)
                   cp)))
              (when (and (not (egaf-podcast-api--mock-p)) (egaf-podcast-db-open))
                (when-let* ((lstats (egaf-podcast-db-listening-stats)))
                  (egaf-set app :user-stats (plist-get lstats :stats))
                  (egaf-set app :mileage-total (plist-get lstats :mileage-total))
                  (egaf-set app :mileage-30d (plist-get lstats :mileage-30d))
                  (egaf-set app :mileage-7d (plist-get lstats :mileage-7d)))))
            (egaf-podcast-api-save-local-queue-async app)))))))

(defun egaf-podcast-api--complete-episode-and-advance (client app cur-ep pos)
  "Mark CUR-EP finished and respect sleep timer or advance queue."
  (when cur-ep
    (egaf-podcast-api-mark-finished client app cur-ep t t))
  (if (and cur-ep (equal (plist-get cur-ep :eid)
                         (egaf-podcast-client-sleep-episode-id client)))
      (progn
        (setf (egaf-podcast-client-sleep-episode-id client) nil)
        (egaf-batch
          (egaf-set app :sleep-mode nil)
          (egaf-set app :play-state 'paused))
        (egaf-podcast-api--sync-clock client app nil pos)
        (unless (egaf-podcast-api--mock-p)
          (egaf-podcast-api--rpc client '("player-cmd" "pause") #'ignore)))
    (egaf-podcast-api-step client app 1)))

(defun egaf-podcast-api--sync-clock (client app playing-p pos-sec)
  "Maintain smooth 0.5s local clock interpolation while PLAYING-P is non-nil."
  (when (egaf-podcast-client-p client)
    (setf (egaf-podcast-client-clock-anchor-time client) (float-time)
          (egaf-podcast-client-clock-anchor-pos client) (float (or pos-sec 0.0)))
    (if (and playing-p (not (egaf-podcast-api--mock-p)))
        (unless (timerp (egaf-podcast-client-clock-timer client))
          (setf (egaf-podcast-client-clock-timer client)
                (run-at-time
                 0.5 0.5
                 (lambda ()
                   (if (and (egaf-live-p app)
                            (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
                       (let* ((spd (float (or (egaf-untracked
                                               (egaf-get app :playback-speed))
                                              1.0)))
                              (dur (float (or (egaf-untracked (egaf-get app :dur-sec))
                                              0.0)))
                              (cur (egaf-untracked (egaf-get app :current-episode)))
                              (ppref (and cur
                                          (egaf-podcast-api-podcast-pref
                                           app (plist-get cur :pid))))
                              (skip-outro (float (or (plist-get ppref :skip-outro)
                                                     0.0)))
                              (dt (* spd (- (float-time)
                                            (egaf-podcast-client-clock-anchor-time
                                             client))))
                              (est (+ (egaf-podcast-client-clock-anchor-pos client)
                                      (max 0.0 dt)))
                              (clamped (if (> dur 0.0) (min dur est) est)))
                         (if (and (> skip-outro 0.0) (> dur (+ skip-outro 30.0))
                                  (>= clamped (- dur skip-outro)))
                             (egaf-podcast-api--complete-episode-and-advance
                              client app cur clamped)
                           (egaf-set app :pos-sec clamped)
                           (egaf-podcast-api--record-progress client app nil)
                           (egaf-podcast-api--fire-hooks client app)))
                     (when (timerp (egaf-podcast-client-clock-timer client))
                       (ignore-errors
                         (cancel-timer (egaf-podcast-client-clock-timer client)))
                       (setf (egaf-podcast-client-clock-timer client) nil)))))))
      (when (timerp (egaf-podcast-client-clock-timer client))
        (ignore-errors (cancel-timer (egaf-podcast-client-clock-timer client)))
        (setf (egaf-podcast-client-clock-timer client) nil)))))

(defun egaf-podcast-api-play-episode (client app episode &optional queue-list start-sec)
  "Play EPISODE on CLIENT/APP with optional QUEUE-LIST and START-SEC."
  (when (and episode (plist-get episode :eid))
    (egaf-podcast-api--record-progress client app t)
    (let* ((eid (plist-get episode :eid))
           (pid (or (plist-get episode :pid) ""))
           (ppref (egaf-podcast-api-podcast-pref app pid))
           (skip-intro (float (or (plist-get ppref :skip-intro) 0.0)))
           (cur-q (or queue-list (egaf-untracked (egaf-get app :queue))))
           (in-q (cl-find eid cur-q :key (lambda (e) (plist-get e :eid))
                          :test #'equal))
           (next-q (if in-q
                       (copy-sequence cur-q)
                     (cons episode (copy-sequence cur-q))))
           (indexed-q (cl-loop for e in next-q
                               for i from 0
                               collect (plist-put (copy-sequence e) :idx i)))
           (dur (float (max 1 (or (plist-get episode :duration) 1))))
           (resume (float (or start-sec
                              (let ((saved (or (plist-get episode :progress-sec) 0)))
                                (cond
                                 ((and (> saved 3)
                                       (not (plist-get episode :is-finished))
                                       (or (<= dur 1) (< saved (- dur 10))))
                                  saved)
                                 ((and (> skip-intro 0.0)
                                       (< skip-intro (- dur 15.0)))
                                  skip-intro)
                                 (t 0))))))
           (spd (float (or (plist-get ppref :speed)
                           (egaf-untracked (egaf-get app :playback-speed))
                           1.0)))
           (vol (float (or (egaf-untracked (egaf-get app :volume)) 75.0)))
           (muted (not (null (egaf-untracked (egaf-get app :muted)))))
           (trim-s (not (null (egaf-untracked (egaf-get app :trim-silence)))))
           (vboost (not (null (egaf-untracked (egaf-get app :voice-boost)))))
           (audio-src (if (and (stringp (plist-get episode :local-file))
                               (not (string-empty-p (plist-get episode :local-file)))
                               (file-exists-p (plist-get episode :local-file)))
                          (plist-get episode :local-file)
                        (or (plist-get episode :audio-url) "")))
           (gen (cl-incf (egaf-podcast-client-ctrl-gen client))))
      (setf (egaf-podcast-client-poll-hold-until client) (+ (float-time) 2.5))
      (egaf-podcast-api-mark-podcast-seen app pid (plist-get episode :pub-date))
      (egaf-batch
        (egaf-set app :queue indexed-q)
        (egaf-podcast-api--set-current-episode app episode)
        (egaf-set app :selected-eid eid)
        (egaf-set app :play-state 'playing)
        (egaf-set app :playback-speed spd)
        (egaf-set app :pos-sec resume)
        (egaf-set app :dur-sec dur)
        (egaf-set app :history
                  (cons episode
                        (cl-remove eid (egaf-untracked (egaf-get app :history))
                                   :key (lambda (x) (plist-get x :eid))
                                   :test #'equal))))
      (egaf-podcast-api--refresh-current-chapters app episode)
      (egaf-podcast-api--sync-clock client app t resume)
      (egaf-podcast-api-save-local-queue-async app)
      (egaf-podcast-api-load-episode-extras client app episode)
      (egaf-podcast-api--fire-hooks client app)
      (unless (egaf-podcast-api--mock-p)
        (egaf-podcast-api--rpc
         client (list "play-episode"
                      (json-encode
                       `((eid . ,eid)
                         (pid . ,pid)
                         (audioUrl . ,audio-src)
                         (startSec . ,resume)
                         (speed . ,spd)
                         (volume . ,vol)
                         (muted . ,(if muted t :json-false))
                         (trimSilence . ,(if trim-s t :json-false))
                         (voiceBoost . ,(if vboost t :json-false))
                         (episode . ((eid . ,eid)
                                     (pid . ,pid)
                                     (feedUrl . ,(or (plist-get episode :feed-url) ""))
                                     (title . ,(or (plist-get episode :title) ""))
                                     (podcastTitle . ,(or (plist-get episode :podcast-title) ""))
                                     (podcastColor . ,(or (plist-get episode :podcast-color) ""))
                                     (duration . ,(round dur))
                                     (pubDate . ,(or (plist-get episode :pub-date) ""))
                                     (cover . ,(or (plist-get episode :cover) ""))
                                     (audioUrl . ,(or (plist-get episode :audio-url) ""))
                                     (summary . ,(or (plist-get episode :summary) "")))))))
         (lambda (_res err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-podcast-client-ctrl-gen client))
                      err)
             (egaf-set app :play-state 'paused)
             (egaf-podcast-api--sync-clock client app nil resume)
             (egaf-podcast-api-notify
              app (format "播放失败：%s" err) 'danger 3.0))))))))

(defun egaf-podcast-api-play-by-id (client app eid-or-url &optional start-sec)
  "Resolve and play episode EID-OR-URL (local queue/inbox or public share URL)."
  (if (egaf-podcast-api--mock-p)
      (let* ((eps (egaf-podcast-api--mock-episodes))
             (hit (or (cl-find eid-or-url eps
                               :key (lambda (e) (plist-get e :eid))
                               :test (lambda (q id) (string-search id q)))
                      (car eps))))
        (egaf-podcast-api-play-episode client app hit nil start-sec))
    (let* ((pool (append (egaf-untracked (egaf-get app :queue))
                         (egaf-untracked (egaf-get app :inbox))
                         (egaf-untracked (egaf-get app :history))
                         (egaf-untracked (egaf-get app :favorites))
                         (mapcar (lambda (b) (plist-get b :episode))
                                 (egaf-untracked (egaf-get app :all-bookmarks)))))
           (local-hit (cl-find eid-or-url pool
                               :key (lambda (e) (and e (plist-get e :eid)))
                               :test #'equal)))
      (if (and local-hit (not (string-empty-p
                               (or (plist-get local-hit :audio-url) ""))))
          (egaf-podcast-api-play-episode client app local-hit nil start-sec)
        (egaf-podcast-api--rpc
         client (list "episode-detail" (json-encode `((eid . ,eid-or-url))))
         (lambda (data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-podcast-api-notify app err 'danger 2.6)
               (when-let* ((ep (egaf-podcast-api--norm-episode
                                (plist-get data :episode))))
                 (egaf-podcast-api-play-episode
                  client app ep nil start-sec))))))))))

(defun egaf-podcast-api-enqueue (client app episode &optional play-next-p)
  "Add EPISODE to APP queue (right after current when PLAY-NEXT-P)."
  (ignore client)
  (when-let* ((eid (plist-get episode :eid)))
    (let* ((cur-q (cl-remove eid (egaf-untracked (egaf-get app :queue))
                             :key (lambda (e) (plist-get e :eid))
                             :test #'equal))
           (cur-ep (egaf-untracked (egaf-get app :current-episode)))
           (cur-pos (and cur-ep
                         (cl-position (plist-get cur-ep :eid) cur-q
                                      :key (lambda (e) (plist-get e :eid))
                                      :test #'equal)))
           (next-q (if (and play-next-p cur-pos)
                       (append (cl-subseq cur-q 0 (1+ cur-pos))
                               (list episode)
                               (nthcdr (1+ cur-pos) cur-q))
                     (append cur-q (list episode))))
           (indexed (cl-loop for e in next-q
                             for i from 0
                             collect (plist-put (copy-sequence e) :idx i))))
      (egaf-set app :queue indexed)
      (unless cur-ep
        (egaf-podcast-api--set-current-episode app episode))
      (egaf-podcast-api-save-local-queue-async app)
      (egaf-podcast-api-notify
       app (format "已加入待播队列：%s" (plist-get episode :title))
       'success 1.6))))

(defun egaf-podcast-api-queue-remove (_client app eid)
  "Remove episode EID from play queue."
  (let* ((next-q (cl-loop for e in (egaf-untracked (egaf-get app :queue))
                          unless (equal (plist-get e :eid) eid)
                          collect e))
         (indexed (cl-loop for e in next-q
                           for i from 0
                           collect (plist-put (copy-sequence e) :idx i))))
    (egaf-set app :queue indexed)
    (egaf-podcast-api-save-local-queue-async app)))

(defun egaf-podcast-api-queue-clear-finished (_client app)
  "Remove finished episodes (except active episode) from play queue."
  (let* ((cur (egaf-untracked (egaf-get app :current-episode)))
         (cur-eid (and cur (plist-get cur :eid)))
         (next-q (cl-loop for e in (egaf-untracked (egaf-get app :queue))
                          for dur = (max 1 (or (plist-get e :duration) 1))
                          for prog = (or (plist-get e :progress-sec) 0)
                          for done = (or (plist-get e :is-finished)
                                         (>= (* 100.0 (/ (float prog) dur)) 96.0))
                          when (or (equal (plist-get e :eid) cur-eid) (not done))
                          collect e))
         (indexed (cl-loop for e in next-q
                           for i from 0
                           collect (plist-put (copy-sequence e) :idx i))))
    (egaf-set app :queue indexed)
    (egaf-podcast-api-save-local-queue-async app)
    (egaf-podcast-api-notify app "已清理队列中已听完的单集" 'info 1.5)))

(defun egaf-podcast-api-queue-reconcile (_client app items)
  "Reconcile `egaf-dom' edited ITEMS spec list onto APP's `:queue'."
  (let ((out nil)
        (idx 0))
    (dolist (spec items)
      (pcase (plist-get spec :kind)
        ((or :existing :inserted-object)
         (when-let* ((obj (plist-get spec :object))
                     (norm (egaf-podcast-api--norm-episode obj idx)))
           (push norm out)
           (setq idx (1+ idx))))))
    (let ((final (nreverse out)))
      (egaf-set app :queue final)
      (egaf-podcast-api-save-local-queue-async app)
      (egaf-podcast-api-notify
       app (format "已更新待播队列（%d 集）" (length final)) 'success 1.6))))

(defun egaf-podcast-api-toggle-play (client app)
  "Toggle play/pause on APP, starting `:current-episode' if `mpv' was idle."
  (let* ((st (egaf-untracked (egaf-get app :play-state)))
         (cur (or (egaf-untracked (egaf-get app :current-episode))
                  (car (egaf-untracked (egaf-get app :queue)))
                  (car (egaf-untracked (egaf-get app :inbox))))))
    (cond
     ((null cur)
      (egaf-podcast-api-notify app "当前没有可播放的单集" 'warning 1.8))
     ((eq st 'idle)
      (egaf-podcast-api-play-episode client app cur))
     (t
      (let ((next-playing (not (eq st 'playing)))
            (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
        (cl-incf (egaf-podcast-client-ctrl-gen client))
        (setf (egaf-podcast-client-poll-hold-until client) (+ (float-time) 1.5))
        (egaf-set app :play-state (if next-playing 'playing 'paused))
        (egaf-podcast-api--sync-clock client app next-playing pos)
        (unless next-playing
          (egaf-podcast-api--record-progress client app t))
        (egaf-podcast-api--fire-hooks client app)
        (unless (egaf-podcast-api--mock-p)
          (egaf-podcast-api--rpc
           client (list "player-cmd" (if next-playing "play" "pause"))
           (lambda (res _err)
             (when (and (egaf-live-p app) (plist-get res :inactive) next-playing)
               (egaf-podcast-api-play-episode client app cur nil pos))))))))))

(defun egaf-podcast-api-seek (client app target-sec)
  "Seek active episode to absolute TARGET-SEC seconds."
  (let* ((dur (float (max 1.0 (or (egaf-untracked (egaf-get app :dur-sec)) 1.0))))
         (clamped (min dur (max 0.0 (float target-sec))))
         (playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing)))
    (cl-incf (egaf-podcast-client-ctrl-gen client))
    (setf (egaf-podcast-client-poll-hold-until client) (+ (float-time) 1.5))
    (egaf-set app :pos-sec clamped)
    (egaf-podcast-api--sync-clock client app playing clamped)
    (egaf-podcast-api--record-progress client app t)
    (egaf-podcast-api--fire-hooks client app)
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "player-cmd" "seek" (number-to-string clamped)) #'ignore))))

(defun egaf-podcast-api-seek-relative (client app delta-sec)
  "Seek active episode by relative DELTA-SEC seconds."
  (let ((cur (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
    (egaf-podcast-api-seek client app (+ cur (float delta-sec)))))

(defun egaf-podcast-api-step (client app delta)
  "Advance (`1') or rewind (`-1') across APP's `:queue' by DELTA items."
  (let* ((q (egaf-untracked (egaf-get app :queue)))
         (n (length q))
         (cur (egaf-untracked (egaf-get app :current-episode)))
         (idx (or (and cur (cl-position (plist-get cur :eid) q
                                        :key (lambda (e) (plist-get e :eid))
                                        :test #'equal))
                  0)))
    (when (> n 0)
      (let ((next-ep (nth (mod (+ idx delta) n) q)))
        (egaf-podcast-api-play-episode client app next-ep)))))

(defun egaf-podcast-api-set-speed (client app speed)
  "Set podcast playback speed multiplier SPEED (`0.5..3.0')."
  (let* ((sp (min 3.0 (max 0.5 (float speed))))
         (playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
         (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
    (egaf-set app :playback-speed sp)
    (egaf-podcast-api--sync-clock client app playing pos)
    (egaf-podcast-api--fire-hooks client app)
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "player-cmd" "speed" (number-to-string sp)) #'ignore))
    (egaf-podcast-api-notify
     app (format "播放倍速 %s" (egaf-podcast-api-format-speed sp)) 'info 1.4)))

(defun egaf-podcast-api-cycle-speed (client app)
  "Cycle podcast playback speed across `0.8x..2.5x' on CLIENT and APP."
  (let* ((cur (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
         (steps '(1.0 1.25 1.5 1.75 2.0 2.5 0.8))
         (pos (cl-position-if (lambda (s) (< (abs (- s cur)) 0.04)) steps))
         (next (nth (mod (1+ (or pos 0)) (length steps)) steps)))
    (egaf-podcast-api-set-speed client app next)))

(defun egaf-podcast-api-set-volume (client app percent &optional silent-toast)
  "Set podcast playback volume to PERCENT (`0..100')."
  (let ((vol (min 100.0 (max 0.0 (float percent)))))
    (egaf-batch
      (egaf-set app :volume vol)
      (when (> vol 0.0) (egaf-set app :muted nil)))
    (egaf-podcast-api--fire-hooks client app)
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "player-cmd" "volume" (number-to-string vol)) #'ignore)
      (when (> vol 0.0)
        (egaf-podcast-api--rpc client '("player-cmd" "mute" "false") #'ignore)))
    (unless silent-toast
      (egaf-podcast-api-notify
       app (if (<= vol 0.0) "音量 0%（静音）" (format "音量 %.0f%%" vol))
       'info 1.2))))

(defun egaf-podcast-api-toggle-mute (client app)
  "Toggle audio mute state on CLIENT and APP."
  (let ((next-muted (not (egaf-untracked (egaf-get app :muted))))
        (vol (float (or (egaf-untracked (egaf-get app :volume)) 75.0))))
    (egaf-batch
      (egaf-set app :muted next-muted)
      (when (and (not next-muted) (<= vol 0.0))
        (egaf-set app :volume 65.0)))
    (egaf-podcast-api--fire-hooks client app)
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "player-cmd" "mute" (if next-muted "true" "false"))
       #'ignore)
      (when (and (not next-muted) (<= vol 0.0))
        (egaf-podcast-api--rpc client '("player-cmd" "volume" "65") #'ignore)))
    (egaf-podcast-api-notify
     app (if next-muted "已静音" "已取消静音") 'info 1.2)))

(defun egaf-podcast-api-adjust-volume (client app delta)
  "Adjust playback volume by DELTA percent."
  (let ((cur (float (or (egaf-untracked (egaf-get app :volume)) 75.0))))
    (egaf-podcast-api-set-volume client app (+ cur (float delta)))))

(defun egaf-podcast-api-set-audio-filters (client app trim-silence voice-boost)
  "Update native `mpv' podcast DSP filters (TRIM-SILENCE and VOICE-BOOST)."
  (let ((ts (not (null trim-silence)))
        (vb (not (null voice-boost))))
    (egaf-batch
      (egaf-set app :trim-silence ts)
      (egaf-set app :voice-boost vb))
    (egaf-podcast-api--fire-hooks client app)
    (unless (egaf-podcast-api--mock-p)
      (egaf-podcast-api--rpc
       client (list "player-cmd" "af"
                    (json-encode `((trimSilence . ,(if ts t :json-false))
                                   (voiceBoost . ,(if vb t :json-false)))))
       #'ignore))
    (let ((tags (delq nil (list (and ts "静音跳过") (and vb "人声增强")))))
      (egaf-podcast-api-notify
       app (if tags
               (format "音频增强：%s" (string-join tags " + "))
             "已关闭音频滤镜")
       'info 1.6))))

(defun egaf-podcast-api-step-chapter (client app delta)
  "Jump to next (`> 0') or previous (`< 0') Shownotes chapter on APP."
  (let* ((chs (egaf-untracked (egaf-get app :current-chapters)))
         (n (length chs))
         (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
    (if (= n 0)
        (egaf-podcast-api-notify app "本集暂无可跳转的 Shownotes 章节" 'info 1.6)
      (let* ((cur-idx (egaf-untracked (egaf-get app :active-ch-idx -1)))
             (target-idx
              (if (> delta 0)
                  (min (1- n) (1+ cur-idx))
                (if (and (>= cur-idx 0)
                         (> (- pos (plist-get (nth cur-idx chs) :sec)) 4.0))
                    cur-idx
                  (max 0 (1- cur-idx)))))
             (ch (nth target-idx chs)))
        (when ch
          (egaf-podcast-api-seek client app (plist-get ch :sec))
          (egaf-podcast-api-notify app (format "章节 [%s] %s"
                                               (plist-get ch :time)
                                               (plist-get ch :label))
                                   'info 1.8))))))

(defun egaf-podcast-api-set-sleep (client app mode)
  "Configure sleep timer MODE (`nil', `'after-episode', or minutes integer)."
  (when (timerp (egaf-podcast-client-sleep-timer client))
    (ignore-errors (cancel-timer (egaf-podcast-client-sleep-timer client)))
    (setf (egaf-podcast-client-sleep-timer client) nil))
  (setf (egaf-podcast-client-sleep-episode-id client) nil)
  (egaf-set app :sleep-mode mode)
  (cond
   ((null mode)
    (egaf-podcast-api-notify app "已关闭睡眠定时" 'info 1.6))
   ((eq mode 'after-episode)
    (when-let* ((ep (egaf-untracked (egaf-get app :current-episode))))
      (setf (egaf-podcast-client-sleep-episode-id client) (plist-get ep :eid)))
    (egaf-podcast-api-notify app "将在本集播完后自动暂停" 'info 2.0))
   ((and (numberp mode) (> mode 0))
    (setf (egaf-podcast-client-sleep-timer client)
          (run-at-time
           (* 60.0 (float mode)) nil
           (lambda ()
             (setf (egaf-podcast-client-sleep-timer client) nil)
             (when (egaf-live-p app)
               (egaf-set app :sleep-mode nil)
               (when (eq (egaf-untracked (egaf-get app :play-state)) 'playing)
                 (egaf-podcast-api-toggle-play client app))
               (egaf-podcast-api-notify app "睡眠定时已到，已暂停播放" 'info 2.6)))))
    (egaf-podcast-api-notify
     app (format "睡眠定时：%d 分钟后自动暂停" mode) 'info 2.0))))

(defun egaf-podcast-api-poll-status (client app done)
  "Poll live `mpv' playback status asynchronously and advance queue on EOF."
  (if (or (egaf-podcast-api--mock-p)
          (< (float-time) (egaf-podcast-client-poll-hold-until client))
          (egaf-podcast-client-status-polling client))
      (funcall done nil)
    (let ((gen (egaf-podcast-client-ctrl-gen client)))
      (setf (egaf-podcast-client-status-polling client) t)
      (egaf-podcast-api--rpc
       client '("player-status")
       (lambda (res _err)
         (setf (egaf-podcast-client-status-polling client) nil)
         (when (and (egaf-live-p app)
                    (eql gen (egaf-podcast-client-ctrl-gen client))
                    (< (egaf-podcast-client-poll-hold-until client) (float-time)))
           (if (not (plist-get res :active))
               (when (eq (egaf-untracked (egaf-get app :play-state)) 'playing)
                 (egaf-set app :play-state 'idle)
                 (egaf-podcast-api--sync-clock client app nil 0.0))
             (let* ((idle (plist-get res :idle))
                    (eof (plist-get res :eof))
                    (paused (plist-get res :paused))
                    (pos (float (or (plist-get res :pos) 0.0)))
                    (dur (float (or (plist-get res :duration) 0.0)))
                    (cur (egaf-untracked (egaf-get app :current-episode)))
                    (ppref (and cur (egaf-podcast-api-podcast-pref
                                     app (plist-get cur :pid))))
                    (skip-outro (float (or (plist-get ppref :skip-outro) 0.0)))
                    (hit-outro (and (> skip-outro 0.0)
                                    (> dur (+ skip-outro 30.0))
                                    (>= pos (- dur skip-outro))))
                    (was-playing (eq (egaf-untracked (egaf-get app :play-state))
                                     'playing)))
               (cond
                ((and was-playing (or eof idle hit-outro))
                 (egaf-podcast-api--complete-episode-and-advance
                  client app cur pos))
                ((not idle)
                 (egaf-batch
                   (egaf-set app :play-state (if paused 'paused 'playing))
                   (when (> pos 0.0) (egaf-set app :pos-sec pos))
                   (when (> dur 0.0) (egaf-set app :dur-sec dur)))
                 (egaf-podcast-api--sync-clock client app (not paused) pos)
                 (egaf-podcast-api--fire-hooks client app))))))
         (funcall done nil))
       3.0))))

(defun egaf-podcast-api-quit-mpv (client)
  "Flush progress and shut down background `mpv' daemon asynchronously."
  (unless (egaf-podcast-api--mock-p)
    (when-let* ((node-bin (egaf-podcast-api--node-executable))
                (wpath (egaf-podcast-api--worker-path)))
      (egaf-process-run
       (list node-bin wpath
             "--quit-mpv"
             "--state-dir" (egaf-podcast-api--local-dir)
             "--mpv-sock" (egaf-podcast-api--mpv-sock-path))
       :timeout 3.0
       :callback #'ignore)))
  (egaf-podcast-api-cancel-all client))

(defun egaf-podcast-api-quit-mpv-sync (client)
  "Synchronously stop background `mpv' daemon on Emacs shutdown."
  (unless (egaf-podcast-api--mock-p)
    (let ((sock (egaf-podcast-api--mpv-sock-path)))
      (when (or (eq system-type 'windows-nt) (file-exists-p sock))
        (when-let* ((node-bin (egaf-podcast-api--node-executable))
                    (wpath (egaf-podcast-api--worker-path)))
          (ignore-errors
            (call-process node-bin nil nil nil
                          wpath "--quit-mpv"
                          "--state-dir" (egaf-podcast-api--local-dir)
                          "--mpv-sock" sock))))))
  (egaf-podcast-api-cancel-all client))

(provide 'egaf-podcast-api)
;;; egaf-podcast-api.el ends here
