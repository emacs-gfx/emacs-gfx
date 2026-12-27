;;; egaf-xyz-api.el --- Async Xiaoyuzhou FM bridge for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Non-blocking Xiaoyuzhou FM API, shownotes/transcript parser, cloud queue &
;; playback progress synchronizer, and `mpv' podcast engine for `egaf-xyz'.
;; Talks to the built-in zero-dependency `scripts/xyz-worker.mjs' Keep-Alive
;; NDJSON worker.  In headless `'mock' test runs, serves deterministic offline
;; podcast fixtures with zero network or subprocess I/O.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egaf)

(defvar egaf-xyz-state-dir)
(defvar egaf-xyz-download-dir)
(defvar egaf-xyz-node-program)
(defvar egaf-xyz-mpv-program)
(defvar egaf-xyz-seek-backward-seconds)
(defvar egaf-xyz-seek-forward-seconds)
(defvar egaf-xyz-transcribe-command)
(defvar egaf-xyz-font-presets)
(declare-function egaf-xyz-ui-apply-style "egaf-xyz-ui" (app &optional theme font-preset))

(defvar egaf-xyz-state-change-hook nil
  "Hook run with `(APP)' on episode, play-state, or transcript changes.")

(defvar egaf-xyz-episode-change-hook nil
  "Hook run with `(EPISODE-PLIST)' when the active episode changes.")

(defvar egaf-xyz-api--mpv-bin-cache nil
  "Cached resolved `mpv' binary as `(PROG . PATH)'.")

(cl-defstruct (egaf-xyz-client (:constructor egaf-xyz-client-create))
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
  (search-gen 0)
  (comments-gen 0)
  (transcript-gen 0)
  (qr-gen 0)
  qr-timer
  qr-last-png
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

(defun egaf-xyz-api-notify (app msg &optional variant duration)
  "Show a non-blocking toast MSG on APP clear of top tabs and bottom bar."
  (when (and app (egaf-live-p app) (not (egaf-headless-p app)))
    (egaf-ui-notify app msg
                    :variant (or variant 'info)
                    :duration (or duration 2.0)
                    :placement 'bottom-right)))

;;;; Paths, Executables & Persistence

(defconst egaf-xyz-api--package-root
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
  "Load-time package root directory for `egaf-xyz'.")

(defun egaf-xyz-api--local-dir ()
  "Return expanded local state directory (`egaf-xyz-state-dir')."
  (expand-file-name
   (or (and (boundp 'egaf-xyz-state-dir)
            (stringp egaf-xyz-state-dir)
            (not (string-empty-p egaf-xyz-state-dir))
            egaf-xyz-state-dir)
       (locate-user-emacs-file "egaf-xyz"))))

(defun egaf-xyz-api-download-dir ()
  "Return expanded local episode download directory (`egaf-xyz-download-dir')."
  (expand-file-name
   (or (and (boundp 'egaf-xyz-download-dir)
            (stringp egaf-xyz-download-dir)
            (not (string-empty-p egaf-xyz-download-dir))
            egaf-xyz-download-dir)
       "~/Music/小宇宙")))

(defun egaf-xyz-api--mpv-sock-path ()
  "Return IPC socket or named-pipe path shared between Emacs and `mpv'."
  (if (eq system-type 'windows-nt)
      (format "\\\\.\\pipe\\egaf-xyz-mpv-%s"
              (replace-regexp-in-string
               "[^a-zA-Z0-9_-]" "_" (or (user-login-name) "user")))
    (let ((cand (expand-file-name "mpv.sock" (egaf-xyz-api--local-dir))))
      (if (< (string-bytes cand) 96)
          cand
        (let ((short-dir (expand-file-name
                          (format "egaf-xyz-%d" (user-uid))
                          temporary-file-directory)))
          (make-directory short-dir t)
          (set-file-modes short-dir #o700)
          (expand-file-name "mpv.sock" short-dir))))))

(defun egaf-xyz-api--find-executable (prog extra-dirs)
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

(defun egaf-xyz-api--node-executable ()
  "Locate Node.js 18+ executable across variable `exec-path' and toolchains."
  (let ((nvm-sym (getenv "NVM_SYMLINK"))
        (volta-home (getenv "VOLTA_HOME")))
    (egaf-xyz-api--find-executable
     (or (and (boundp 'egaf-xyz-node-program) egaf-xyz-node-program) "node")
     (delq nil
           (append
            (list (and (stringp nvm-sym) (not (string-empty-p nvm-sym)) nvm-sym)
                  (and (stringp volta-home) (not (string-empty-p volta-home))
                       (expand-file-name "bin" volta-home)))
            (nreverse (ignore-errors (file-expand-wildcards "~/.nvm/versions/node/*/bin")))
            (when (eq system-type 'windows-nt)
              (append
               (list "C:/Program Files/nodejs"
                     "C:/Program Files (x86)/nodejs"
                     "D:/Apps/nodejs"
                     "C:/msys64/ucrt64/bin"
                     "C:/msys64/mingw64/bin"
                     (expand-file-name "scoop/shims" "~")
                     (expand-file-name "scoop/apps/nodejs/current" "~")
                     (expand-file-name "scoop/apps/nodejs-lts/current" "~")
                     (expand-file-name "AppData/Local/Programs/nodejs" "~")
                     (expand-file-name "AppData/Local/Microsoft/WinGet/Links" "~")
                     (expand-file-name "AppData/Local/Volta/bin" "~"))
               (nreverse
                (ignore-errors
                  (file-expand-wildcards
                   (expand-file-name "AppData/Roaming/nvm/v*" "~")))))))))))

(defun egaf-xyz-api--mpv-executable ()
  "Locate `mpv' executable across variable `exec-path' and platform dirs."
  (let ((prog (or (and (boundp 'egaf-xyz-mpv-program) egaf-xyz-mpv-program) "mpv")))
    (if (and egaf-xyz-api--mpv-bin-cache
             (equal (car egaf-xyz-api--mpv-bin-cache) prog)
             (or (null (cdr egaf-xyz-api--mpv-bin-cache))
                 (file-executable-p (cdr egaf-xyz-api--mpv-bin-cache))))
        (cdr egaf-xyz-api--mpv-bin-cache)
      (let ((found
             (egaf-xyz-api--find-executable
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
                        (expand-file-name "AppData/Local/Microsoft/WinGet/Links" "~"))
                  (ignore-errors
                    (file-expand-wildcards
                     (expand-file-name
                      "AppData/Local/Microsoft/WinGet/Packages/*mpv*" "~")))))))))
        (when found
          (setq egaf-xyz-api--mpv-bin-cache (cons prog found)))
        found))))

(defun egaf-xyz-api--worker-path ()
  "Return absolute path to `scripts/xyz-worker.mjs'."
  (let ((cands (list (locate-library "egaf-xyz")
                     (locate-library "egaf-xyz-api")
                     (and (stringp egaf-xyz-api--package-root)
                          (expand-file-name "egaf-xyz.el"
                                            egaf-xyz-api--package-root))
                     (and load-file-name
                          (not (string-suffix-p ".eln" load-file-name))
                          load-file-name)
                     buffer-file-name)))
    (cl-loop for lib in cands
             when (stringp lib)
             for true-dir = (file-name-directory (file-truename lib))
             for root-dir = (if (string= (file-name-nondirectory
                                          (directory-file-name true-dir))
                                         "lisp")
                                (file-name-directory (directory-file-name true-dir))
                              true-dir)
             for p = (expand-file-name "scripts/xyz-worker.mjs" root-dir)
             when (file-readable-p p)
             return p)))

(defun egaf-xyz-api--write-json-file (path obj &optional modes)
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

(defun egaf-xyz-api--read-json-file (path)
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

;;;; Formatting, Shownotes HTML Sanitizer & Timestamp Parser

(defun egaf-xyz-api--id-equal (a b)
  "Return non-nil when Xiaoyuzhou IDs A and B represent the same entity."
  (and a b (string= (format "%s" a) (format "%s" b))))

(defun egaf-xyz-api-format-sec (sec)
  "Format duration SEC in seconds as `MM:SS' or `H:MM:SS' when >= 1 hour."
  (let* ((n (max 0 (round (float (or sec 0.0)))))
         (h (/ n 3600))
         (m (/ (mod n 3600) 60))
         (s (mod n 60)))
    (if (> h 0)
        (format "%d:%02d:%02d" h m s)
      (format "%02d:%02d" m s))))

(defun egaf-xyz-api-format-remaining (pos-sec dur-sec)
  "Format negative remaining time from POS-SEC and DUR-SEC (e.g. `-44:26')."
  (let ((rem (max 0.0 (- (float (or dur-sec 0.0)) (float (or pos-sec 0.0))))))
    (concat "-" (egaf-xyz-api-format-sec rem))))

(defun egaf-xyz-api-format-hours (sec)
  "Format cumulative listening seconds SEC into readable hours/minutes."
  (let* ((n (max 0 (round (float (or sec 0.0)))))
         (h (/ n 3600))
         (m (/ (mod n 3600) 60)))
    (cond
     ((>= h 1) (format "%d 小时 %d 分钟" h m))
     ((> m 0)  (format "%d 分钟" m))
     (t        "0 分钟"))))

(defun egaf-xyz-api-format-count (n)
  "Format integer count N in compact Chinese units (e.g. `12.8万')."
  (let ((v (float (or n 0))))
    (cond
     ((>= v 100000000.0) (format "%.1f亿" (/ v 100000000.0)))
     ((>= v 10000.0)     (format "%.1f万" (/ v 10000.0)))
     ((> v 0.0)          (format "%d" (round v)))
     (t "0"))))

(defun egaf-xyz-api-parse-timestamp-str (ts)
  "Parse `HH:MM:SS' or `MM:SS' string TS into float seconds, or nil."
  (when (and (stringp ts)
             (string-match "\\`\\([0-9]\\{1,2\\}\\):\\([0-5][0-9]\\)\\(?::\\([0-5][0-9]\\)\\)?\\'"
                           (string-trim ts)))
    (let ((a (string-to-number (match-string 1 ts)))
          (b (string-to-number (match-string 2 ts)))
          (c (match-string 3 ts)))
      (if c
          (float (+ (* a 3600) (* b 60) (string-to-number c)))
        (float (+ (* a 60) b))))))

(defun egaf-xyz-api--decode-html-entities (text)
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

(defun egaf-xyz-api-clean-shownotes (html)
  "Convert HTML shownotes string into clean multi-paragraph plain text."
  (if (or (null html) (not (stringp html)) (string-empty-p (string-trim html)))
      ""
    (let ((s html))
      (setq s (replace-regexp-in-string "<style[^>]*>[[:ascii:][:nonascii:]]*?</style>" "" s t))
      (setq s (replace-regexp-in-string "<script[^>]*>[[:ascii:][:nonascii:]]*?</script>" "" s t))
      (setq s (replace-regexp-in-string "<br[ \t\r\n]*/?>" "\n" s t))
      (setq s (replace-regexp-in-string "</\\(p\\|div\\|li\\|h[1-6]\\|blockquote\\|section\\)>" "\n" s t))
      (setq s (replace-regexp-in-string "<li[^>]*>" "• " s t))
      (setq s (replace-regexp-in-string "<[^>]+>" "" s t))
      (setq s (egaf-xyz-api--decode-html-entities s))
      (setq s (replace-regexp-in-string "\r\n?" "\n" s t))
      (setq s (replace-regexp-in-string "[ \t]+\n" "\n" s t))
      (setq s (replace-regexp-in-string "\n\\{3,\\}" "\n\n" s t))
      (string-trim s))))

(defun egaf-xyz-api-extract-timestamps (shownotes-text &optional max-dur)
  "Extract chapter outline plists from SHOWNOTES-TEXT within MAX-DUR."
  (let ((clean (egaf-xyz-api-clean-shownotes shownotes-text))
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
                 (sec (egaf-xyz-api-parse-timestamp-str ts-str))
                 (before (string-trim (substring ln 0 mb)))
                 (after (string-trim
                         (replace-regexp-in-string
                          "\\`[-:：·— \t]+" ""
                          (substring ln me))))
                 (clean-before (replace-regexp-in-string "\\`[•*0-9.、 \t-]+" "" before))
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

(defun egaf-xyz-api-active-transcript-index (segments pos-sec)
  "Return 0-based active transcript index in SEGMENTS at POS-SEC, or -1.
Each element in SEGMENTS is `(SEC . TEXT)'."
  (let ((idx -1)
        (i 0)
        (p (float (or pos-sec 0.0))))
    (dolist (seg segments)
      (when (<= (car seg) (+ p 0.35))
        (setq idx i))
      (cl-incf i))
    idx))

(defun egaf-xyz-api-parse-srt-or-md (content)
  "Parse timestamped Markdown or SRT CONTENT into `((SEC . TEXT) ...)'."
  (when (and (stringp content) (not (string-empty-p content)))
    (let ((out nil))
      (dolist (ln (split-string content "\n"))
        (let ((trim (string-trim ln)))
          (cond
           ;; Markdown: **[12:34]** or [12:34] paragraph
           ((string-match "\\`\\(?:\\*\\*\\)?\\[\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)\\]\\(?:\\*\\*\\)?[ \t]*\\(.+\\)\\'" trim)
            (let ((sec (egaf-xyz-api-parse-timestamp-str (match-string 1 trim)))
                  (txt (string-trim (match-string 2 trim))))
              (when (and sec (not (string-empty-p txt)))
                (push (cons sec txt) out)))))))
      (if out
          (nreverse out)
        ;; SRT fallback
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
                             (string-match "\\([0-9]\\{2\\}:[0-9]\\{2\\}:[0-9]\\{2\\}\\)" hdr))
                    (let ((sec (egaf-xyz-api-parse-timestamp-str (match-string 1 hdr)))
                          (txt (string-trim (string-join body " "))))
                      (when (and sec (not (string-empty-p txt)))
                        (push (cons sec txt) out))))))))
          (nreverse out))))))

;;;; Normalizers (Worker JSON -> Canonical Elisp Plists)

(defun egaf-xyz-api--norm-episode (raw &optional idx)
  "Normalize episode plist RAW from worker or disk into canonical Elisp shape."
  (when (and (listp raw) (or (plist-get raw :eid) (plist-get raw :id)))
    (let* ((eid (format "%s" (or (plist-get raw :eid) (plist-get raw :id))))
           (dur (round (float (or (plist-get raw :duration) 0))))
           (prog (round (float (or (plist-get raw :progress-sec)
                                   (plist-get raw :progressSec) 0))))
           (shownotes (or (plist-get raw :shownotes) ""))
           (raw-sum (string-trim (or (plist-get raw :summary) "")))
           (summary
            (if (not (string-empty-p raw-sum))
                raw-sum
              (let ((flat (string-trim
                           (replace-regexp-in-string
                            "[ \t\r\n]+" " "
                            (egaf-xyz-api-clean-shownotes shownotes)))))
                (if (> (length flat) 120)
                    (concat (substring flat 0 119) "…")
                  flat)))))
      (list :eid eid
            :id eid
            :idx (or idx (plist-get raw :idx) 0)
            :pid (format "%s" (or (plist-get raw :pid) ""))
            :title (or (plist-get raw :title) "未命名单集")
            :podcast-title (or (plist-get raw :podcast-title)
                               (plist-get raw :podcastTitle) "")
            :podcast-color (or (plist-get raw :podcast-color)
                               (plist-get raw :podcastColor) "")
            :category (or (plist-get raw :category) "")
            :author (or (plist-get raw :author) "")
            :duration dur
            :duration-str (egaf-xyz-api-format-sec dur)
            :pub-date (or (plist-get raw :pub-date) (plist-get raw :pubDate) "")
            :cover (or (plist-get raw :cover) "")
            :audio-url (or (plist-get raw :audio-url) (plist-get raw :audioUrl) "")
            :media-id (or (plist-get raw :media-id) (plist-get raw :mediaId) "")
            :is-private (not (null (or (plist-get raw :is-private)
                                       (plist-get raw :isPrivate))))
            :pay-type (or (plist-get raw :pay-type) (plist-get raw :payType) "FREE")
            :play-count (or (plist-get raw :play-count) (plist-get raw :playCount) 0)
            :comment-count (or (plist-get raw :comment-count) (plist-get raw :commentCount) 0)
            :favorite-count (or (plist-get raw :favorite-count) (plist-get raw :favoriteCount) 0)
            :clap-count (or (plist-get raw :clap-count) (plist-get raw :clapCount) 0)
            :favorited (not (null (plist-get raw :favorited)))
            :is-finished (not (null (or (plist-get raw :is-finished)
                                        (plist-get raw :isFinished))))
            :is-played (not (null (or (plist-get raw :is-played)
                                      (plist-get raw :isPlayed))))
            :progress-sec prog
            :summary summary
            :shownotes shownotes
            :has-transcript (not (null (or (plist-get raw :has-transcript)
                                           (plist-get raw :hasTranscript))))
            :local-file (or (plist-get raw :local-file) (plist-get raw :localFile) "")
            :pick-comment (or (plist-get raw :pick-comment) (plist-get raw :pickComment) "")))))

(defun egaf-xyz-api--norm-sticker (raw)
  "Normalize sticker plist RAW from worker into canonical Elisp shape."
  (when (and (listp raw) (plist-get raw :name))
    (list :id (format "%s" (or (plist-get raw :id) (plist-get raw :name)))
          :name (or (plist-get raw :name) "纪念贴纸")
          :description (or (plist-get raw :description) "")
          :issuer (or (plist-get raw :issuer) "小宇宙")
          :image (or (plist-get raw :image) "")
          :owned-at (or (plist-get raw :owned-at) (plist-get raw :ownedAt) ""))))

(defun egaf-xyz-api--bins-from-claps (claps dur-sec &optional bin-count)
  "Build BIN-COUNT histogram bins strictly from real CLAPS across DUR-SEC."
  (let* ((n (or bin-count 40))
         (dur (max 1.0 (float (or dur-sec 1.0))))
         (vec (make-vector n 1)))
    (dolist (c claps)
      (let* ((sec (float (or (plist-get c :sec) 0.0)))
             (score (max 1 (round (float (or (plist-get c :score) 1.0)))))
             (idx (min (1- n) (max 0 (floor (* (/ sec dur) n))))))
        (aset vec idx (+ (aref vec idx) score))
        (when (> idx 0)
          (aset vec (1- idx) (+ (aref vec (1- idx)) (/ score 3))))
        (when (< (1+ idx) n)
          (aset vec (1+ idx) (+ (aref vec (1+ idx)) (/ score 3))))))
    (append vec nil)))

(defun egaf-xyz-api--norm-podcast (raw)
  "Normalize podcast plist RAW from worker into canonical Elisp shape."
  (when (and (listp raw) (plist-get raw :pid))
    (let ((pid (format "%s" (plist-get raw :pid)))
          (psec (or (plist-get raw :played-seconds)
                    (plist-get raw :playedSeconds))))
      (list :pid pid
            :id pid
            :title (or (plist-get raw :title) "未命名播客")
            :author (or (plist-get raw :author) "")
            :brief (or (plist-get raw :brief) "")
            :description (or (plist-get raw :description) (plist-get raw :brief) "")
            :cover (or (plist-get raw :cover) "")
            :episode-count (or (plist-get raw :episode-count) (plist-get raw :episodeCount) 0)
            :subscription-count (or (plist-get raw :subscription-count)
                                    (plist-get raw :subscriptionCount) 0)
            :subscribed (not (null (plist-get raw :subscribed)))
            :starred (not (null (plist-get raw :starred)))
            :has-unread (not (null (or (plist-get raw :has-unread)
                                       (plist-get raw :hasUnread))))
            :latest-pub-date (or (plist-get raw :latest-pub-date)
                                 (plist-get raw :latestPubDate) "")
            :played-seconds (and (numberp psec) (> psec 0) (round psec))
            :color (or (plist-get raw :color) "")))))

(defun egaf-xyz-api--norm-comment (raw)
  "Normalize comment plist RAW from worker into canonical Elisp shape."
  (when (and (listp raw) (plist-get raw :id))
    (list :id (format "%s" (plist-get raw :id))
          :text (or (plist-get raw :text) "")
          :author (or (plist-get raw :author) "听友")
          :avatar (or (plist-get raw :avatar) "")
          :ip-loc (or (plist-get raw :ip-loc) (plist-get raw :ipLoc) "")
          :created-at (or (plist-get raw :created-at) (plist-get raw :createdAt) "")
          :like-count (or (plist-get raw :like-count) (plist-get raw :likeCount) 0)
          :liked (not (null (plist-get raw :liked)))
          :reply-count (or (plist-get raw :reply-count) (plist-get raw :replyCount) 0)
          :pinned (not (null (plist-get raw :pinned)))
          :badges (plist-get raw :badges)
          :replies (delq nil (mapcar #'egaf-xyz-api--norm-comment
                                     (plist-get raw :replies))))))

;;;; Deterministic Offline Mock Fixtures (Headless ERT & Demo)

(defun egaf-xyz-api--mock-p ()
  "Return non-nil when running in headless mock test mode."
  (or noninteractive (eq egfx-default-backend 'mock)))

(defun egaf-xyz-api--mock-podcasts ()
  "Return deterministic subscribed/featured podcast plists with real covers."
  (list
   (list :pid "5e284e0c418a84a0462693e4" :id "5e284e0c418a84a0462693e4"
         :title "内核恐慌" :author "吴涛、Rio"
         :brief "号称硬核却没什么干货的信息技术主题娱乐节目"
         :description "探讨软件工程、开源编译器、操作系统与极客日常的技术播客。"
         :cover "https://bts-image.xyzcdn.net/aHR0cHM6Ly9wYW4uaWN1L2Fzc2V0cy9pY29uQDE2eC5wbmc=.png@small"
         :episode-count 72 :subscription-count 312000
         :subscribed t :starred t :has-unread t :latest-pub-date "2026-12-25"
         :played-seconds 184000 :color "#FC7C04")
   (list :pid "5e5c52c9418a84a04625e6cc" :id "5e5c52c9418a84a04625e6cc"
         :title "硅谷 101" :author "泓君Jane"
         :brief "分享当下最新鲜的技术、知识与思想的科技播客"
         :description "深度访谈一线 AI 研究员、系统架构师与科技创业者。"
         :cover "https://bts-image.xyzcdn.net/aHR0cHM6Ly9jZG4uZmlyZXNpZGUuZm0vZmlsZS9maXJlc2lkZS1pbWFnZXMtMjAyNC9wb2RjYXN0cy9pbWFnZXMvZi9mMGYyMDM3Ni04ZmFmLTQ5NDAtYjkyMC04NGFmNmM3MzRlMmQvY292ZXIuanBnP3Y9Ng==.jpg@small"
         :episode-count 265 :subscription-count 845000
         :subscribed t :starred t :has-unread t :latest-pub-date "2026-12-24"
         :played-seconds 136800 :color "#FB5B05")
   (list :pid "60de7c003dd577b40d5a40f3" :id "60de7c003dd577b40d5a40f3"
         :title "声动早咖啡" :author "声动活泼"
         :brief "用一杯咖啡的时间同步商业科技新知"
         :description "工作清晨十五分钟高密度商业与技术焦点解读。"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :episode-count 640 :subscription-count 1260000
         :subscribed t :starred nil :has-unread nil :latest-pub-date "2026-12-26"
         :played-seconds 82800 :color "#B8672E")
   (list :pid "611719d3cb0b82e1df0ad29e" :id "611719d3cb0b82e1df0ad29e"
         :title "无人知晓" :author "孟岩"
         :brief "聊聊投资、技术、创作与人心"
         :description "聚焦长期主义思考、工程哲学与深度人物对谈。"
         :cover "https://image.xyzcdn.net/FrJquLUC5yZR0tQrShVB857O8J8g.jpg@small"
         :episode-count 46 :subscription-count 690000
         :subscribed nil :starred nil :has-unread nil :latest-pub-date "2026-12-20"
         :played-seconds 39600 :color "#1E2F84")
   (list :pid "6013f9f58e2f7ee375cf4216" :id "6013f9f58e2f7ee375cf4216"
         :title "知行小酒馆" :author "有知有行"
         :brief "关注投资理财，更关注怎样更好地生活"
         :description "有知有行出品的一档分享投资与生活洞察的播客节目。"
         :cover "https://image.xyzcdn.net/Fso6ZPHSi62eZJOLhorcqpx8TEwv.jpg@small"
         :episode-count 264 :subscription-count 780000
         :subscribed t :starred nil :has-unread t :latest-pub-date "2026-12-23"
         :played-seconds 18800 :color "#BA3B2E")
   (list :pid "6021f949a789fca4eff4492c" :id "6021f949a789fca4eff4492c"
         :title "翻滚吧！播浪！" :author "相征"
         :brief "记录中文播客创作者与声音浪潮"
         :description "与播客创作者一起探讨音频媒介与表达。"
         :cover "https://bts-image.xyzcdn.net/aHR0cHM6Ly9pbWFnZS54eXpjZG4ubmV0L0Z1dmVpOTJrZXE0Z19Fd1pyMXZ3WmRKY0FRNEYuanBn.jpg@small"
         :episode-count 14 :subscription-count 96000
         :subscribed t :starred nil :has-unread nil :latest-pub-date "2026-12-18"
         :played-seconds 12400 :color "#1424F4")))

(defun egaf-xyz-api--mock-episodes ()
  "Return deterministic mock episode plists with real xyzcdn covers."
  (list
   (list :eid "676a1001e99bdef7d3990001" :id "676a1001e99bdef7d3990001" :idx 0
         :pid "5e284e0c418a84a0462693e4"
         :title "Vol.92 为什么我们在 2026 年把 GPU 渲染器塞进了 Emacs"
         :podcast-title "内核恐慌" :podcast-color "#FC7C04"
         :category "科技" :author "吴涛、Rio"
         :duration 3420 :duration-str "57:00" :pub-date "2026-12-25"
         :cover "https://bts-image.xyzcdn.net/aHR0cHM6Ly9wYW4uaWN1L2Fzc2V0cy9pY29uQDE2eC5wbmc=.png@small"
         :audio-url "https://media.xyzcdn.net/mock-92.m4a"
         :media-id "mock-media-001" :is-private nil :pay-type "FREE"
         :play-count 48200 :comment-count 186 :favorite-count 920 :clap-count 74
         :favorited t :is-finished nil :is-played t :progress-sec 754
         :has-transcript t :local-file ""
         :pick-comment "当可编程文本缓冲区遇上 60 FPS SDF 矢量合成，编辑器边界被彻底改写。"
         :summary "本期我们聊一聊声明式 GPU 界面与 Emacs 缓冲区同构设计：为什么传统终端 TUI 和 Electron 都差一口气，空间文本同构如何直接在 GPU 界面按 C-s 与 C-x C-q。"
         :shownotes "<p>本期我们聊一聊声明式 GPU 界面与 Emacs 缓冲区同构设计。</p><ul><li>00:00 开场与近期工具链变化</li><li>04:15 为什么传统终端 TUI 和 Electron 都差一口气</li><li>12:34 空间文本同构：直接在 GPU 界面按 C-s 与 C-x C-q</li><li>28:50 跨端播客进度同步与 Org 时间戳笔记工作流</li><li>46:10 听友问答与下期预告</li></ul>")
   (list :eid "676a1002e99bdef7d3990002" :id "676a1002e99bdef7d3990002" :idx 1
         :pid "5e5c52c9418a84a04625e6cc"
         :title "E265 AI 十倍速的一周：端侧推理与桌面工作站跨过临界点"
         :podcast-title "硅谷 101" :podcast-color "#FB5B05"
         :category "科技" :author "泓君Jane"
         :duration 4180 :duration-str "1:09:40" :pub-date "2026-12-24"
         :cover "https://image.xyzcdn.net/5e5c52c9418a84a04625e6cc/FtmKnodLMm2rhx25nK5_rYszADoY.jpg@small"
         :audio-url "https://media.xyzcdn.net/mock-188.m4a"
         :media-id "mock-media-002" :is-private nil :pay-type "FREE"
         :play-count 125400 :comment-count 342 :favorite-count 2150 :clap-count 128
         :favorited nil :is-finished nil :is-played nil :progress-sec 0
         :has-transcript t :local-file ""
         :pick-comment "拆解桌面级统一内存架构如何改变本地语音转写与代码辅助。"
         :summary "深度拆解桌面级大统一内存架构：43 倍实时本地语音转写意味着什么，低延迟隐私计算与 2027 个人算力工作站新趋势。"
         :shownotes "<p>00:00 嘉宾介绍<br/>08:20 43 倍实时本地语音转写意味着什么<br/>24:15 延迟、隐私与离线工作流<br/>51:00 2027 硬件展望</p>")
   (list :eid "676a1003e99bdef7d3990003" :id "676a1003e99bdef7d3990003" :idx 2
         :pid "60de7c003dd577b40d5a40f3"
         :title "早咖啡｜开源协议新博弈与小团队自托管基础设施"
         :podcast-title "声动早咖啡" :podcast-color "#B8672E"
         :category "商业" :author "声动活泼"
         :duration 1040 :duration-str "17:20" :pub-date "2026-12-26"
         :cover "https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small"
         :audio-url "https://media.xyzcdn.net/mock-640.m4a"
         :media-id "mock-media-003" :is-private nil :pay-type "FREE"
         :play-count 93100 :comment-count 114 :favorite-count 540 :clap-count 39
         :favorited nil :is-finished t :is-played t :progress-sec 1040
         :has-transcript nil :local-file "/tmp/mock-coffee.m4a"
         :pick-comment "十五分钟算清云服务退潮与自托管工具回潮背后的工程成本账。"
         :summary "今日商业科技焦点：为什么越来越多中小技术团队开始把核心知识库、CI 与音频归档迁回自托管服务器。"
         :shownotes "<p>00:00 今日头条速览<br/>05:40 自托管工具回潮背后的成本账<br/>13:10 听众留言精选</p>")
   (list :eid "676a1004e99bdef7d3990004" :id "676a1004e99bdef7d3990004" :idx 3
         :pid "611719d3cb0b82e1df0ad29e"
         :title "E46 Lisp 活系统的百年复利：工程师的初心与持守"
         :podcast-title "无人知晓" :podcast-color "#1E2F84"
         :category "文化" :author "孟岩"
         :duration 2960 :duration-str "49:20" :pub-date "2026-12-20"
         :cover "https://image.xyzcdn.net/FrJquLUC5yZR0tQrShVB857O8J8g.jpg@small"
         :audio-url "https://media.xyzcdn.net/mock-54.m4a"
         :media-id "mock-media-004" :is-private nil :pay-type "FREE"
         :play-count 31900 :comment-count 95 :favorite-count 780 :clap-count 62
         :favorited t :is-finished nil :is-played nil :progress-sec 180
         :has-transcript t :local-file ""
         :pick-comment "可检查、可热改、零黑盒的交互式软件哲学。"
         :summary "从 Symbolics Lisp Machine 聊到现代可编程环境：当整个界面都能在运行时被符号自省和改写，工具如何长成自己的延伸。"
         :shownotes "<p>00:00 引言：什么是活系统<br/>11:20 符号自省与命令面板<br/>31:45 用最小核心长出完整生态</p>")))

(defun egaf-xyz-api--mock-transcript ()
  "Return deterministic mock `((SEC . TEXT) ...)' transcript lines."
  '((0.0   . "大家好，欢迎来到新一期内核恐慌，今天我们来聊一个非常折腾但又特别爽的工程实践。")
    (255.0 . "很多人在终端里写 TUI，或者干脆开一个几百兆的 Electron 窗口，但这两者在 Emacs 里都有割裂感。")
    (754.0 . "最妙的地方在于空间文本同构：眼睛看到的是 60 帧 GPU 排版，底下依然是真实的 Emacs 缓冲区。")
    (1730.0 . "你在通勤路上用手机小宇宙听到 12 分 34 秒，回到电脑前按一下空格就能从同一秒无缝接上。")
    (2770.0 . "按一下 O 键还能把当前单集和秒数直接写成一条 Org 链接嵌进今日笔记，回车随时跳回来重听。")))

(defun egaf-xyz-api--mock-claps ()
  "Return deterministic mock high-energy clap markers."
  '((:sec 255 :score 26)
    (:sec 754 :score 48)
    (:sec 1730 :score 36)
    (:sec 2770 :score 41)))

(defun egaf-xyz-api--mock-clap-bins ()
  "Return deterministic 40-bin high-energy clap histogram matching Xiaoyuzhou."
  '(14 8 7 26 11 7 8 15 24 48
    19 10 13 11 7 9 8 10 12 21
    36 16 9 11 8 10 11 10 13 11
    9 18 41 25 11 7 8 12 9 16))

(defun egaf-xyz-api--mock-stickers ()
  "Return deterministic mock Xiaoyuzhou commemorative stickers."
  '((:id "st-1" :name "宇宙漫游者" :issuer "小宇宙" :image "" :owned-at "2026-03-12")
    (:id "st-2" :name "百小时听友" :issuer "内核恐慌" :image "" :owned-at "2026-07-19")
    (:id "st-3" :name "早咖啡常客" :issuer "声动早咖啡" :image "" :owned-at "2026-10-05")
    (:id "st-4" :name "深夜电波"   :issuer "小宇宙" :image "" :owned-at "2026-12-01")))

(defun egaf-xyz-api--mock-categories ()
  "Return deterministic Xiaoyuzhou discovery category tabs."
  '((:id "all"     :name "全部")
    (:id "tech"    :name "科技")
    (:id "biz"     :name "商业")
    (:id "culture" :name "文化")
    (:id "story"   :name "故事")
    (:id "life"    :name "生活")))

(defun egaf-xyz-api--mock-comments ()
  "Return deterministic mock episode comments."
  (list
   (list :id "c-101" :author "Emacs老听友" :avatar "" :ip-loc "江苏"
         :created-at "2026-12-25" :like-count 128 :liked t :reply-count 2 :pinned t
         :badges '("你收听该节目达 100 小时")
         :text "12:34 那段空间文本同构讲得太透彻了，不用切出编辑器切歌切倍速真是刚需！"
         :replies (list (list :id "c-101-r1" :author "Rio" :avatar "" :ip-loc "上海"
                              :created-at "2026-12-25" :like-count 32 :liked nil
                              :reply-count 0 :pinned nil :badges nil :replies nil
                              :text "握手，欢迎直接按 O 插进 Org 笔记里试一下。")))
   (list :id "c-102" :author "通勤播客控" :avatar "" :ip-loc "北京"
         :created-at "2026-12-26" :like-count 54 :liked nil :reply-count 0 :pinned nil
         :badges nil :replies nil
         :text "28:50 提到的云端播放列表和秒级进度同步太实用了。")))

;;;; Persistent Worker IPC, TTL Cache & Lifecycle

(defun egaf-xyz-api--deliver-safe (cb data err)
  "Invoke CB with `(DATA ERR)', deferring if inside EGAF render/observer."
  (when (functionp cb)
    (if (or (bound-and-true-p egaf--render-phase-p)
            (bound-and-true-p egaf--observer))
        (run-at-time 0 nil (lambda () (funcall cb data err)))
      (funcall cb data err))))

(defun egaf-xyz-api-clear-cache (client)
  "Clear CLIENT's TTL response cache and advance cache epoch."
  (when (egaf-xyz-client-p client)
    (cl-incf (egaf-xyz-client-cache-epoch client))
    (when (hash-table-p (egaf-xyz-client-response-cache client))
      (clrhash (egaf-xyz-client-response-cache client)))))

(defun egaf-xyz-api-qr-cancel (client)
  "Cancel any active QR login polling timer on CLIENT."
  (when (egaf-xyz-client-p client)
    (cl-incf (egaf-xyz-client-qr-gen client))
    (when (timerp (egaf-xyz-client-qr-timer client))
      (ignore-errors (cancel-timer (egaf-xyz-client-qr-timer client))))
    (setf (egaf-xyz-client-qr-timer client) nil)))

(defun egaf-xyz-api--worker-filter (client _proc chunk)
  "Accumulate NDJSON CHUNK from CLIENT's worker and resolve pending callbacks."
  (let ((buf (egaf-xyz-client-worker-buf client)))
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
                     (pend (egaf-xyz-client-worker-pending client))
                     (entry (gethash rid pend)))
                (when entry
                  (remhash rid pend)
                  (when (timerp (cdr entry))
                    (ignore-errors (cancel-timer (cdr entry))))
                  (if (plist-get parsed :ok)
                      (egaf-xyz-api--deliver-safe (car entry) (plist-get parsed :data) nil)
                    (egaf-xyz-api--deliver-safe
                     (car entry) nil (or (plist-get parsed :error) "小宇宙请求失败"))))))))))))

(defun egaf-xyz-api--ensure-worker (client)
  "Return live Keep-Alive Node worker for CLIENT, spawning if needed."
  (let ((proc (egaf-xyz-client-worker-proc client)))
    (if (process-live-p proc)
        proc
      (when-let* ((node-bin (egaf-xyz-api--node-executable))
                  (wpath (egaf-xyz-api--worker-path)))
        (let* ((st-dir (egaf-xyz-api--local-dir))
               (sock (egaf-xyz-api--mpv-sock-path))
               (mpv-bin (or (egaf-xyz-api--mpv-executable) "mpv"))
               (buf (generate-new-buffer " *egaf-xyz-worker*" t))
               (err-proc nil)
               (p nil))
          (condition-case nil
              (progn
                (setq err-proc (make-pipe-process
                                :name "egaf-xyz-worker-stderr"
                                :buffer nil
                                :noquery t
                                :filter #'ignore
                                :sentinel #'ignore))
                (setq p (make-process
                         :name "egaf-xyz-worker"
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
                                   (egaf-xyz-api--worker-filter client pr chunk))
                         :sentinel (lambda (pr _ev)
                                     (when (memq (process-status pr) '(exit signal failed))
                                       (when (eq pr (egaf-xyz-client-worker-proc client))
                                         (let ((pend (egaf-xyz-client-worker-pending client))
                                               (cbs nil))
                                           (maphash (lambda (_id pair)
                                                      (when (timerp (cdr pair))
                                                        (ignore-errors (cancel-timer (cdr pair))))
                                                      (push (car pair) cbs))
                                                    pend)
                                           (clrhash pend)
                                           (setf (egaf-xyz-client-worker-proc client) nil)
                                           (when (process-live-p err-proc)
                                             (ignore-errors (delete-process err-proc)))
                                           (setf (egaf-xyz-client-worker-stderr client) nil)
                                           (when (buffer-live-p buf)
                                             (let ((kill-buffer-query-functions nil))
                                               (ignore-errors (kill-buffer buf))))
                                           (setf (egaf-xyz-client-worker-buf client) nil)
                                           (dolist (cb cbs)
                                             (egaf-xyz-api--deliver-safe cb nil "Worker exited"))))))))
                (setf (egaf-xyz-client-worker-buf client) buf
                      (egaf-xyz-client-worker-stderr client) err-proc
                      (egaf-xyz-client-worker-proc client) p)
                p)
            (error
             (when (process-live-p err-proc) (ignore-errors (delete-process err-proc)))
             (when (buffer-live-p buf)
               (let ((kill-buffer-query-functions nil))
                 (ignore-errors (kill-buffer buf))))
             nil)))))))

(defun egaf-xyz-api--stop-worker (client)
  "Terminate CLIENT's persistent Keep-Alive Node worker."
  (when (egaf-xyz-client-p client)
    (let ((pend (egaf-xyz-client-worker-pending client))
          (cbs nil))
      (when (hash-table-p pend)
        (maphash (lambda (_id pair)
                   (when (timerp (cdr pair))
                     (ignore-errors (cancel-timer (cdr pair))))
                   (push (car pair) cbs))
                 pend)
        (clrhash pend))
      (when (hash-table-p (egaf-xyz-client-inflight-map client))
        (clrhash (egaf-xyz-client-inflight-map client)))
      (when (process-live-p (egaf-xyz-client-worker-proc client))
        (ignore-errors (delete-process (egaf-xyz-client-worker-proc client))))
      (setf (egaf-xyz-client-worker-proc client) nil)
      (when (process-live-p (egaf-xyz-client-worker-stderr client))
        (ignore-errors (delete-process (egaf-xyz-client-worker-stderr client))))
      (setf (egaf-xyz-client-worker-stderr client) nil)
      (when (buffer-live-p (egaf-xyz-client-worker-buf client))
        (let ((kill-buffer-query-functions nil))
          (ignore-errors (kill-buffer (egaf-xyz-client-worker-buf client)))))
      (setf (egaf-xyz-client-worker-buf client) nil)
      (dolist (cb cbs)
        (egaf-xyz-api--deliver-safe cb nil "Worker stopped")))))

(defun egaf-xyz-api-cancel-all (client)
  "Cancel all active subprocesses, worker, and timers tracked by CLIENT."
  (when (egaf-xyz-client-p client)
    (egaf-xyz-api--stop-worker client)
    (egaf-xyz-api-qr-cancel client)
    (when (egaf-process-live-p (egaf-xyz-client-transcribe-job client))
      (egaf-process-cancel (egaf-xyz-client-transcribe-job client)))
    (setf (egaf-xyz-client-transcribe-job client) nil)
    (dolist (j (egaf-xyz-client-jobs client))
      (when (egaf-process-live-p j)
        (egaf-process-cancel j)))
    (setf (egaf-xyz-client-jobs client) nil)
    (dolist (tm (list (egaf-xyz-client-clock-timer client)
                      (egaf-xyz-client-sleep-timer client)))
      (when (timerp tm) (ignore-errors (cancel-timer tm))))
    (setf (egaf-xyz-client-clock-timer client) nil
          (egaf-xyz-client-sleep-timer client) nil
          (egaf-xyz-client-sleep-episode-id client) nil
          (egaf-xyz-client-status-polling client) nil)
    (when-let* ((qr-png (egaf-xyz-client-qr-last-png client)))
      (when (file-exists-p qr-png) (ignore-errors (delete-file qr-png)))
      (setf (egaf-xyz-client-qr-last-png client) nil))))

(defun egaf-xyz-api--cache-policy (cmd)
  "Return TTL seconds for read CMD, `'invalidate' for writes, or nil."
  (cond
   ((member cmd '("import-mac-app" "token-login" "logout" "subscribe"
                  "subscription-star" "favorite-toggle" "comment-create"
                  "comment-like" "clap-create" "download-episode"
                  "delete-download" "refresh-recommend"))
    'invalidate)
   ((member cmd '("podcast-detail" "episode-detail" "transcript" "top-list")) 120.0)
   ((member cmd '("discover" "category-content" "mileage-list" "subscriptions"
                  "favorites" "history" "search" "comments" "comment-thread"))
    45.0)
   (t nil)))

(defun egaf-xyz-api--rpc (client args callback &optional timeout)
  "Send NDJSON RPC ARGS over CLIENT worker with TTL cache and dedupe."
  (let* ((cmd (car args))
         (policy (egaf-xyz-api--cache-policy cmd))
         (ttl (and (numberp policy) policy))
         (cache (and (egaf-xyz-client-p client) (egaf-xyz-client-response-cache client)))
         (inflight (and (egaf-xyz-client-p client) (egaf-xyz-client-inflight-map client)))
         (now (float-time)))
    (when (eq policy 'invalidate)
      (egaf-xyz-api-clear-cache client))
    (let ((start-epoch (and (egaf-xyz-client-p client)
                            (egaf-xyz-client-cache-epoch client))))
      (cond
       ((and ttl cache
             (let ((hit (gethash args cache)))
               (and hit (> (car hit) now))))
        (egaf-xyz-api--deliver-safe callback (cdr (gethash args cache)) nil))
       ((and ttl inflight (gethash args inflight))
        (puthash args (cons callback (gethash args inflight)) inflight))
       (t
        (when (and ttl inflight)
          (puthash args (list callback) inflight))
        (let* ((finish
                (lambda (data err)
                  (when (and (eq policy 'invalidate) (null err) (egaf-xyz-client-p client))
                    (egaf-xyz-api-clear-cache client))
                  (when (and ttl cache (null err) data
                             (eql start-epoch (egaf-xyz-client-cache-epoch client)))
                    (puthash args (cons (+ (float-time) ttl) data) cache))
                  (let ((waiters (if (and ttl inflight)
                                     (prog1 (nreverse (gethash args inflight))
                                       (remhash args inflight))
                                   (list callback))))
                    (dolist (cb waiters)
                      (egaf-xyz-api--deliver-safe cb data err)))))
               (worker (and (egaf-xyz-client-p client)
                            (egaf-xyz-api--ensure-worker client))))
          (if (process-live-p worker)
              (let* ((rid (cl-incf (egaf-xyz-client-worker-seq client)))
                     (pend (egaf-xyz-client-worker-pending client))
                     (eff-timeout (float (or timeout 20.0)))
                     (tm (run-at-time
                          eff-timeout nil
                          (lambda ()
                            (when-let* ((entry (gethash rid pend)))
                              (remhash rid pend)
                              (egaf-xyz-api--deliver-safe
                               (car entry) nil "请求超时，请稍后重试")))))
                     (line (concat (json-encode
                                    `((id . ,rid)
                                      (args . ,(vconcat args))
                                      (stateDir . ,(egaf-xyz-api--local-dir))
                                      (downloadDir . ,(egaf-xyz-api-download-dir))
                                      (mpvSock . ,(egaf-xyz-api--mpv-sock-path))
                                      (mpvBin . ,(or (egaf-xyz-api--mpv-executable) "mpv"))))
                                   "\n")))
                (puthash rid (cons finish tm) pend)
                (condition-case err
                    (process-send-string worker line)
                  (error
                   (remhash rid pend)
                   (when (timerp tm) (ignore-errors (cancel-timer tm)))
                   (funcall finish nil (error-message-string err)))))
            (funcall finish nil
                     (if (null (egaf-xyz-api--node-executable))
                         "未检测到 Node.js（需 >= 18），请安装 Node.js 后重试"
                       "小宇宙后台服务启动失败")))))))))

;;;; Local Queue Persistence & Emacs Hooks

(defun egaf-xyz-api--queue-file ()
  "Return path to local `queue.json'."
  (expand-file-name "queue.json" (egaf-xyz-api--local-dir)))

(defun egaf-xyz-api-save-local-queue (app)
  "Persist active queue, episode, speed, volume, theme, and font to `queue.json'."
  (unless (egaf-xyz-api--mock-p)
    (when (and app (egaf-live-p app))
      (let* ((q (egaf-untracked (egaf-get app :queue)))
             (cur (egaf-untracked (egaf-get app :current-episode)))
             (spd (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
             (vol (float (or (egaf-untracked (egaf-get app :volume)) 75.0)))
             (thm (symbol-name (or (egaf-untracked (egaf-get app :theme)) 'emacs)))
             (fnt (symbol-name (or (egaf-untracked (egaf-get app :font-preset)) 'wenkai))))
        (ignore-errors
          (egaf-xyz-api--write-json-file
           (egaf-xyz-api--queue-file)
           `(:currentEid ,(or (and cur (plist-get cur :eid)) "")
             :speed ,spd
             :volume ,vol
             :theme ,thm
             :fontPreset ,fnt
             :episodes ,(vconcat
                         (mapcar (lambda (e)
                                   `(:eid ,(plist-get e :eid)
                                     :pid ,(plist-get e :pid)
                                     :title ,(plist-get e :title)
                                     :podcastTitle ,(plist-get e :podcast-title)
                                     :author ,(plist-get e :author)
                                     :duration ,(or (plist-get e :duration) 0)
                                     :pubDate ,(or (plist-get e :pub-date) "")
                                     :cover ,(or (plist-get e :cover) "")
                                     :audioUrl ,(or (plist-get e :audio-url) "")
                                     :mediaId ,(or (plist-get e :media-id) "")
                                     :progressSec ,(or (plist-get e :progress-sec) 0)
                                     :shownotes ,(or (plist-get e :shownotes) "")
                                     :localFile ,(or (plist-get e :local-file) "")))
                                 q)))
           #o600))))))

(defvar egaf-xyz-api--save-timers (make-hash-table :test #'eq :weakness 'key)
  "Coalesced timers for non-blocking `queue.json' writes in live GUI mode.")

(defun egaf-xyz-api-save-local-queue-async (app)
  "Schedule coalesced `egaf-xyz-api-save-local-queue' (sync in batch/tests)."
  (if (or noninteractive (egaf-xyz-api--mock-p))
      (egaf-xyz-api-save-local-queue app)
    (when (and app (egaf-live-p app))
      (when-let* ((old (gethash app egaf-xyz-api--save-timers)))
        (when (timerp old) (ignore-errors (cancel-timer old))))
      (puthash app
               (run-at-time
                0.15 nil
                (lambda ()
                  (remhash app egaf-xyz-api--save-timers)
                  (when (egaf-live-p app)
                    (egaf-xyz-api-save-local-queue app))))
               egaf-xyz-api--save-timers))))

(defun egaf-xyz-api-hydrate-local (client app)
  "Hydrate APP's initial state from local `queue.json' or mock fixtures."
  (when (and app (egaf-live-p app))
    (egaf-set app :local-hydrated t))
  (if (egaf-xyz-api--mock-p)
      (let* ((pods (egaf-xyz-api--mock-podcasts))
             (subs (cl-remove-if-not (lambda (p) (plist-get p :subscribed)) pods))
             (eps (egaf-xyz-api--mock-episodes))
             (stickers (egaf-xyz-api--mock-stickers))
             (first-ep (car eps)))
        (egaf-batch
          (egaf-set app :logged-in t)
          (egaf-set app :has-mac-container t)
          (egaf-set app :account '(:uid "mock-u1" :nickname "Geekinney" :bio "Emacs & Podcast" :ip-loc "江苏"))
          (egaf-set app :user-stats
                    (list :total-played-seconds 462000
                          :last-seven-day-seconds 31200
                          :last-thirty-day-seconds 118800
                          :tagline "谷神星自转了 15 圈"
                          :subscription-count (length subs)))
          (egaf-set app :mileage-total pods)
          (egaf-set app :mileage-30d (cl-subseq pods 0 4))
          (egaf-set app :mileage-7d (cl-subseq pods 0 3))
          (egaf-set app :stickers stickers)
          (egaf-set app :stickers-total (length stickers))
          (egaf-set app :categories (egaf-xyz-api--mock-categories))
          (egaf-set app :subscriptions subs)
          (egaf-set app :inbox eps)
          (egaf-set app :discover-episodes eps)
          (egaf-set app :discover-podcasts pods)
          (egaf-set app :editor-picks (cl-subseq eps 0 3))
          (egaf-set app :listener-picks (cl-subseq eps 1 4))
          (egaf-set app :chart-hot eps)
          (egaf-set app :chart-trending (reverse eps))
          (egaf-set app :chart-new-star (cl-subseq eps 0 2))
          (egaf-set app :favorites (cl-remove-if-not (lambda (e) (plist-get e :favorited)) eps))
          (egaf-set app :history eps)
          (egaf-set app :history-loaded t)
          (egaf-set app :downloads (list (nth 2 eps)))
          (egaf-set app :queue (copy-sequence eps))
          (egaf-set app :current-episode first-ep)
          (egaf-set app :pos-sec (float (or (plist-get first-ep :progress-sec) 0)))
          (egaf-set app :dur-sec (float (max 1 (or (plist-get first-ep :duration) 1))))
          (egaf-set app :claps (egaf-xyz-api--mock-claps))
          (egaf-set app :clap-bins (egaf-xyz-api--mock-clap-bins))
          (egaf-set app :comments-episode first-ep)
          (egaf-set app :comments-list (egaf-xyz-api--mock-comments))
          (egaf-set app :comments-total (length (egaf-xyz-api--mock-comments)))
          (egaf-set app :transcript-lines (egaf-xyz-api--mock-transcript))
          (egaf-set app :transcript-status 'available)
          (egaf-set app :loading nil)))
    (let ((saved (egaf-xyz-api--read-json-file (egaf-xyz-api--queue-file))))
      (when saved
        (let* ((eps (cl-loop for raw in (plist-get saved :episodes)
                             for i from 0
                             for n = (egaf-xyz-api--norm-episode raw i)
                             when n collect n))
               (cid (plist-get saved :currentEid))
               (cur (or (and (stringp cid) (not (string-empty-p cid))
                             (cl-find cid eps :key (lambda (e) (plist-get e :eid)) :test #'equal))
                        (car eps))))
          (egaf-batch
            (when eps (egaf-set app :queue eps))
            (when cur
              (egaf-set app :current-episode cur)
              (egaf-set app :pos-sec (float (or (plist-get cur :progress-sec) 0)))
              (egaf-set app :dur-sec (float (max 1 (or (plist-get cur :duration) 1)))))
            (when (numberp (plist-get saved :speed))
              (egaf-set app :playback-speed (float (plist-get saved :speed))))
            (when (numberp (plist-get saved :volume))
              (egaf-set app :volume (float (plist-get saved :volume)))))
          (let* ((raw-thm (plist-get saved :theme))
                 (thm-sym (and (stringp raw-thm) (intern raw-thm)))
                 (valid-thm (and (memq thm-sym '(emacs xyz-light xyz-dark)) thm-sym))
                 (raw-fnt (plist-get saved :fontPreset))
                 (fnt-sym (and (stringp raw-fnt) (intern raw-fnt)))
                 (valid-fnt (and fnt-sym
                                 (boundp 'egaf-xyz-font-presets)
                                 (assq fnt-sym egaf-xyz-font-presets)
                                 fnt-sym)))
            (when (or valid-thm valid-fnt)
              (egaf-xyz-ui-apply-style app valid-thm valid-fnt)))
          (when cur
            (egaf-xyz-api-load-episode-extras client app cur)))))
    (egaf-xyz-api-poll-status client app #'ignore)))

(defun egaf-xyz-api--fire-hooks (client app)
  "Run episode and state change hooks on CLIENT and APP when updated."
  (when (and (egaf-xyz-client-p client) app (egaf-live-p app))
    (let* ((ep (egaf-untracked (egaf-get app :current-episode)))
           (eid (and ep (plist-get ep :eid)))
           (st (egaf-untracked (egaf-get app :play-state)))
           (tlines (egaf-untracked (egaf-get app :transcript-lines)))
           (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))
           (tidx (and tlines (egaf-xyz-api-active-transcript-index tlines pos)))
           (sig (list st eid tidx)))
      (when (and eid (not (equal eid (egaf-xyz-client-last-episode-id client))))
        (setf (egaf-xyz-client-last-episode-id client) eid)
        (run-hook-with-args 'egaf-xyz-episode-change-hook ep))
      (unless (equal sig (egaf-xyz-client-last-hook-sig client))
        (setf (egaf-xyz-client-last-hook-sig client) sig)
        (run-hook-with-args 'egaf-xyz-state-change-hook app)))))

;;;; Data Hydration, Navigation Loaders & Login Actions

(defun egaf-xyz-api--sub-sort-string (sort-mode)
  "Map Elisp subscription SORT-MODE symbol to worker `sortBy' parameter."
  (pcase sort-mode
    ('subscribed "subscribedAt")
    ('starred    "starred")
    (_           "latestEpisodePubDate")))

(defun egaf-xyz-api-load-subscriptions (client app sort-mode)
  "Reload subscribed podcasts on APP sorted by SORT-MODE."
  (let* ((eff (if (memq sort-mode '(updated subscribed starred)) sort-mode 'updated))
         (sort-str (egaf-xyz-api--sub-sort-string eff)))
    (egaf-set app :sub-sort eff)
    (if (egaf-xyz-api--mock-p)
        (let* ((cur (copy-sequence (egaf-untracked (egaf-get app :subscriptions))))
               (sorted
                (pcase eff
                  ('subscribed (reverse cur))
                  ('starred (append (cl-remove-if-not (lambda (p) (plist-get p :starred)) cur)
                                    (cl-remove-if (lambda (p) (plist-get p :starred)) cur)))
                  (_ (cl-remove-if-not (lambda (p) (plist-get p :subscribed))
                                       (egaf-xyz-api--mock-podcasts))))))
          (egaf-set app :subscriptions sorted))
      (egaf-set app :sub-sort-loading t)
      (egaf-xyz-api--rpc
       client (list "subscriptions" (json-encode `((sortBy . ,sort-str))))
       (lambda (data err)
         (when (egaf-live-p app)
           (egaf-set app :sub-sort-loading nil)
           (if err
               (egaf-xyz-api-notify app (format "订阅排序加载失败：%s" err) 'warning 2.2)
             (when (eq (egaf-untracked (egaf-get app :sub-sort)) eff)
               (let ((subs (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                             (plist-get data :podcasts)))))
                 (egaf-set app :subscriptions subs))))))))))

(defun egaf-xyz-api-load-home (client app)
  "Hydrate live Xiaoyuzhou account, inbox, discovery, charts, and queue."
  (if (egaf-xyz-api--mock-p)
      (egaf-xyz-api-hydrate-local client app)
    (unless (egaf-untracked (egaf-get app :local-hydrated))
      (egaf-xyz-api-hydrate-local client app))
    (egaf-set app :loading t)
    (let ((sort-str (egaf-xyz-api--sub-sort-string
                     (egaf-untracked (egaf-get app :sub-sort 'updated)))))
      (egaf-xyz-api--rpc
       client (list "home-bundle" (json-encode `((subSortBy . ,sort-str))))
     (lambda (data err)
       (when (egaf-live-p app)
         (egaf-set app :loading nil)
         (if err
             (unless (member err '("Worker stopped" "Worker exited"))
               (egaf-xyz-api-notify app (format "加载失败：%s" err) 'warning 2.8))
           (let* ((logged-in (not (null (plist-get data :loggedIn))))
                  (has-mac (not (null (plist-get data :hasMacContainer))))
                  (acct (plist-get data :account))
                  (st (plist-get data :stats))
                  (mileage (plist-get data :mileage))
                  (m-total (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                             (plist-get mileage :total))))
                  (m-30d (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                           (plist-get mileage :thirtyDays))))
                  (m-7d (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                          (plist-get mileage :sevenDays))))
                  (inbox (cl-loop for e in (plist-get data :inbox)
                                  for i from 0
                                  for n = (egaf-xyz-api--norm-episode e i)
                                  when n collect n))
                  (disc (plist-get data :discover))
                  (disc-eps (cl-loop for e in (plist-get disc :episodes)
                                     for i from 0
                                     for n = (egaf-xyz-api--norm-episode e i)
                                     when n collect n))
                  (disc-pods (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                               (plist-get disc :podcasts))))
                  (picks (cl-loop for e in (plist-get disc :editorPicks)
                                  for i from 0
                                  for n = (egaf-xyz-api--norm-episode e i)
                                  when n collect n))
                  (lpicks (cl-loop for e in (plist-get disc :listenerPicks)
                                   for i from 0
                                   for n = (egaf-xyz-api--norm-episode e i)
                                   when n collect n))
                  (charts (plist-get data :charts))
                  (hot (cl-loop for e in (plist-get charts :hot)
                                for i from 0
                                for n = (egaf-xyz-api--norm-episode e i)
                                when n collect n))
                  (trend (cl-loop for e in (plist-get charts :trending)
                                  for i from 0
                                  for n = (egaf-xyz-api--norm-episode e i)
                                  when n collect n))
                  (star (cl-loop for e in (plist-get charts :newStar)
                                 for i from 0
                                 for n = (egaf-xyz-api--norm-episode e i)
                                 when n collect n))
                  (subs (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                          (plist-get data :subscriptions))))
                  (stickers (delq nil (mapcar #'egaf-xyz-api--norm-sticker
                                              (plist-get data :stickers))))
                  (stickers-tot (max (length stickers)
                                     (or (plist-get data :stickersTotal) 0)))
                  (raw-cats (cl-loop for c in (plist-get data :categories)
                                     for nm = (plist-get c :name)
                                     when (and (stringp nm) (not (string-empty-p nm)))
                                     collect (list :id (format "%s" (or (plist-get c :id) nm))
                                                   :name nm)))
                  (cats (if (cl-find "全部" raw-cats
                                     :key (lambda (c) (plist-get c :name)) :test #'equal)
                            raw-cats
                          (cons '(:id "all" :name "全部") raw-cats)))
                  (favs (cl-loop for e in (plist-get data :favorites)
                                 for i from 0
                                 for n = (egaf-xyz-api--norm-episode e i)
                                 when n collect n))
                  (hist (cl-loop for e in (plist-get data :history)
                                 for i from 0
                                 for n = (egaf-xyz-api--norm-episode e i)
                                 when n collect n))
                  (cq (plist-get data :cloudQueue))
                  (cq-eps (cl-loop for e in (plist-get cq :episodes)
                                   for i from 0
                                   for n = (egaf-xyz-api--norm-episode e i)
                                   when n collect n))
                  (dls (cl-loop for e in (plist-get data :downloads)
                                for i from 0
                                for n = (egaf-xyz-api--norm-episode e i)
                                when n collect n))
                  (cur-q (egaf-untracked (egaf-get app :queue)))
                  (prev-cur (egaf-untracked (egaf-get app :current-episode))))
             (egaf-batch
               (egaf-set app :logged-in logged-in)
               (egaf-set app :has-mac-container has-mac)
               (egaf-set app :account
                         (and acct
                              (list :uid (plist-get acct :uid)
                                    :nickname (or (plist-get acct :nickname) "小宇宙听友")
                                    :bio (or (plist-get acct :bio) "")
                                    :avatar (or (plist-get acct :avatar) "")
                                    :ip-loc (or (plist-get acct :ipLoc) ""))))
               (egaf-set app :user-stats
                         (and st
                              (list :total-played-seconds
                                    (or (plist-get st :totalPlayedSeconds) 0)
                                    :last-seven-day-seconds
                                    (or (plist-get st :lastSevenDaySeconds)
                                        (plist-get st :lastSevenDayPlayedSeconds) 0)
                                    :last-thirty-day-seconds
                                    (or (plist-get st :lastThirtyDaySeconds)
                                        (plist-get st :lastThirtyDayPlayedSeconds) 0)
                                    :tagline
                                    (or (plist-get st :tagline) "")
                                    :subscription-count
                                    (or (plist-get st :subscriptionCount)
                                        (length subs))
                                    :following-count
                                    (or (plist-get st :followingCount) 0)
                                    :follower-count
                                    (or (plist-get st :followerCount) 0))))
               (egaf-set app :mileage-total m-total)
               (egaf-set app :mileage-total-more (plist-get mileage :totalMore))
               (egaf-set app :mileage-30d m-30d)
               (egaf-set app :mileage-7d m-7d)
               (egaf-set app :stickers stickers)
               (egaf-set app :stickers-total stickers-tot)
               (egaf-set app :categories cats)
               (when inbox (egaf-set app :inbox inbox))
               (egaf-set app :inbox-more (plist-get data :inboxMore))
               (when disc-eps (egaf-set app :discover-episodes disc-eps))
               (when disc-pods (egaf-set app :discover-podcasts disc-pods))
               (when picks (egaf-set app :editor-picks picks))
               (egaf-set app :listener-picks lpicks)
               (when hot (egaf-set app :chart-hot hot))
               (when trend (egaf-set app :chart-trending trend))
               (when star (egaf-set app :chart-new-star star))
               (egaf-set app :subscriptions subs)
               (when favs
                 (egaf-set app :favorites favs)
                 (egaf-set app :favorites-more (plist-get data :favoritesMore)))
               (when hist
                 (egaf-set app :history hist)
                 (egaf-set app :history-more (plist-get data :historyMore))
                 (egaf-set app :history-loaded t))
               (egaf-set app :downloads dls)
               (when (and cq-eps (null cur-q))
                 (egaf-set app :queue cq-eps)
                 (unless (egaf-untracked (egaf-get app :current-episode))
                   (let ((fe (car cq-eps)))
                     (egaf-set app :current-episode fe)
                     (egaf-set app :pos-sec (float (or (plist-get fe :progress-sec) 0)))
                     (egaf-set app :dur-sec (float (max 1 (or (plist-get fe :duration) 1)))))))
               (when (and (null (egaf-untracked (egaf-get app :current-episode)))
                          (or inbox hot))
                 (let ((fe (car (or inbox hot))))
                   (egaf-set app :current-episode fe)
                   (egaf-set app :pos-sec (float (or (plist-get fe :progress-sec) 0)))
                   (egaf-set app :dur-sec (float (max 1 (or (plist-get fe :duration) 1)))))))
             (let ((now-cur (egaf-untracked (egaf-get app :current-episode))))
               (when (and now-cur
                          (or (null prev-cur)
                              (null (egaf-untracked (egaf-get app :clap-bins)))))
                 (egaf-xyz-api-load-episode-extras client app now-cur))))
           (when-let* ((auth-err (plist-get data :authError)))
             (egaf-xyz-api-notify app auth-err 'warning 3.0)))))
     35.0))))

(defun egaf-xyz-api-load-more-inbox (client app)
  "Load next page of subscription inbox updates onto APP."
  (let ((cursor (egaf-untracked (egaf-get app :inbox-more))))
    (when (and cursor (not (egaf-untracked (egaf-get app :inbox-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :inbox-more nil)
        (egaf-set app :inbox-loading t)
        (egaf-xyz-api--rpc
         client (list "inbox" (json-encode `((loadMoreKey . ,cursor))))
         (lambda (data err)
           (when (egaf-live-p app)
             (egaf-set app :inbox-loading nil)
             (unless err
               (let* ((old (egaf-untracked (egaf-get app :inbox)))
                      (base (length old))
                      (more (cl-loop for e in (plist-get data :episodes)
                                     for i from base
                                     for n = (egaf-xyz-api--norm-episode e i)
                                     when n collect n)))
                 (egaf-batch
                   (egaf-set app :inbox (append old more))
                   (egaf-set app :inbox-more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-refresh-discover (client app)
  "Refresh personalized podcast & episode recommendations on APP."
  (if (egaf-xyz-api--mock-p)
      (progn
        (egaf-batch
          (egaf-set app :discover-cat "全部")
          (egaf-set app :discover-cat-id nil)
          (egaf-set app :discover-episodes
                    (reverse (egaf-untracked (egaf-get app :discover-episodes)))))
        (egaf-xyz-api-notify app "已换一批推荐单集" 'info 1.6))
    (egaf-batch
      (egaf-set app :discover-cat "全部")
      (egaf-set app :discover-cat-id nil))
    (egaf-xyz-api--rpc
     client '("refresh-recommend")
     (lambda (data err)
       (when (egaf-live-p app)
         (if err
             (egaf-xyz-api-notify app err 'warning 2.4)
           (let ((eps (cl-loop for e in (plist-get data :episodes)
                               for i from 0
                               for n = (egaf-xyz-api--norm-episode e i)
                               when n collect n))
                 (pods (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                         (plist-get data :podcasts))))
                 (picks (cl-loop for e in (plist-get data :editorPicks)
                                 for i from 0
                                 for n = (egaf-xyz-api--norm-episode e i)
                                 when n collect n))
                 (lpicks (cl-loop for e in (plist-get data :listenerPicks)
                                  for i from 0
                                  for n = (egaf-xyz-api--norm-episode e i)
                                  when n collect n)))
             (egaf-batch
               (when eps (egaf-set app :discover-episodes eps))
               (when pods (egaf-set app :discover-podcasts pods))
               (when picks (egaf-set app :editor-picks picks))
               (when lpicks (egaf-set app :listener-picks lpicks)))
             (egaf-xyz-api-notify app "已换一批精选推荐" 'success 1.6))))))))

(defun egaf-xyz-api--cat-tab-string (tab-sym)
  "Convert category sub-tab symbol TAB-SYM (`hot', `recommend', `all') to API tab."
  (pcase tab-sym
    ('recommend "RECOMMEND")
    ('all       "ALL")
    (_          "HOT")))

(defun egaf-xyz-api-load-category (client app cat-id cat-name &optional tab-sym)
  "Load podcasts and featured episodes for Xiaoyuzhou category CAT-ID / CAT-NAME."
  (if (or (null cat-id) (equal cat-id "all") (equal cat-name "全部"))
      (egaf-batch
        (cl-incf (egaf-xyz-client-category-gen client))
        (egaf-set app :discover-cat "全部")
        (egaf-set app :discover-cat-id nil)
        (egaf-set app :category-loading nil))
    (let* ((eff-tab (or tab-sym (egaf-untracked (egaf-get app :category-tab)) 'hot))
           (api-tab (egaf-xyz-api--cat-tab-string eff-tab))
           (gen (cl-incf (egaf-xyz-client-category-gen client))))
      (egaf-batch
        (egaf-set app :discover-cat (or cat-name "分类"))
        (egaf-set app :discover-cat-id cat-id)
        (egaf-set app :category-tab eff-tab)
        (egaf-set app :category-loading t)
        (egaf-set app :category-more nil))
      (if (egaf-xyz-api--mock-p)
          (let* ((all-pods (egaf-xyz-api--mock-podcasts))
                 (all-eps (egaf-xyz-api--mock-episodes))
                 (match-eps (or (cl-remove-if-not
                                 (lambda (e) (equal (plist-get e :category) cat-name))
                                 all-eps)
                                all-eps))
                 (ord-eps (if (eq eff-tab 'recommend) (reverse match-eps) match-eps))
                 (ord-pods (if (eq eff-tab 'all) (reverse all-pods) all-pods)))
            (egaf-batch
              (egaf-set app :category-podcasts ord-pods)
              (egaf-set app :category-episodes ord-eps)
              (egaf-set app :category-more nil)
              (egaf-set app :category-loading nil)))
        (egaf-xyz-api--rpc
         client (list "category-content"
                      (json-encode `((categoryId . ,cat-id) (tab . ,api-tab))))
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-xyz-client-category-gen client)))
             (egaf-set app :category-loading nil)
             (if err
                 (egaf-xyz-api-notify app err 'warning 2.4)
               (let ((pods (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                             (plist-get data :podcasts))))
                     (eps (cl-loop for e in (plist-get data :episodes)
                                   for i from 0
                                   for n = (egaf-xyz-api--norm-episode e i)
                                   when n collect n)))
                 (egaf-batch
                   (egaf-set app :category-podcasts pods)
                   (egaf-set app :category-episodes eps)
                   (egaf-set app :category-more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-load-more-category (client app)
  "Append next page of podcasts and episodes for active category channel."
  (let ((cid (egaf-untracked (egaf-get app :discover-cat-id)))
        (cursor (egaf-untracked (egaf-get app :category-more)))
        (tab (egaf-untracked (egaf-get app :category-tab))))
    (when (and cid cursor (not (egaf-untracked (egaf-get app :category-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :category-more nil)
        (let ((gen (egaf-xyz-client-category-gen client))
              (api-tab (egaf-xyz-api--cat-tab-string tab)))
          (egaf-set app :category-loading t)
          (egaf-xyz-api--rpc
           client (list "category-content"
                        (json-encode `((categoryId . ,cid)
                                       (tab . ,api-tab)
                                       (loadMoreKey . ,cursor))))
           (lambda (data err)
             (when (and (egaf-live-p app)
                        (eql gen (egaf-xyz-client-category-gen client)))
               (egaf-set app :category-loading nil)
               (unless err
                 (let* ((old-pods (egaf-untracked (egaf-get app :category-podcasts)))
                        (old-pids (mapcar (lambda (p) (plist-get p :pid)) old-pods))
                        (new-pods (cl-remove-if
                                   (lambda (p) (member (plist-get p :pid) old-pids))
                                   (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                                     (plist-get data :podcasts)))))
                        (old-eps (egaf-untracked (egaf-get app :category-episodes)))
                        (base (length old-eps))
                        (new-eps (cl-loop for e in (plist-get data :episodes)
                                          for i from base
                                          for n = (egaf-xyz-api--norm-episode e i)
                                          when n collect n)))
                   (egaf-batch
                     (egaf-set app :category-podcasts (append old-pods new-pods))
                     (egaf-set app :category-episodes (append old-eps new-eps))
                     (egaf-set app :category-more (plist-get data :loadMoreKey)))))))))))))

(defun egaf-xyz-api-load-more-mileage (client app)
  "Append next page of cumulative per-podcast listening durations onto APP."
  (let ((cursor (egaf-untracked (egaf-get app :mileage-total-more))))
    (when (and cursor (not (egaf-untracked (egaf-get app :mileage-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :mileage-total-more nil)
        (egaf-set app :mileage-loading t)
        (egaf-xyz-api--rpc
         client (list "mileage-list"
                      (json-encode `((rank . "TOTAL") (loadMoreKey . ,cursor))))
         (lambda (data err)
           (when (egaf-live-p app)
             (egaf-set app :mileage-loading nil)
             (unless err
               (let* ((old (egaf-untracked (egaf-get app :mileage-total)))
                      (seen (mapcar (lambda (p) (plist-get p :pid)) old))
                      (more (cl-remove-if
                             (lambda (p) (member (plist-get p :pid) seen))
                             (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                               (plist-get data :items))))))
                 (egaf-batch
                   (egaf-set app :mileage-total (append old more))
                   (egaf-set app :mileage-total-more (plist-get data :loadMoreKey))
                   (egaf-set app :mileage-expanded t)))))))))))

(defun egaf-xyz-api-qr-start (client app)
  "Generate a new official Xiaoyuzhou Web login QR PNG and start 2s polling."
  (egaf-xyz-api-qr-cancel client)
  (let ((my-gen (egaf-xyz-client-qr-gen client)))
    (if (egaf-xyz-api--mock-p)
        (egaf-batch
          (egaf-set app :login-qr-id "mock-qr-ticket")
          (egaf-set app :login-qr-path nil)
          (egaf-set app :login-status "请打开手机小宇宙 App 扫码确认登录"))
      (egaf-set app :login-status "正在生成登录二维码…")
      (egaf-xyz-api--rpc
       client '("qr-create")
       (lambda (data err)
         (when (and (egaf-live-p app)
                    (eql my-gen (egaf-xyz-client-qr-gen client)))
           (if err
               (egaf-set app :login-status (format "生成二维码失败：%s" err))
             (let ((qid (plist-get data :id))
                   (png (plist-get data :pngPath)))
               (setf (egaf-xyz-client-qr-last-png client) png)
               (egaf-batch
                 (egaf-set app :login-qr-id qid)
                 (egaf-set app :login-qr-path png)
                 (egaf-set app :login-status "请用手机「小宇宙 App」扫码并点击确认登录"))
               (egaf-xyz-api--qr-schedule-poll client app qid my-gen)))))))))

(defun egaf-xyz-api--qr-schedule-poll (client app qr-id gen)
  "Schedule next 2.0s poll tick for QR-ID under generation GEN."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :login-open))
             (eql gen (egaf-xyz-client-qr-gen client)))
    (setf (egaf-xyz-client-qr-timer client)
          (run-at-time
           2.0 nil
           (lambda ()
             (when (and (egaf-live-p app)
                        (egaf-untracked (egaf-get app :login-open))
                        (eql gen (egaf-xyz-client-qr-gen client)))
               (egaf-xyz-api--rpc
                client (list "qr-poll" qr-id)
                (lambda (res err)
                  (when (and (egaf-live-p app)
                             (eql gen (egaf-xyz-client-qr-gen client)))
                    (if err
                        (egaf-xyz-api--qr-schedule-poll client app qr-id gen)
                      (pcase (plist-get res :status)
                        ("confirmed"
                         (egaf-xyz-api-qr-cancel client)
                         (egaf-xyz-api-clear-cache client)
                         (egaf-batch
                           (egaf-set app :login-open nil)
                           (egaf-set app :login-status nil)
                           (egaf-set app :logged-in t))
                         (egaf-xyz-api-notify app "扫码登录成功，正在同步订阅与收件箱" 'success 2.4)
                         (egaf-xyz-api-load-home client app))
                        ("scanned"
                         (egaf-set app :login-status "已扫码，请在手机小宇宙 App 上点「确认登录」")
                         (egaf-xyz-api--qr-schedule-poll client app qr-id gen))
                        ("expired"
                         (egaf-xyz-api-qr-cancel client)
                         (egaf-set app :login-status "二维码已过期，请点击「刷新二维码」"))
                        ("cancelled"
                         (egaf-xyz-api-qr-cancel client)
                         (egaf-set app :login-status "手机端已取消授权，可点击刷新重试"))
                        (_
                         (egaf-xyz-api--qr-schedule-poll client app qr-id gen)))))))))))))

(defun egaf-xyz-api-import-mac-login (client app)
  "One-click import credentials from local macOS Xiaoyuzhou App container."
  (if (egaf-xyz-api--mock-p)
      (progn
        (egaf-batch
          (egaf-set app :logged-in t)
          (egaf-set app :login-open nil)
          (egaf-set app :account '(:uid "mock-u1" :nickname "Geekinney" :bio "Mac App Imported")))
        (egaf-xyz-api-notify app "已导入本机小宇宙 App 登录态" 'success 2.0))
    (egaf-set app :login-status "正在读取本机小宇宙 App 容器登录态…")
    (egaf-xyz-api--rpc
     client '("import-mac-app")
     (lambda (_data err)
       (when (egaf-live-p app)
         (if err
             (egaf-set app :login-status err)
           (egaf-xyz-api-qr-cancel client)
           (egaf-batch
             (egaf-set app :login-open nil)
             (egaf-set app :login-status nil)
             (egaf-set app :logged-in t))
           (egaf-xyz-api-notify app "已复用本机小宇宙 App 登录态" 'success 2.2)
           (egaf-xyz-api-load-home client app)))))))

(defun egaf-xyz-api-submit-token-login (client app raw-token)
  "Verify and save manually pasted token string RAW-TOKEN."
  (let ((trim (string-trim (or raw-token ""))))
    (if (string-empty-p trim)
        (egaf-set app :login-status "请先粘贴 x-jike-refresh-token 或 JSON 凭据")
      (if (egaf-xyz-api--mock-p)
          (progn
            (egaf-batch
              (egaf-set app :logged-in t)
              (egaf-set app :login-open nil)
              (egaf-set app :login-token ""))
            (egaf-xyz-api-notify app "Token 登录成功" 'success 2.0))
        (egaf-set app :login-status "正在验证 Token…")
        (egaf-xyz-api--rpc
         client (list "token-login" trim)
         (lambda (_data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-set app :login-status err)
               (egaf-xyz-api-qr-cancel client)
               (egaf-batch
                 (egaf-set app :login-open nil)
                 (egaf-set app :login-token "")
                 (egaf-set app :login-status nil)
                 (egaf-set app :logged-in t))
               (egaf-xyz-api-notify app "Token 验证通过" 'success 2.2)
               (egaf-xyz-api-load-home client app)))))))))

(defun egaf-xyz-api-logout (client app)
  "Clear local Xiaoyuzhou credentials on CLIENT and reset account state."
  (egaf-xyz-api-qr-cancel client)
  (egaf-xyz-api-clear-cache client)
  (unless (egaf-xyz-api--mock-p)
    (egaf-xyz-api--rpc client '("logout") #'ignore))
  (egaf-batch
    (egaf-set app :logged-in nil)
    (egaf-set app :account nil)
    (egaf-set app :user-stats nil)
    (egaf-set app :mileage-total nil)
    (egaf-set app :mileage-total-more nil)
    (egaf-set app :mileage-30d nil)
    (egaf-set app :mileage-7d nil)
    (egaf-set app :stickers nil)
    (egaf-set app :stickers-total 0)
    (egaf-set app :inbox nil)
    (egaf-set app :subscriptions nil)
    (egaf-set app :favorites nil)
    (egaf-set app :favorites-more nil)
    (egaf-set app :history nil)
    (egaf-set app :history-more nil)
    (egaf-set app :history-loaded nil))
  (egaf-xyz-api-notify app "已退出小宇宙账号" 'info 2.0))

;;;; Podcast Detail, Search, Favorites, History, Comments & Transcript

(defun egaf-xyz-api-open-podcast (client app podcast-or-pid &optional order)
  "Load podcast detail and paginated episodes for PODCAST-OR-PID."
  (let* ((pid (if (listp podcast-or-pid)
                  (plist-get podcast-or-pid :pid)
                (format "%s" podcast-or-pid)))
         (eff-order (or order "desc"))
         (gen (cl-incf (egaf-xyz-client-detail-gen client))))
    (when (and (stringp pid) (not (string-empty-p pid)))
      (if (egaf-xyz-api--mock-p)
          (let* ((pods (egaf-xyz-api--mock-podcasts))
                 (pod (or (cl-find pid pods :key (lambda (p) (plist-get p :pid)) :test #'equal)
                          (and (listp podcast-or-pid) podcast-or-pid)
                          (car pods)))
                 (eps (or (cl-remove-if-not (lambda (e) (equal (plist-get e :pid) (plist-get pod :pid)))
                                            (egaf-xyz-api--mock-episodes))
                          (egaf-xyz-api--mock-episodes))))
            (egaf-batch
              (egaf-set app :podcast-detail
                        (list :podcast pod
                              :episodes (if (equal eff-order "asc") (reverse eps) eps)
                              :order eff-order
                              :related (cl-remove (plist-get pod :pid) pods
                                                  :key (lambda (p) (plist-get p :pid))
                                                  :test #'equal)
                              :more nil))
              (egaf-set app :detail-loading nil)))
        (egaf-batch
          (when (listp podcast-or-pid)
            (egaf-set app :podcast-detail
                      (list :podcast podcast-or-pid :episodes nil :order eff-order :more nil)))
          (egaf-set app :detail-loading t))
        (egaf-xyz-api--rpc
         client (list "podcast-detail" (json-encode `((pid . ,pid) (order . ,eff-order))))
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-xyz-client-detail-gen client)))
             (egaf-set app :detail-loading nil)
             (if err
                 (egaf-xyz-api-notify app err 'warning 2.6)
               (let ((pod (or (egaf-xyz-api--norm-podcast (plist-get data :podcast))
                              (and (listp podcast-or-pid) podcast-or-pid)))
                     (eps (cl-loop for e in (plist-get data :episodes)
                                   for i from 0
                                   for n = (egaf-xyz-api--norm-episode e i)
                                   when n collect n))
                     (rel (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                            (plist-get data :related)))))
                 (egaf-set app :podcast-detail
                           (list :podcast pod
                                 :episodes eps
                                 :order eff-order
                                 :related rel
                                 :guest (plist-get data :guest)
                                 :more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-load-more-podcast-episodes (client app)
  "Append next page of episodes to the active `:podcast-detail' view."
  (let* ((det (egaf-untracked (egaf-get app :podcast-detail)))
         (pod (plist-get det :podcast))
         (pid (plist-get pod :pid))
         (order (or (plist-get det :order) "desc"))
         (more (plist-get det :more)))
    (when (and pid more (not (egaf-untracked (egaf-get app :detail-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :podcast-detail (plist-put (copy-sequence det) :more nil))
        (egaf-set app :detail-loading t)
        (egaf-xyz-api--rpc
         client (list "podcast-detail"
                      (json-encode `((pid . ,pid) (order . ,order) (loadMoreKey . ,more))))
         (lambda (data err)
           (when (egaf-live-p app)
             (egaf-set app :detail-loading nil)
             (unless err
               (let* ((cur-det (egaf-untracked (egaf-get app :podcast-detail)))
                      (old (plist-get cur-det :episodes))
                      (base (length old))
                      (added (cl-loop for e in (plist-get data :episodes)
                                      for i from base
                                      for n = (egaf-xyz-api--norm-episode e i)
                                      when n collect n))
                      (cp (copy-sequence cur-det)))
                 (plist-put cp :episodes (append old added))
                 (plist-put cp :more (plist-get data :loadMoreKey))
                 (egaf-set app :podcast-detail cp))))))))))

(defun egaf-xyz-api-toggle-subscribe (client app podcast)
  "Toggle subscription status for PODCAST plist."
  (when-let* ((pid (plist-get podcast :pid)))
    (let* ((next-sub (not (plist-get podcast :subscribed)))
           (apply-local
            (lambda ()
              (let* ((subs (egaf-untracked (egaf-get app :subscriptions)))
                     (det (egaf-untracked (egaf-get app :podcast-detail)))
                     (st (egaf-untracked (egaf-get app :user-stats)))
                     (updated (plist-put (copy-sequence podcast) :subscribed next-sub))
                     (next-subs
                      (if next-sub
                          (cons updated
                                (cl-remove pid subs
                                           :key (lambda (p) (plist-get p :pid))
                                           :test #'equal))
                        (cl-remove pid subs
                                   :key (lambda (p) (plist-get p :pid))
                                   :test #'equal))))
                (unless next-sub
                  (plist-put updated :starred nil))
                (egaf-batch
                  (egaf-set app :subscriptions next-subs)
                  (when st
                    (let ((cp-st (copy-sequence st)))
                      (plist-put cp-st :subscription-count (length next-subs))
                      (egaf-set app :user-stats cp-st)))
                  (when (and det (equal (plist-get (plist-get det :podcast) :pid) pid))
                    (let ((cp (copy-sequence det)))
                      (plist-put cp :podcast updated)
                      (egaf-set app :podcast-detail cp))))))))
      (if (egaf-xyz-api--mock-p)
          (progn
            (funcall apply-local)
            (egaf-xyz-api-notify
             app (format "%s「%s」" (if next-sub "已订阅" "已取消订阅")
                         (or (plist-get podcast :title) ""))
             'success 1.8))
        (egaf-xyz-api--rpc
         client (list "subscribe" (json-encode `((pid . ,pid) (subscribe . ,(if next-sub t :json-false)))))
         (lambda (_data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-xyz-api-notify app err 'danger 2.4)
               (funcall apply-local)
               (egaf-xyz-api-notify
                app (format "%s「%s」" (if next-sub "已订阅" "已取消订阅")
                            (or (plist-get podcast :title) ""))
                'success 1.8)))))))))

(defun egaf-xyz-api-toggle-star (client app podcast)
  "Toggle starred priority status for subscribed PODCAST plist."
  (when-let* ((pid (plist-get podcast :pid)))
    (let* ((next-star (not (plist-get podcast :starred)))
           (apply-local
            (lambda ()
              (let* ((subs (egaf-untracked (egaf-get app :subscriptions)))
                     (det (egaf-untracked (egaf-get app :podcast-detail)))
                     (updated (let ((cp (copy-sequence podcast)))
                                (plist-put cp :subscribed t)
                                (plist-put cp :starred next-star)
                                cp))
                     (patched (mapcar (lambda (p)
                                        (if (equal (plist-get p :pid) pid)
                                            updated
                                          p))
                                      subs))
                     (starred (cl-remove-if-not (lambda (p) (plist-get p :starred)) patched))
                     (regular (cl-remove-if (lambda (p) (plist-get p :starred)) patched)))
                (egaf-batch
                  (egaf-set app :subscriptions (append starred regular))
                  (when (and det (equal (plist-get (plist-get det :podcast) :pid) pid))
                    (let ((cp (copy-sequence det)))
                      (plist-put cp :podcast updated)
                      (egaf-set app :podcast-detail cp))))))))
      (if (egaf-xyz-api--mock-p)
          (progn
            (funcall apply-local)
            (egaf-xyz-api-notify
             app (format "%s「%s」" (if next-star "已设为星标常听" "已取消星标")
                         (or (plist-get podcast :title) ""))
             'success 1.8))
        (egaf-xyz-api--rpc
         client (list "subscription-star"
                      (json-encode `((pid . ,pid) (starred . ,(if next-star t :json-false)))))
         (lambda (_data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-xyz-api-notify app err 'danger 2.4)
               (funcall apply-local)
               (egaf-xyz-api-notify
                app (format "%s「%s」" (if next-star "已设为星标常听" "已取消星标")
                            (or (plist-get podcast :title) ""))
                'success 1.8)))))))))

(defun egaf-xyz-api-search (client app query)
  "Search Xiaoyuzhou podcasts and episodes for QUERY (or open pasted URL)."
  (let ((kw (string-trim (or query ""))))
    (unless (string-empty-p kw)
      ;; Direct URL jump: xiaoyuzhoufm.com/episode/<eid> or /podcast/<pid>
      (cond
       ((string-match "xiaoyuzhoufm\\.com/episode/\\([0-9a-fA-F]\\{24\\}\\)" kw)
        (egaf-xyz-api-play-by-id client app (match-string 1 kw)))
       ((string-match "xiaoyuzhoufm\\.com/podcast/\\([0-9a-fA-F]\\{24\\}\\)" kw)
        (egaf-set app :nav 'podcast-detail)
        (egaf-xyz-api-open-podcast client app (match-string 1 kw)))
       (t
        (let ((gen (cl-incf (egaf-xyz-client-search-gen client)))
              (hist (cons kw (delete kw (copy-sequence
                                         (egaf-untracked (egaf-get app :search-history)))))))
          (egaf-batch
            (egaf-set app :search-query kw)
            (egaf-set app :search-history (cl-subseq hist 0 (min 10 (length hist))))
            (egaf-set app :search-loading t)
            (egaf-set app :nav 'search))
          (if (egaf-xyz-api--mock-p)
              (let* ((lkw (downcase kw))
                     (pods (or (cl-remove-if-not
                                (lambda (p)
                                  (or (string-search lkw (downcase (plist-get p :title)))
                                      (string-search lkw (downcase (plist-get p :brief)))))
                                (egaf-xyz-api--mock-podcasts))
                               (egaf-xyz-api--mock-podcasts)))
                     (eps (or (cl-remove-if-not
                               (lambda (e)
                                 (or (string-search lkw (downcase (plist-get e :title)))
                                     (string-search lkw (downcase (plist-get e :podcast-title)))))
                               (egaf-xyz-api--mock-episodes))
                              (egaf-xyz-api--mock-episodes))))
                (egaf-batch
                  (egaf-set app :search-podcasts pods)
                  (egaf-set app :search-episodes eps)
                  (egaf-set app :search-loading nil)))
            (egaf-xyz-api--rpc
             client (list "search" (json-encode `((keyword . ,kw) (limit . 25))))
             (lambda (data err)
               (when (and (egaf-live-p app)
                          (eql gen (egaf-xyz-client-search-gen client)))
                 (egaf-set app :search-loading nil)
                 (if err
                     (egaf-xyz-api-notify app err 'warning 2.4)
                   (egaf-batch
                     (egaf-set app :search-podcasts
                               (delq nil (mapcar #'egaf-xyz-api--norm-podcast
                                                 (plist-get data :podcasts))))
                     (egaf-set app :search-episodes
                               (cl-loop for e in (plist-get data :episodes)
                                        for i from 0
                                        for n = (egaf-xyz-api--norm-episode e i)
                                        when n collect n))))))))))))))

(defun egaf-xyz-api-load-favorites (client app)
  "Load user's favorited episodes list onto APP."
  (unless (egaf-xyz-api--mock-p)
    (egaf-set app :favorites-loading t)
    (egaf-xyz-api--rpc
     client '("favorites")
     (lambda (data err)
       (when (egaf-live-p app)
         (egaf-set app :favorites-loading nil)
         (unless err
           (egaf-batch
             (egaf-set app :favorites
                       (cl-loop for e in (plist-get data :episodes)
                                for i from 0
                                for n = (egaf-xyz-api--norm-episode e i)
                                when n collect n))
             (egaf-set app :favorites-more (plist-get data :loadMoreKey)))))))))

(defun egaf-xyz-api-load-more-favorites (client app)
  "Append next page of favorited episodes onto APP."
  (let ((cursor (egaf-untracked (egaf-get app :favorites-more))))
    (when (and cursor (not (egaf-untracked (egaf-get app :favorites-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :favorites-more nil)
        (egaf-set app :favorites-loading t)
        (egaf-xyz-api--rpc
         client (list "favorites" (json-encode `((loadMoreKey . ,cursor))))
         (lambda (data err)
           (when (egaf-live-p app)
             (egaf-set app :favorites-loading nil)
             (unless err
               (let* ((old (egaf-untracked (egaf-get app :favorites)))
                      (base (length old))
                      (more (cl-loop for e in (plist-get data :episodes)
                                     for i from base
                                     for n = (egaf-xyz-api--norm-episode e i)
                                     when n collect n)))
                 (egaf-batch
                   (egaf-set app :favorites (append old more))
                   (egaf-set app :favorites-more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-load-history (client app)
  "Load user's recently played episodes history onto APP."
  (unless (egaf-xyz-api--mock-p)
    (egaf-set app :history-loading t)
    (egaf-xyz-api--rpc
     client '("history")
     (lambda (data err)
       (when (egaf-live-p app)
         (egaf-set app :history-loading nil)
         (unless err
           (egaf-batch
             (egaf-set app :history
                       (cl-loop for e in (plist-get data :episodes)
                                for i from 0
                                for n = (egaf-xyz-api--norm-episode e i)
                                when n collect n))
             (egaf-set app :history-more (plist-get data :loadMoreKey))
             (egaf-set app :history-loaded t))))))))

(defun egaf-xyz-api-load-more-history (client app)
  "Append next page of listening history episodes onto APP."
  (let ((cursor (egaf-untracked (egaf-get app :history-more))))
    (when (and cursor (not (egaf-untracked (egaf-get app :history-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :history-more nil)
        (egaf-set app :history-loading t)
        (egaf-xyz-api--rpc
         client (list "history" (json-encode `((loadMoreKey . ,cursor))))
         (lambda (data err)
           (when (egaf-live-p app)
             (egaf-set app :history-loading nil)
             (unless err
               (let* ((old (egaf-untracked (egaf-get app :history)))
                      (base (length old))
                      (more (cl-loop for e in (plist-get data :episodes)
                                     for i from base
                                     for n = (egaf-xyz-api--norm-episode e i)
                                     when n collect n)))
                 (egaf-batch
                   (egaf-set app :history (append old more))
                   (egaf-set app :history-more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-toggle-favorite (client app episode)
  "Toggle favorite bookmark status on EPISODE plist."
  (when-let* ((eid (plist-get episode :eid)))
    (let* ((next-fav (not (plist-get episode :favorited)))
           (apply-local
            (lambda ()
              (let ((patch-ep (lambda (e)
                                (if (equal (plist-get e :eid) eid)
                                    (plist-put (copy-sequence e) :favorited next-fav)
                                  e)))
                    (favs (egaf-untracked (egaf-get app :favorites)))
                    (cur (egaf-untracked (egaf-get app :current-episode))))
                (egaf-batch
                  (when (and cur (equal (plist-get cur :eid) eid))
                    (egaf-set app :current-episode (funcall patch-ep cur)))
                  (egaf-set app :queue (mapcar patch-ep (egaf-untracked (egaf-get app :queue))))
                  (egaf-set app :inbox (mapcar patch-ep (egaf-untracked (egaf-get app :inbox))))
                  (egaf-set app :favorites
                            (if next-fav
                                (cons (funcall patch-ep episode)
                                      (cl-remove eid favs
                                                 :key (lambda (x) (plist-get x :eid))
                                                 :test #'equal))
                              (cl-remove eid favs
                                         :key (lambda (x) (plist-get x :eid))
                                         :test #'equal))))))))
      (if (egaf-xyz-api--mock-p)
          (progn
            (funcall apply-local)
            (egaf-xyz-api-notify app (if next-fav "已收藏单集" "已取消收藏") 'success 1.6))
        (egaf-xyz-api--rpc
         client (list "favorite-toggle"
                      (json-encode `((eid . ,eid) (favorited . ,(if next-fav t :json-false)))))
         (lambda (_data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-xyz-api-notify app err 'danger 2.2)
               (funcall apply-local)
               (egaf-xyz-api-notify app (if next-fav "已收藏单集" "已取消收藏") 'success 1.6)))))))))

(defun egaf-xyz-api-create-clap (client app)
  "Mark the current playback timestamp as a high-energy moment (`精彩时间点')."
  (when-let* ((ep (egaf-untracked (egaf-get app :current-episode)))
              (eid (plist-get ep :eid)))
    (let* ((pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
           (dur (max 1 (round (float (or (egaf-untracked (egaf-get app :dur-sec))
                                         (plist-get ep :duration) 1)))))
           (cur-claps (egaf-untracked (egaf-get app :claps)))
           (cur-bins (or (egaf-untracked (egaf-get app :clap-bins))
                         (egaf-xyz-api--bins-from-claps cur-claps dur)))
           (n (max 1 (length cur-bins)))
           (bidx (min (1- n) (max 0 (floor (* (/ (float pos) (float dur)) n)))))
           (next-bins (cl-loop for v in cur-bins
                               for i from 0
                               collect (if (= i bidx) (+ v 12) v))))
      (egaf-batch
        (egaf-set app :claps
                  (sort (cons (list :sec pos :score 20) (copy-sequence cur-claps))
                        (lambda (a b) (< (plist-get a :sec) (plist-get b :sec)))))
        (egaf-set app :clap-bins next-bins))
      (if (egaf-xyz-api--mock-p)
          (egaf-xyz-api-notify
           app (format "已标记精彩时间点 %s" (egaf-xyz-api-format-sec pos)) 'success 1.8)
        (egaf-xyz-api--rpc
         client (list "clap-create"
                      (json-encode `((eid . ,eid) (timestamp . ,pos) (duration . ,dur))))
         (lambda (_data err)
           (when (egaf-live-p app)
             (if err
                 (egaf-xyz-api-notify app err 'warning 2.2)
               (egaf-xyz-api-notify
                app (format "已标记精彩时间点 %s" (egaf-xyz-api-format-sec pos))
                'success 1.8)))))))))

(defun egaf-xyz-api-load-episode-extras (client app episode)
  "Hydrate shownotes, high-energy claps/waveform, and transcript for EPISODE."
  (when-let* ((eid (plist-get episode :eid)))
    (if (egaf-xyz-api--mock-p)
        (egaf-batch
          (egaf-set app :claps (egaf-xyz-api--mock-claps))
          (egaf-set app :clap-bins (egaf-xyz-api--mock-clap-bins))
          (if (plist-get episode :has-transcript)
              (progn
                (egaf-set app :transcript-lines (egaf-xyz-api--mock-transcript))
                (egaf-set app :transcript-status 'available))
            (egaf-set app :transcript-lines nil)
            (egaf-set app :transcript-status 'unavailable)))
      (let ((gen (cl-incf (egaf-xyz-client-transcript-gen client))))
        (egaf-batch
          (egaf-set app :claps nil)
          (egaf-set app :clap-bins nil)
          (egaf-set app :transcript-lines nil)
          (egaf-set app :transcript-status 'loading))
        (egaf-xyz-api--rpc
         client (list "episode-detail" (json-encode `((eid . ,eid))))
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-xyz-client-transcript-gen client)))
             (unless err
               (let* ((full-ep (egaf-xyz-api--norm-episode (plist-get data :episode)))
                      (claps (plist-get data :claps))
                      (raw-bins (plist-get data :clapBins))
                      (bins (if (and (listp raw-bins) (> (length raw-bins) 4))
                                raw-bins
                              (egaf-xyz-api--bins-from-claps
                               claps (or (and full-ep (plist-get full-ep :duration))
                                         (plist-get episode :duration) 1800))))
                      (cur (egaf-untracked (egaf-get app :current-episode))))
                 (egaf-batch
                   (when (and full-ep cur (equal (plist-get cur :eid) eid))
                     (egaf-set app :current-episode full-ep))
                   (egaf-set app :claps claps)
                   (egaf-set app :clap-bins bins))
                 (when (and (egaf-untracked (egaf-get app :player-open))
                            (eq (egaf-untracked (egaf-get app :player-tab)) 'comments))
                   (egaf-xyz-api-load-comments client app (or full-ep episode) nil t))
                 (egaf-xyz-api--rpc
                  client (list "transcript"
                               (json-encode `((eid . ,eid)
                                              (mediaId . ,(or (and full-ep (plist-get full-ep :media-id))
                                                              (plist-get episode :media-id) "")))))
                  (lambda (tr terr)
                    (when (and (egaf-live-p app)
                               (eql gen (egaf-xyz-client-transcript-gen client)))
                      (if (or terr (not (equal (plist-get tr :status) "available")))
                          (egaf-batch
                            (egaf-set app :transcript-lines nil)
                            (egaf-set app :transcript-status 'unavailable))
                        (let ((segs (cl-loop for s in (plist-get tr :segments)
                                             for sec = (float (or (plist-get s :sec) 0.0))
                                             for txt = (plist-get s :text)
                                             when (and (stringp txt) (not (string-empty-p txt)))
                                             collect (cons sec txt))))
                          (egaf-batch
                            (egaf-set app :transcript-lines segs)
                            (egaf-set app :transcript-status
                                      (if segs 'available 'unavailable)))))))))))))))))

(defun egaf-xyz-api-transcribe-episode (client app &optional episode)
  "Run external Whisper transcription fallback on CLIENT/APP for EPISODE."
  (when-let* ((ep (or episode (egaf-untracked (egaf-get app :current-episode))))
              (eid (plist-get ep :eid)))
    (if (egaf-xyz-api--mock-p)
        (progn
          (egaf-batch
            (egaf-set app :transcript-lines (egaf-xyz-api--mock-transcript))
            (egaf-set app :transcript-status 'available))
          (egaf-xyz-api-notify app "已完成单集语音转写并加载时间轴" 'success 2.0))
      (let* ((custom-cmd (and (boundp 'egaf-xyz-transcribe-command)
                              egaf-xyz-transcribe-command))
             (out-dir (make-temp-file "egaf-xyz-asr-" t))
             (cmd (cond
                   ((functionp custom-cmd)
                    (funcall custom-cmd eid out-dir ep))
                   ((and (consp custom-cmd) (stringp (car custom-cmd)))
                    (mapcar (lambda (arg)
                              (replace-regexp-in-string
                               "{out}" out-dir
                               (replace-regexp-in-string "{eid}" eid arg t t)
                               t t))
                            custom-cmd))
                   (t nil))))
        (if (null cmd)
            (progn
              (ignore-errors (delete-directory out-dir t))
              (egaf-xyz-api-notify
               app "该单集无官方文稿；可配置 `egaf-xyz-transcribe-command' 接入 Whisper 转写"
               'warning 3.2))
          (when (egaf-process-live-p (egaf-xyz-client-transcribe-job client))
            (egaf-process-cancel (egaf-xyz-client-transcribe-job client)))
          (egaf-set app :transcript-status 'transcribing)
          (egaf-xyz-api-notify app "已启动后台语音转写，完成后自动加载时间轴文稿…" 'info 2.6)
          (setf (egaf-xyz-client-transcribe-job client)
                (egaf-process-run
                 cmd
                 :timeout 1800.0
                 :output 'string
                 :callback
                 (lambda (res)
                   (setf (egaf-xyz-client-transcribe-job client) nil)
                   (when (egaf-live-p app)
                     (let* ((files (and (file-directory-p out-dir)
                                        (append (directory-files-recursively out-dir "\\.md\\'")
                                                (directory-files-recursively out-dir "\\.srt\\'"))))
                            (segs (and files
                                       (with-temp-buffer
                                         (insert-file-contents (car files))
                                         (egaf-xyz-api-parse-srt-or-md (buffer-string))))))
                       (ignore-errors (delete-directory out-dir t))
                       (if (and (eq (plist-get res :status) 'exit)
                                (= (or (plist-get res :exit) -1) 0)
                                segs)
                           (progn
                             (egaf-batch
                               (egaf-set app :transcript-lines segs)
                               (egaf-set app :transcript-status 'available))
                             (egaf-xyz-api-notify app "转写完成，已加载可点击时间轴文稿" 'success 2.4))
                         (egaf-set app :transcript-status 'unavailable)
                         (egaf-xyz-api-notify app "后台语音转写未生成有效文稿" 'warning 2.6))))))))))))

(defun egaf-xyz-api-load-comments (client app episode &optional order inline-p)
  "Load comments for EPISODE with ORDER (opening Episode Player unless INLINE-P)."
  (when-let* ((eid (plist-get episode :eid)))
    (let ((eff-order (or order "HOT"))
          (gen (cl-incf (egaf-xyz-client-comments-gen client))))
      (egaf-batch
        (unless inline-p
          (egaf-set app :player-open t)
          (egaf-set app :player-tab 'comments)
          (egaf-set app :queue-open nil))
        (egaf-set app :comments-episode episode)
        (egaf-set app :comments-order eff-order)
        (egaf-set app :comments-loading t))
      (if (egaf-xyz-api--mock-p)
          (let ((cms (egaf-xyz-api--mock-comments)))
            (egaf-batch
              (egaf-set app :comments-list (if (equal eff-order "TIME") (reverse cms) cms))
              (egaf-set app :comments-total (length cms))
              (egaf-set app :comments-more nil)
              (egaf-set app :comments-loading nil)))
        (egaf-xyz-api--rpc
         client (list "comments" (json-encode `((eid . ,eid) (order . ,eff-order))))
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-xyz-client-comments-gen client)))
             (egaf-set app :comments-loading nil)
             (if err
                 (egaf-xyz-api-notify app err 'warning 2.4)
               (let ((cms (delq nil (mapcar #'egaf-xyz-api--norm-comment
                                            (plist-get data :comments)))))
                 (egaf-batch
                   (egaf-set app :comments-list cms)
                   (egaf-set app :comments-total (or (plist-get data :totalCount) (length cms)))
                   (egaf-set app :comments-more (plist-get data :loadMoreKey))))))))))))

(defun egaf-xyz-api-load-more-comments (client app)
  "Append next page of primary comments onto APP."
  (let* ((ep (or (egaf-untracked (egaf-get app :comments-episode))
                 (egaf-untracked (egaf-get app :current-episode))))
         (eid (and ep (plist-get ep :eid)))
         (order (or (egaf-untracked (egaf-get app :comments-order)) "HOT"))
         (cursor (egaf-untracked (egaf-get app :comments-more))))
    (when (and eid cursor (not (egaf-untracked (egaf-get app :comments-loading))))
      (if (egaf-xyz-api--mock-p)
          (egaf-set app :comments-more nil)
        (let ((gen (egaf-xyz-client-comments-gen client)))
          (egaf-set app :comments-loading t)
          (egaf-xyz-api--rpc
           client (list "comments"
                        (json-encode `((eid . ,eid)
                                       (order . ,order)
                                       (loadMoreKey . ,cursor))))
           (lambda (data err)
             (when (and (egaf-live-p app)
                        (eql gen (egaf-xyz-client-comments-gen client)))
               (egaf-set app :comments-loading nil)
               (unless err
                 (let ((old (egaf-untracked (egaf-get app :comments-list)))
                       (more (delq nil (mapcar #'egaf-xyz-api--norm-comment
                                               (plist-get data :comments)))))
                   (egaf-batch
                     (egaf-set app :comments-list (append old more))
                     (egaf-set app :comments-more (plist-get data :loadMoreKey)))))))))))))

(defun egaf-xyz-api-load-comment-thread (client app comment)
  "Expand full nested reply thread for primary COMMENT plist."
  (when-let* ((cid (plist-get comment :id)))
    (unless (egaf-xyz-api--mock-p)
      (egaf-xyz-api--rpc
       client (list "comment-thread" (json-encode `((commentId . ,cid))))
       (lambda (data err)
         (when (and (egaf-live-p app) (null err))
           (let ((replies (delq nil (mapcar #'egaf-xyz-api--norm-comment
                                            (plist-get data :replies)))))
             (when replies
               (egaf-set
                app :comments-list
                (mapcar (lambda (c)
                          (if (equal (plist-get c :id) cid)
                              (plist-put (copy-sequence c) :replies replies)
                            c))
                        (egaf-untracked (egaf-get app :comments-list))))))))))))

(defun egaf-xyz-api-insert-comment-timestamp (app)
  "Insert active playback `[MM:SS]' timestamp into APP's `:comment-draft'."
  (let* ((pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
         (ts (egaf-xyz-api-format-sec pos))
         (cur (string-trim (or (egaf-untracked (egaf-get app :comment-draft)) "")))
         (next (if (string-empty-p cur)
                   (concat ts " ")
                 (concat cur " " ts " "))))
    (egaf-set app :comment-draft next)
    (egaf-focus app 'xyz-comment-ed)))

(defun egaf-xyz-api-submit-comment (client app)
  "Post `:comment-draft' onto active episode on CLIENT and APP."
  (let* ((ep (or (egaf-untracked (egaf-get app :comments-episode))
                 (egaf-untracked (egaf-get app :current-episode))))
         (eid (and ep (plist-get ep :eid)))
         (text (string-trim (or (egaf-untracked (egaf-get app :comment-draft)) "")))
         (reply (egaf-untracked (egaf-get app :comment-reply-target))))
    (cond
     ((null eid) (egaf-xyz-api-notify app "当前没有选中的单集" 'warning 1.8))
     ((string-empty-p text) (egaf-xyz-api-notify app "请输入评论内容" 'warning 1.8))
     ((egaf-xyz-api--mock-p)
      (let ((new-c (list :id (format "c-%d" (random 99999))
                         :author "Geekinney" :avatar "" :ip-loc "本地"
                         :created-at "刚刚" :like-count 0 :liked nil
                         :reply-count 0 :pinned nil :badges nil :replies nil
                         :text (if reply
                                   (format "回复 @%s：%s" (plist-get reply :author) text)
                                 text))))
        (egaf-batch
          (egaf-set app :comments-list (cons new-c (egaf-untracked (egaf-get app :comments-list))))
          (egaf-set app :comments-total (1+ (or (egaf-untracked (egaf-get app :comments-total)) 0)))
          (egaf-set app :comment-draft "")
          (egaf-set app :comment-reply-target nil))
        (egaf-xyz-api-notify app "评论已发布" 'success 1.8)))
     (t
      (egaf-xyz-api--rpc
       client (list "comment-create"
                    (json-encode `((eid . ,eid)
                                   (text . ,text)
                                   (replyToCommentId . ,(or (and reply (plist-get reply :id)) "")))))
       (lambda (data err)
         (when (egaf-live-p app)
           (if err
               (egaf-xyz-api-notify app err 'danger 2.4)
             (let ((c (egaf-xyz-api--norm-comment (plist-get data :comment))))
               (egaf-batch
                 (when c
                   (egaf-set app :comments-list
                             (cons c (egaf-untracked (egaf-get app :comments-list)))))
                 (egaf-set app :comments-total
                           (1+ (or (egaf-untracked (egaf-get app :comments-total)) 0)))
                 (egaf-set app :comment-draft "")
                 (egaf-set app :comment-reply-target nil))
               (egaf-xyz-api-notify app (or (plist-get data :toast) "评论已发布")
                                    'success 1.8))))))))))

(defun egaf-xyz-api-toggle-comment-like (client app comment)
  "Toggle like on COMMENT plist in the comments drawer."
  (when-let* ((cid (plist-get comment :id)))
    (let* ((next-liked (not (plist-get comment :liked)))
           (patch-list
            (lambda ()
              (egaf-set
               app :comments-list
               (mapcar (lambda (c)
                         (if (equal (plist-get c :id) cid)
                             (let ((cp (copy-sequence c)))
                               (plist-put cp :liked next-liked)
                               (plist-put cp :like-count
                                          (max 0 (+ (or (plist-get c :like-count) 0)
                                                    (if next-liked 1 -1))))
                               cp)
                           c))
                       (egaf-untracked (egaf-get app :comments-list)))))))
      (funcall patch-list)
      (unless (egaf-xyz-api--mock-p)
        (egaf-xyz-api--rpc
         client (list "comment-like"
                      (json-encode `((id . ,cid) (liked . ,(if next-liked t :json-false)))))
         #'ignore)))))

;;;; Downloads Management

(defun egaf-xyz-api-download-episode (client app episode)
  "Download EPISODE to local `egaf-xyz-download-dir' asynchronously."
  (when-let* ((eid (plist-get episode :eid)))
    (if (egaf-xyz-api--mock-p)
        (let* ((mock-file (expand-file-name (format "%s.m4a" eid) temporary-file-directory))
               (dl-ep (plist-put (copy-sequence episode) :local-file mock-file))
               (dls (egaf-untracked (egaf-get app :downloads))))
          (egaf-set app :downloads
                    (cons dl-ep (cl-remove eid dls
                                           :key (lambda (e) (plist-get e :eid))
                                           :test #'equal)))
          (egaf-xyz-api-notify app (format "已缓存单集「%s」" (plist-get episode :title)) 'success 2.0))
      (egaf-set app :downloading-eid eid)
      (egaf-xyz-api-notify app (format "开始后台下载「%s」…" (plist-get episode :title)) 'info 2.2)
      (egaf-xyz-api--rpc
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
         (when (egaf-live-p app)
           (egaf-set app :downloading-eid nil)
           (if err
               (egaf-xyz-api-notify app (format "下载失败：%s" err) 'danger 2.8)
             (let* ((file (plist-get data :file))
                    (dl-ep (plist-put (copy-sequence episode) :local-file file))
                    (dls (egaf-untracked (egaf-get app :downloads))))
               (egaf-set app :downloads
                         (cons dl-ep (cl-remove eid dls
                                                :key (lambda (e) (plist-get e :eid))
                                                :test #'equal)))
               (egaf-xyz-api-notify app (format "单集已离线缓存至 %s" (file-name-nondirectory file))
                                    'success 2.4)))))
       1200.0))))

(defun egaf-xyz-api-delete-download (client app episode)
  "Remove local downloaded audio file for EPISODE."
  (when-let* ((eid (plist-get episode :eid)))
    (egaf-set app :downloads
              (cl-remove eid (egaf-untracked (egaf-get app :downloads))
                         :key (lambda (e) (plist-get e :eid))
                         :test #'equal))
    (unless (egaf-xyz-api--mock-p)
      (egaf-xyz-api--rpc client (list "delete-download" eid) #'ignore))
    (egaf-xyz-api-notify app "已移除本地缓存音频" 'info 1.8)))

;;;; Podcast Playback, Cloud Queue Sync, Progress Sync & Smooth Clock

(defun egaf-xyz-api--sync-cloud-queue (client app)
  "Push active queue episode IDs to Xiaoyuzhou cloud `/v1/playlist/patch'."
  (egaf-xyz-api-save-local-queue app)
  (when (and (not (egaf-xyz-api--mock-p))
             (egaf-untracked (egaf-get app :logged-in)))
    (let ((eids (delq nil (mapcar (lambda (e) (plist-get e :eid))
                                  (egaf-untracked (egaf-get app :queue))))))
      (egaf-xyz-api--rpc
       client (list "queue-sync" (json-encode `((eids . ,(vconcat eids)))))
       #'ignore))))

(defun egaf-xyz-api--record-progress (client app &optional force)
  "Sync current playback position to episode state and cloud (or FORCE)."
  (when (and (egaf-xyz-client-p client) app (egaf-live-p app))
    (when-let* ((ep (egaf-untracked (egaf-get app :current-episode)))
                (eid (plist-get ep :eid))
                (pid (plist-get ep :pid)))
      (let* ((pos (max 0 (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))))
             (now (float-time))
             (due (or force (>= (- now (egaf-xyz-client-last-progress-sync-time client)) 60.0))))
        (when (> pos 2)
          ;; Keep in-memory `:progress-sec' fresh across `:current-episode' and `:queue'
          (let ((upd-cur (plist-put (copy-sequence ep) :progress-sec pos)))
            (egaf-untracked
              (egaf-set app :current-episode upd-cur)
              (egaf-set app :queue
                        (mapcar (lambda (x)
                                  (if (equal (plist-get x :eid) eid)
                                      (plist-put (copy-sequence x) :progress-sec pos)
                                    x))
                                (egaf-get app :queue)))))
          (when due
            (setf (egaf-xyz-client-last-progress-sync-time client) now)
            (egaf-xyz-api-save-local-queue app)
            (when (and (not (egaf-xyz-api--mock-p))
                       (not (string-empty-p pid))
                       (egaf-untracked (egaf-get app :logged-in)))
              (egaf-xyz-api--rpc
               client (list "progress-update"
                            (json-encode `((eid . ,eid) (pid . ,pid) (progress . ,pos))))
               #'ignore))))))))

(defun egaf-xyz-api--sync-clock (client app playing-p pos-sec)
  "Maintain smooth 0.5s local clock interpolation while PLAYING-P is non-nil."
  (when (egaf-xyz-client-p client)
    (setf (egaf-xyz-client-clock-anchor-time client) (float-time)
          (egaf-xyz-client-clock-anchor-pos client) (float (or pos-sec 0.0)))
    (if (and playing-p (not (egaf-xyz-api--mock-p)))
        (unless (timerp (egaf-xyz-client-clock-timer client))
          (setf (egaf-xyz-client-clock-timer client)
                (run-at-time
                 0.5 0.5
                 (lambda ()
                   (if (and (egaf-live-p app)
                            (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
                       (let* ((spd (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
                              (dur (float (or (egaf-untracked (egaf-get app :dur-sec)) 0.0)))
                              (dt (* spd (- (float-time)
                                            (egaf-xyz-client-clock-anchor-time client))))
                              (est (+ (egaf-xyz-client-clock-anchor-pos client) (max 0.0 dt)))
                              (clamped (if (> dur 0.0) (min dur est) est)))
                         (egaf-set app :pos-sec clamped)
                         (egaf-xyz-api--record-progress client app nil)
                         (egaf-xyz-api--fire-hooks client app))
                     (when (timerp (egaf-xyz-client-clock-timer client))
                       (ignore-errors (cancel-timer (egaf-xyz-client-clock-timer client)))
                       (setf (egaf-xyz-client-clock-timer client) nil)))))))
      (when (timerp (egaf-xyz-client-clock-timer client))
        (ignore-errors (cancel-timer (egaf-xyz-client-clock-timer client)))
        (setf (egaf-xyz-client-clock-timer client) nil)))))

(defun egaf-xyz-api-play-episode (client app episode &optional queue-list start-sec)
  "Play EPISODE on CLIENT/APP with optional QUEUE-LIST and START-SEC."
  (when (and episode (plist-get episode :eid))
    ;; Flush progress of previously playing episode before switching
    (egaf-xyz-api--record-progress client app t)
    (let* ((eid (plist-get episode :eid))
           (cur-q (or queue-list (egaf-untracked (egaf-get app :queue))))
           (in-q (cl-find eid cur-q :key (lambda (e) (plist-get e :eid)) :test #'equal))
           (next-q (if in-q
                       (copy-sequence cur-q)
                     (cons episode (copy-sequence cur-q))))
           (indexed-q (cl-loop for e in next-q
                               for i from 0
                               collect (plist-put (copy-sequence e) :idx i)))
           (resume (float (or start-sec
                              (let ((saved (or (plist-get episode :progress-sec) 0))
                                    (dur (or (plist-get episode :duration) 0)))
                                (if (and (> saved 3) (or (<= dur 0) (< saved (- dur 10))))
                                    saved
                                  0)))))
           (dur (float (max 1 (or (plist-get episode :duration) 1))))
           (spd (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
           (vol (float (or (egaf-untracked (egaf-get app :volume)) 75.0)))
           (gen (cl-incf (egaf-xyz-client-ctrl-gen client))))
      (setf (egaf-xyz-client-poll-hold-until client) (+ (float-time) 2.5))
      (egaf-batch
        (egaf-set app :queue indexed-q)
        (egaf-set app :current-episode episode)
        (egaf-set app :selected-eid eid)
        (egaf-set app :play-state 'playing)
        (egaf-set app :pos-sec resume)
        (egaf-set app :dur-sec dur))
      (egaf-xyz-api--sync-clock client app t resume)
      (egaf-xyz-api--sync-cloud-queue client app)
      (egaf-xyz-api-load-episode-extras client app episode)
      (egaf-xyz-api--fire-hooks client app)
      (unless (egaf-xyz-api--mock-p)
        (egaf-xyz-api--rpc
         client (list "play-episode"
                      (json-encode `((eid . ,eid)
                                     (pid . ,(or (plist-get episode :pid) ""))
                                     (audioUrl . ,(or (plist-get episode :audio-url) ""))
                                     (startSec . ,resume)
                                     (speed . ,spd)
                                     (volume . ,vol))))
         (lambda (_res err)
           (when (and (egaf-live-p app)
                      (eql gen (egaf-xyz-client-ctrl-gen client))
                      err)
             (egaf-set app :play-state 'paused)
             (egaf-xyz-api--sync-clock client app nil resume)
             (egaf-xyz-api-notify app (format "播放失败：%s" err) 'danger 3.0))))))))

(defun egaf-xyz-api-play-by-id (client app eid-or-url &optional start-sec)
  "Fetch episode EID-OR-URL (works even as guest!) and play immediately."
  (if (egaf-xyz-api--mock-p)
      (let* ((eps (egaf-xyz-api--mock-episodes))
             (hit (or (cl-find eid-or-url eps
                               :key (lambda (e) (plist-get e :eid))
                               :test (lambda (q id) (string-search id q)))
                      (car eps))))
        (egaf-xyz-api-play-episode client app hit nil start-sec))
    (egaf-xyz-api--rpc
     client (list "episode-detail" (json-encode `((eid . ,eid-or-url))))
     (lambda (data err)
       (when (egaf-live-p app)
         (if err
             (egaf-xyz-api-notify app err 'danger 2.6)
           (when-let* ((ep (egaf-xyz-api--norm-episode (plist-get data :episode))))
             (egaf-xyz-api-play-episode client app ep nil start-sec))))))))

(defun egaf-xyz-api-enqueue (client app episode &optional play-next-p)
  "Add EPISODE to APP queue (right after current when PLAY-NEXT-P)."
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
        (egaf-set app :current-episode episode))
      (egaf-xyz-api--sync-cloud-queue client app)
      (egaf-xyz-api-notify
       app (format "已加入待播队列：%s" (plist-get episode :title)) 'success 1.6))))

(defun egaf-xyz-api-queue-remove (client app eid)
  "Remove episode EID from play queue and sync to cloud."
  (let* ((next-q (cl-loop for e in (egaf-untracked (egaf-get app :queue))
                          unless (equal (plist-get e :eid) eid)
                          collect e))
         (indexed (cl-loop for e in next-q
                           for i from 0
                           collect (plist-put (copy-sequence e) :idx i))))
    (egaf-set app :queue indexed)
    (egaf-xyz-api--sync-cloud-queue client app)))

(defun egaf-xyz-api-queue-reconcile (client app items)
  "Reconcile `egaf-dom' edited ITEMS spec list onto APP's `:queue'."
  (let ((out nil)
        (idx 0))
    (dolist (spec items)
      (pcase (plist-get spec :kind)
        ((or :existing :inserted-object)
         (when-let* ((obj (plist-get spec :object))
                     (norm (egaf-xyz-api--norm-episode obj idx)))
           (push norm out)
           (setq idx (1+ idx))))))
    (let ((final (nreverse out)))
      (egaf-set app :queue final)
      (egaf-xyz-api--sync-cloud-queue client app)
      (egaf-xyz-api-notify app (format "已同步待播队列（%d 集）" (length final)) 'success 1.6))))

(defun egaf-xyz-api-toggle-play (client app)
  "Toggle play/pause on APP, starting `:current-episode' if `mpv' was idle."
  (let* ((st (egaf-untracked (egaf-get app :play-state)))
         (cur (or (egaf-untracked (egaf-get app :current-episode))
                  (car (egaf-untracked (egaf-get app :queue)))
                  (car (egaf-untracked (egaf-get app :inbox))))))
    (cond
     ((null cur)
      (egaf-xyz-api-notify app "当前没有可播放的单集" 'warning 1.8))
     ((eq st 'idle)
      (egaf-xyz-api-play-episode client app cur))
     (t
      (let ((next-playing (not (eq st 'playing)))
            (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
        (cl-incf (egaf-xyz-client-ctrl-gen client))
        (setf (egaf-xyz-client-poll-hold-until client) (+ (float-time) 1.5))
        (egaf-set app :play-state (if next-playing 'playing 'paused))
        (egaf-xyz-api--sync-clock client app next-playing pos)
        (unless next-playing
          (egaf-xyz-api--record-progress client app t))
        (egaf-xyz-api--fire-hooks client app)
        (unless (egaf-xyz-api--mock-p)
          (egaf-xyz-api--rpc
           client (list "player-cmd" (if next-playing "play" "pause"))
           (lambda (res _err)
             (when (and (egaf-live-p app) (plist-get res :inactive) next-playing)
               (egaf-xyz-api-play-episode client app cur nil pos))))))))))

(defun egaf-xyz-api-seek (client app target-sec)
  "Seek active episode to absolute TARGET-SEC seconds."
  (let* ((dur (float (max 1.0 (or (egaf-untracked (egaf-get app :dur-sec)) 1.0))))
         (clamped (min dur (max 0.0 (float target-sec))))
         (playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing)))
    (cl-incf (egaf-xyz-client-ctrl-gen client))
    (setf (egaf-xyz-client-poll-hold-until client) (+ (float-time) 1.5))
    (egaf-set app :pos-sec clamped)
    (egaf-xyz-api--sync-clock client app playing clamped)
    (egaf-xyz-api--record-progress client app t)
    (egaf-xyz-api--fire-hooks client app)
    (unless (egaf-xyz-api--mock-p)
      (egaf-xyz-api--rpc client (list "player-cmd" "seek" (number-to-string clamped)) #'ignore))))

(defun egaf-xyz-api-seek-relative (client app delta-sec)
  "Seek active episode by relative DELTA-SEC seconds (e.g. `-15' / `+30')."
  (let ((cur (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
    (egaf-xyz-api-seek client app (+ cur (float delta-sec)))))

(defun egaf-xyz-api-step (client app delta)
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
        (egaf-xyz-api-play-episode client app next-ep)))))

(defun egaf-xyz-api-set-speed (client app speed)
  "Set podcast playback speed multiplier SPEED (`0.5..3.0')."
  (let* ((sp (min 3.0 (max 0.5 (float speed))))
         (playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
         (pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
    (egaf-set app :playback-speed sp)
    (egaf-xyz-api--sync-clock client app playing pos)
    (egaf-xyz-api-save-local-queue app)
    (unless (egaf-xyz-api--mock-p)
      (egaf-xyz-api--rpc client (list "player-cmd" "speed" (number-to-string sp)) #'ignore))
    (egaf-xyz-api-notify app (format "播放倍速 %.2gx" sp) 'info 1.4)))

(defun egaf-xyz-api-cycle-speed (client app)
  "Cycle podcast playback speed across `1.0x..2.0x' on CLIENT and APP."
  (let* ((cur (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
         (steps '(1.0 1.25 1.5 1.75 2.0 0.8))
         (pos (cl-position-if (lambda (s) (< (abs (- s cur)) 0.04)) steps))
         (next (nth (mod (1+ (or pos 0)) (length steps)) steps)))
    (egaf-xyz-api-set-speed client app next)))

(defun egaf-xyz-api-set-volume (client app percent)
  "Set podcast playback volume to PERCENT (`0..100')."
  (let ((vol (min 100.0 (max 0.0 (float percent)))))
    (egaf-set app :volume vol)
    (egaf-xyz-api-save-local-queue app)
    (unless (egaf-xyz-api--mock-p)
      (egaf-xyz-api--rpc client (list "player-cmd" "volume" (number-to-string vol)) #'ignore))))

(defun egaf-xyz-api-adjust-volume (client app delta)
  "Adjust playback volume by DELTA percent."
  (let ((cur (float (or (egaf-untracked (egaf-get app :volume)) 75.0))))
    (egaf-xyz-api-set-volume client app (+ cur (float delta)))))

(defun egaf-xyz-api-set-sleep (client app mode)
  "Configure sleep timer MODE (`nil', `'after-episode', or minutes integer)."
  (when (timerp (egaf-xyz-client-sleep-timer client))
    (ignore-errors (cancel-timer (egaf-xyz-client-sleep-timer client)))
    (setf (egaf-xyz-client-sleep-timer client) nil))
  (setf (egaf-xyz-client-sleep-episode-id client) nil)
  (egaf-set app :sleep-mode mode)
  (cond
   ((null mode)
    (egaf-xyz-api-notify app "已关闭睡眠定时" 'info 1.6))
   ((eq mode 'after-episode)
    (when-let* ((ep (egaf-untracked (egaf-get app :current-episode))))
      (setf (egaf-xyz-client-sleep-episode-id client) (plist-get ep :eid)))
    (egaf-xyz-api-notify app "将在本集播完后自动暂停" 'info 2.0))
   ((and (numberp mode) (> mode 0))
    (setf (egaf-xyz-client-sleep-timer client)
          (run-at-time
           (* 60.0 (float mode)) nil
           (lambda ()
             (setf (egaf-xyz-client-sleep-timer client) nil)
             (when (egaf-live-p app)
               (egaf-set app :sleep-mode nil)
               (when (eq (egaf-untracked (egaf-get app :play-state)) 'playing)
                 (egaf-xyz-api-toggle-play client app))
               (egaf-xyz-api-notify app "睡眠定时已到，已暂停播放" 'info 2.6)))))
    (egaf-xyz-api-notify app (format "睡眠定时：%d 分钟后自动暂停" mode) 'info 2.0))))

(defun egaf-xyz-api-poll-status (client app done)
  "Poll live `mpv' playback status asynchronously and advance queue on EOF."
  (if (or (egaf-xyz-api--mock-p)
          (< (float-time) (egaf-xyz-client-poll-hold-until client))
          (egaf-xyz-client-status-polling client))
      (funcall done nil)
    (let ((gen (egaf-xyz-client-ctrl-gen client)))
      (setf (egaf-xyz-client-status-polling client) t)
      (egaf-xyz-api--rpc
       client '("player-status")
       (lambda (res _err)
         (setf (egaf-xyz-client-status-polling client) nil)
         (when (and (egaf-live-p app)
                    (eql gen (egaf-xyz-client-ctrl-gen client))
                    (< (egaf-xyz-client-poll-hold-until client) (float-time)))
           (if (not (plist-get res :active))
               (when (eq (egaf-untracked (egaf-get app :play-state)) 'playing)
                 (egaf-set app :play-state 'idle)
                 (egaf-xyz-api--sync-clock client app nil 0.0))
             (let* ((idle (plist-get res :idle))
                    (eof (plist-get res :eof))
                    (paused (plist-get res :paused))
                    (pos (float (or (plist-get res :pos) 0.0)))
                    (dur (float (or (plist-get res :duration) 0.0)))
                    (was-playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing)))
               (cond
                ((and was-playing (or eof idle))
                 ;; Episode finished!
                 (let ((cur (egaf-untracked (egaf-get app :current-episode))))
                   (if (and cur (equal (plist-get cur :eid)
                                       (egaf-xyz-client-sleep-episode-id client)))
                       (progn
                         (setf (egaf-xyz-client-sleep-episode-id client) nil)
                         (egaf-batch
                           (egaf-set app :sleep-mode nil)
                           (egaf-set app :play-state 'paused))
                         (egaf-xyz-api--sync-clock client app nil pos))
                     (egaf-xyz-api-step client app 1))))
                ((not idle)
                 (let ((st (if paused 'paused 'playing)))
                   (egaf-batch
                     (egaf-set app :play-state st)
                     (when (> pos 0.0) (egaf-set app :pos-sec pos))
                     (when (> dur 0.0) (egaf-set app :dur-sec dur)))
                   (egaf-xyz-api--sync-clock client app (not paused) pos)
                   (egaf-xyz-api--fire-hooks client app)))))))
         (funcall done nil))
       3.0))))

(defun egaf-xyz-api-quit-mpv (client)
  "Flush progress and shut down background `mpv' daemon."
  (unless (egaf-xyz-api--mock-p)
    (when-let* ((node-bin (egaf-xyz-api--node-executable))
                (wpath (egaf-xyz-api--worker-path)))
      (egaf-process-run
       (list node-bin wpath
             "--quit-mpv"
             "--state-dir" (egaf-xyz-api--local-dir)
             "--mpv-sock" (egaf-xyz-api--mpv-sock-path))
       :timeout 3.0
       :callback #'ignore)))
  (egaf-xyz-api-cancel-all client))

(provide 'egaf-xyz-api)
;;; egaf-xyz-api.el ends here
