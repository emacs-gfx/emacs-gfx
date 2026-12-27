;;; egaf-ncm-api.el --- Async NetEase Cloud Music bridge for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;;; Commentary:
;; Non-blocking data, lyrics, and mpv playback bridge for `egaf-ncm'.
;; Communicates with the built-in zero-dependency `scripts/netease-worker.mjs'
;; Keep-Alive NDJSON worker and direct `mpv' IPC so Emacs never blocks the UI
;; thread and requires zero external CLI skills.
;; In headless `'mock' test runs, returns deterministic fixtures with zero
;; network or subprocess I/O.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egaf)

(defvar egaf-ncm-state-dir)
(defvar egaf-ncm-download-dir)
(defvar egaf-ncm-node-program)
(defvar egaf-ncm-mpv-program)

(defvar egaf-ncm-state-change-hook nil
  "Hook run with `(APP)' when track, play state, or active lyric changes.")

(defvar egaf-ncm-track-change-hook nil
  "Hook run with `(SONG-PLIST)' whenever the active NetEase track changes.")

(defvar egaf-ncm-api--queue-cache nil
  "Cached local `queue.json' as `(PATH MTIME . SONGS)' to avoid disk re-parses.")

(defvar egaf-ncm-api--cookie-cache nil
  "Cached local `config.json' cookie as `(PATH MTIME . COOKIE)' to avoid re-reads.")

(defvar egaf-ncm-api--dl-dir-cache nil
  "Cached local `config.json' download dir as `(PATH MTIME DEFAULT . DIR)'.")

(defvar egaf-ncm-api--mpv-bin-cache nil
  "Cached resolved `mpv' binary as `(PROG . PATH)' to avoid per-RPC PATH scans.")

(defvar egaf-ncm-api--mpv-active nil
  "Non-nil after this Emacs session started or connected to an `egaf-ncm' `mpv'.")

(cl-defstruct (egaf-ncm-client (:constructor egaf-ncm-client-create))
  jobs            ; list of active `egaf-process' handles
  worker-proc     ; persistent Keep-Alive `netease-worker.mjs' subprocess
  worker-stderr   ; dedicated stderr pipe process preventing NDJSON corruption
  worker-buf      ; private buffer accumulating NDJSON stdout lines
  (worker-seq 0)  ; monotonic integer RPC id for `worker-proc'
  (worker-pending (make-hash-table :test #'eql)) ; id -> (CB . TIMER)
  (response-cache (make-hash-table :test #'equal)) ; key -> (EXPIRES . DATA)
  (cache-epoch 0) ; monotonic epoch preventing stale reads poisoning cache
  (inflight-map (make-hash-table :test #'equal)) ; key -> list of callbacks
  status-job      ; in-flight periodic status job (legacy fallback)
  mpv-poll-proc   ; active async `mpv.sock' status query socket
  mpv-poll-timer  ; safety timeout timer for `mpv-poll-proc'
  win-polling     ; in-flight Windows `player-status' RPC guard
  (ctrl-gen 0)    ; monotonic generation counter invalidating stale status polls
  (detail-gen 0)  ; monotonic generation counter for `:detail' / artist loads
  (search-gen 0)  ; monotonic generation counter for search & pagination
  (comments-gen 0) ; monotonic generation counter for comments drawer loads
  (lyric-gen 0)   ; monotonic generation counter for lyric fetches
  (qr-gen 0)      ; monotonic generation counter for QR login sessions
  qr-last-png     ; most recent temporary QR PNG path for cleanup
  (poll-hold-until 0.0) ; float-time until which optimistic state suppresses poll
  clock-timer     ; lightweight local progress ticker while playing
  (clock-interval 0.5)
  (clock-anchor-time 0.0)
  (clock-anchor-pos 0.0)
  (last-poll-pos 0.0) ; last observed mpv pos for single-repeat wrap detection
  last-hook-sig   ; `(STATE SONG-ID LYRIC-IDX)' dedupe key for Emacs hooks
  last-track-id   ; last song ID delivered to `egaf-ncm-track-change-hook'
  (ambient-cache (make-hash-table :test #'equal)) ; local cover path -> gradient
  qr-job          ; active QR polling subprocess
  qr-timer        ; timer scheduling next single-shot `qr-check' poll
  sms-timer       ; 1s countdown timer for SMS resend cooldown
  suggest-timer   ; debounce timer for search autocomplete suggestions
  blur-timer      ; tiny deferred timer closing search popover on blur
  sleep-timer     ; one-shot sleep countdown timer
  sleep-track-id  ; track ID armed for `'after-track' sleep stop
  fm-fetching     ; guard preventing duplicate FM auto-refill requests
  fm-active       ; non-nil when active queue originated from Private FM
  download-busy   ; guard preventing overlapping batch downloads
  last-lyric-id)

(defun egaf-ncm-api-notify (app msg &optional variant duration)
  "Show a non-blocking top-center toast MSG on APP clear of the bottom bar."
  (egaf-ui-notify app msg
               :variant (or variant 'info)
               :duration (or duration 2.2)
               :placement 'top-center))

(defun egaf-ncm-api-download-dir ()
  "Return configured local lossless download directory (mtime-cached)."
  (let* ((path (expand-file-name "config.json" (egaf-ncm-api--local-dir)))
         (attrs (and (file-readable-p path) (file-attributes path)))
         (mtime (and attrs (file-attribute-modification-time attrs)))
         (fallback (or (and (boundp 'egaf-ncm-download-dir)
                            (stringp egaf-ncm-download-dir)
                            (not (string-empty-p egaf-ncm-download-dir))
                            egaf-ncm-download-dir)
                       "~/Music/网易云音乐")))
    (if (and egaf-ncm-api--dl-dir-cache
             (equal (nth 0 egaf-ncm-api--dl-dir-cache) path)
             (equal (nth 1 egaf-ncm-api--dl-dir-cache) mtime)
             (equal (nth 2 egaf-ncm-api--dl-dir-cache) fallback))
        (nth 3 egaf-ncm-api--dl-dir-cache)
      (let* ((cfg (and attrs (egaf-ncm-api--read-json-file path)))
             (dir (and cfg (plist-get cfg :download_dir)))
             (resolved (expand-file-name
                        (if (and (stringp dir) (not (string-empty-p dir)))
                            dir
                          fallback))))
        (when (or (null attrs) cfg)
          (setq egaf-ncm-api--dl-dir-cache (list path mtime fallback resolved)))
        resolved))))

(defun egaf-ncm-api-read-quality ()
  "Read configured playback quality from local `egaf-ncm' config."
  (let* ((cfg (egaf-ncm-api--read-json-file
               (expand-file-name "config.json" (egaf-ncm-api--local-dir))))
         (q (plist-get cfg :quality)))
    (if (and (stringp q) (not (string-empty-p q))) q "lossless")))

;;;; Paths, Executables, Formatting & URL Helpers

(defun egaf-ncm-api--local-dir ()
  "Return expanded local state directory (`egaf-ncm-state-dir')."
  (expand-file-name
   (or (and (boundp 'egaf-ncm-state-dir)
            (stringp egaf-ncm-state-dir)
            (not (string-empty-p egaf-ncm-state-dir))
            egaf-ncm-state-dir)
       (locate-user-emacs-file "egaf-ncm"))))

(defconst egaf-ncm-api--package-root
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
  "Load-time package root directory for `egaf-ncm'.")

(defun egaf-ncm-api--mpv-sock-path ()
  "Return IPC socket or named-pipe path shared between Emacs and `mpv'."
  (if (eq system-type 'windows-nt)
      (format "\\\\.\\pipe\\egaf-ncm-mpv-%s"
              (replace-regexp-in-string
               "[^a-zA-Z0-9_-]" "_" (or (user-login-name) "user")))
    (let ((cand (expand-file-name "mpv.sock" (egaf-ncm-api--local-dir))))
      (if (< (string-bytes cand) 96)
          cand
        (let ((short-dir (expand-file-name
                          (format "egaf-ncm-%d" (user-uid))
                          temporary-file-directory)))
          (make-directory short-dir t)
          (set-file-modes short-dir #o700)
          (expand-file-name "mpv.sock" short-dir))))))

(defun egaf-ncm-api--find-executable (prog extra-dirs)
  "Locate executable PROG across `exec-path' and standard platform EXTRA-DIRS.
Handles GUI-launched macOS `Emacs.app' where `/opt/homebrew/bin' or user
version managers are missing from `exec-path'."
  (cond
   ((not (and (stringp prog) (not (string-empty-p prog)))) nil)
   ((and (file-name-directory prog)
         (file-executable-p (expand-file-name prog)))
    (expand-file-name prog))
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

(defun egaf-ncm-api--node-executable ()
  "Locate Node.js 18+ executable across `exec-path', Homebrew, nvm, and Windows."
  (let ((nvm-sym (getenv "NVM_SYMLINK"))
        (volta-home (getenv "VOLTA_HOME")))
    (egaf-ncm-api--find-executable
     (or (and (boundp 'egaf-ncm-node-program) egaf-ncm-node-program) "node")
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

(defun egaf-ncm-api--mpv-executable ()
  "Locate `mpv' executable across `exec-path', Homebrew, MacPorts, and Windows."
  (let ((prog (or (and (boundp 'egaf-ncm-mpv-program) egaf-ncm-mpv-program) "mpv")))
    (if (and egaf-ncm-api--mpv-bin-cache
             (equal (car egaf-ncm-api--mpv-bin-cache) prog)
             (or (null (cdr egaf-ncm-api--mpv-bin-cache))
                 (file-executable-p (cdr egaf-ncm-api--mpv-bin-cache))))
        (cdr egaf-ncm-api--mpv-bin-cache)
      (let ((found
             (egaf-ncm-api--find-executable
              prog
              (append
               '("/opt/local/bin"
                 "/Applications/mpv.app/Contents/MacOS")
               (when (eq system-type 'windows-nt)
                 (list "C:/Program Files/mpv"
                       (expand-file-name "scoop/shims" "~")
                       (expand-file-name "AppData/Local/Microsoft/WinGet/Links" "~")))))))
        (when found
          (setq egaf-ncm-api--mpv-bin-cache (cons prog found)))
        found))))

(defun egaf-ncm-api--write-json-file (path obj &optional modes)
  "Atomically write OBJ as valid UTF-8 JSON to PATH without coding prompts.
Optional MODES sets Unix file permissions (`#o600' default for `config.json')."
  (let ((dir (file-name-directory path)))
    (when dir (make-directory dir t)))
  (let* ((raw (json-serialize obj))
         (bytes (if (multibyte-string-p raw)
                    (encode-coding-string raw 'utf-8)
                  raw))
         (coding-system-for-write 'binary)
         (tmp (format "%s.tmp.%d.%d" path (emacs-pid) (random 1000000)))
         (eff-modes (or modes (when (string-suffix-p "config.json" path) #o600))))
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

(defun egaf-ncm-api--read-json-file (path)
  "Safely parse JSON file at PATH as a plist/list structure, or nil."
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

(defun egaf-ncm-api--worker-path ()
  "Return absolute path to the persistent `netease-worker.mjs' Keep-Alive bridge."
  (let ((cands (list (locate-library "egaf-ncm")
                     (locate-library "egaf-ncm-api")
                     (and (stringp egaf-ncm-api--package-root)
                          (expand-file-name "egaf-ncm.el"
                                            egaf-ncm-api--package-root))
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
             for p = (expand-file-name "scripts/netease-worker.mjs" root)
             when (file-readable-p p)
             return p)))

(defun egaf-ncm-api--read-cookie ()
  "Read stored `cookie' from local `egaf-ncm' config (mtime-cached), or nil."
  (let* ((path (expand-file-name "config.json" (egaf-ncm-api--local-dir)))
         (attrs (and (file-readable-p path) (file-attributes path)))
         (mtime (and attrs (file-attribute-modification-time attrs))))
    (cond
     ((null attrs)
      (setq egaf-ncm-api--cookie-cache nil)
      nil)
     ((and egaf-ncm-api--cookie-cache
           (equal (car egaf-ncm-api--cookie-cache) path)
           (equal (cadr egaf-ncm-api--cookie-cache) mtime))
      (cddr egaf-ncm-api--cookie-cache))
     (t
      (let* ((cfg (egaf-ncm-api--read-json-file path))
             (c (and cfg (plist-get cfg :cookie)))
             (clean (and (stringp c) (not (string-empty-p (string-trim c))) c)))
        (when cfg
          (setq egaf-ncm-api--cookie-cache (cons path (cons mtime clean))))
        clean)))))

(defun egaf-ncm-api-thumb (url w h)
  "Normalize NetEase CDN image URL to HTTPS with exact `?param=WxH' sizing."
  (if (or (null url) (not (stringp url)) (string-empty-p url))
      nil
    (let* ((s (if (string-prefix-p "http://" url)
                  (concat "https://" (substring url 7))
                url))
           (base (car (split-string s "\\?"))))
      (format "%s?param=%dy%d" base (round w) (round h)))))

(defun egaf-ncm-api-format-count (n)
  "Format integer play count N in compact Chinese units (e.g. `254.9万')."
  (let ((v (float (or n 0))))
    (cond
     ((>= v 100000000.0) (format "%.1f亿" (/ v 100000000.0)))
     ((>= v 10000.0)     (format "%.1f万" (/ v 10000.0)))
     ((> v 0.0)          (format "%d" (round v)))
     (t ""))))

(defun egaf-ncm-api-format-ms (ms)
  "Format duration MS in milliseconds as `MM:SS'."
  (let* ((sec (max 0 (round (/ (float (or ms 0)) 1000.0))))
         (m (/ sec 60))
         (s (mod sec 60)))
    (format "%02d:%02d" m s)))

(defun egaf-ncm-api-format-sec (sec)
  "Format duration SEC in seconds as `MM:SS'."
  (let* ((n (max 0 (round (float (or sec 0.0)))))
         (m (/ n 60))
         (s (mod n 60)))
    (format "%02d:%02d" m s)))

(defun egaf-ncm-api-parse-lrc (lrc)
  "Parse LRC text into sorted list of `(SEC . LINE)' pairs."
  (when (and (stringp lrc) (not (string-empty-p lrc)))
    (let ((out nil))
      (dolist (raw (split-string lrc "\n"))
        (let ((pos 0)
              (times nil))
          (while (string-match "\\[\\([0-9]+\\):\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\]" raw pos)
            (let ((m (string-to-number (match-string 1 raw)))
                  (s (string-to-number (match-string 2 raw))))
              (push (+ (* 60.0 m) (float s)) times)
              (setq pos (match-end 0))))
          (when times
            (let ((txt (string-trim (substring raw pos))))
              (unless (string-empty-p txt)
                (dolist (tm times)
                  (push (cons tm txt) out)))))))
      (sort out (lambda (a b) (< (car a) (car b)))))))

(defun egaf-ncm-api-parse-yrc (yrc)
  "Parse NetEase YRC word-timed karaoke lyrics into sorted entries.
Each entry is `(LINE-SEC LINE-DUR-SEC WORDS)' where WORDS is a list of
`(WORD-SEC WORD-DUR-SEC TEXT)'."
  (when (and (stringp yrc) (not (string-empty-p yrc)))
    (let ((out nil))
      (dolist (raw (split-string yrc "\n"))
        (when (string-match "\\`\\[\\([0-9]+\\),\\([0-9]+\\)\\]\\(.*\\)\\'" raw)
          (let* ((l-sec (/ (float (string-to-number (match-string 1 raw))) 1000.0))
                 (l-dur (/ (float (string-to-number (match-string 2 raw))) 1000.0))
                 (body (match-string 3 raw))
                 (pos 0)
                 (words nil))
            (while (string-match "(\\([0-9]+\\),\\([0-9]+\\),[0-9]+)" body pos)
              (let* ((ws (/ (float (string-to-number (match-string 1 body))) 1000.0))
                     (wd (/ (float (string-to-number (match-string 2 body))) 1000.0))
                     (txt-start (match-end 0))
                     (next-tag (string-match "([0-9]+,[0-9]+,[0-9]+)" body txt-start))
                     (txt-end (or next-tag (length body)))
                     (wt (substring body txt-start txt-end)))
                (unless (string-empty-p wt)
                  (push (list ws wd wt) words))
                (setq pos txt-end)))
            (when words
              (push (list l-sec l-dur (nreverse words)) out)))))
      (sort out (lambda (a b) (< (car a) (car b)))))))

(defun egaf-ncm-api-active-lyric-index (lines pos-sec)
  "Return index of currently active lyric in LINES at POS-SEC, or -1."
  (let ((idx -1)
        (i 0)
        (p (float (or pos-sec 0.0))))
    (dolist (ln lines)
      (when (<= (car ln) (+ p 0.25))
        (setq idx i))
      (cl-incf i))
    idx))

;;;; Subprocess Runners & Lifecycle

(defun egaf-ncm-api--mock-p ()
  "Return non-nil when running in headless mock test mode."
  (or noninteractive (eq egfx-default-backend 'mock)))

(defun egaf-ncm-api-qr-cancel (client)
  "Cancel any active QR login polling job and timer on CLIENT."
  (when (egaf-ncm-client-p client)
    (cl-incf (egaf-ncm-client-qr-gen client))
    (when (timerp (egaf-ncm-client-qr-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-qr-timer client))))
    (setf (egaf-ncm-client-qr-timer client) nil)
    (when (egaf-process-live-p (egaf-ncm-client-qr-job client))
      (egaf-process-cancel (egaf-ncm-client-qr-job client)))
    (setf (egaf-ncm-client-qr-job client) nil)))

(defun egaf-ncm-api-clear-cache (client)
  "Clear CLIENT's in-memory TTL API response cache and advance cache epoch."
  (when (egaf-ncm-client-p client)
    (cl-incf (egaf-ncm-client-cache-epoch client))
    (setf (egaf-ncm-client-last-lyric-id client) nil)
    (when (hash-table-p (egaf-ncm-client-response-cache client))
      (clrhash (egaf-ncm-client-response-cache client)))))

(defun egaf-ncm-api--stop-worker (client)
  "Terminate CLIENT's persistent Keep-Alive Node worker and fail pending RPCs."
  (when (egaf-ncm-client-p client)
    (let ((pend (egaf-ncm-client-worker-pending client))
          (cbs nil))
      (when (hash-table-p pend)
        (maphash (lambda (_id pair)
                   (when (timerp (cdr pair))
                     (ignore-errors (cancel-timer (cdr pair))))
                   (push (car pair) cbs))
                 pend)
        (clrhash pend))
      (when (hash-table-p (egaf-ncm-client-inflight-map client))
        (clrhash (egaf-ncm-client-inflight-map client)))
      (when (process-live-p (egaf-ncm-client-worker-proc client))
        (ignore-errors (delete-process (egaf-ncm-client-worker-proc client))))
      (setf (egaf-ncm-client-worker-proc client) nil)
      (when (process-live-p (egaf-ncm-client-worker-stderr client))
        (ignore-errors (delete-process (egaf-ncm-client-worker-stderr client))))
      (setf (egaf-ncm-client-worker-stderr client) nil)
      (when (buffer-live-p (egaf-ncm-client-worker-buf client))
        (let ((kill-buffer-query-functions nil))
          (ignore-errors (kill-buffer (egaf-ncm-client-worker-buf client)))))
      (setf (egaf-ncm-client-worker-buf client) nil
            (egaf-ncm-client-fm-fetching client) nil
            (egaf-ncm-client-win-polling client) nil
            (egaf-ncm-client-download-busy client) nil)
      (dolist (cb cbs)
        (egaf-ncm-api--deliver-safe cb nil "Worker stopped")))))

(defun egaf-ncm-api-cancel-all (client)
  "Cancel all active subprocesses, worker, and timers tracked by CLIENT."
  (when (egaf-ncm-client-p client)
    (egaf-ncm-api--stop-worker client)
    (dolist (j (egaf-ncm-client-jobs client))
      (when (egaf-process-live-p j)
        (egaf-process-cancel j)))
    (setf (egaf-ncm-client-jobs client) nil)
    (when (egaf-process-live-p (egaf-ncm-client-status-job client))
      (egaf-process-cancel (egaf-ncm-client-status-job client)))
    (setf (egaf-ncm-client-status-job client) nil)
    (when (timerp (egaf-ncm-client-mpv-poll-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-mpv-poll-timer client)))
      (setf (egaf-ncm-client-mpv-poll-timer client) nil))
    (when (process-live-p (egaf-ncm-client-mpv-poll-proc client))
      (ignore-errors (delete-process (egaf-ncm-client-mpv-poll-proc client)))
      (setf (egaf-ncm-client-mpv-poll-proc client) nil))
    (egaf-ncm-api-qr-cancel client)
    (when (timerp (egaf-ncm-client-sms-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-sms-timer client)))
      (setf (egaf-ncm-client-sms-timer client) nil))
    (when (timerp (egaf-ncm-client-clock-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-clock-timer client)))
      (setf (egaf-ncm-client-clock-timer client) nil))
    (when (timerp (egaf-ncm-client-suggest-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-suggest-timer client)))
      (setf (egaf-ncm-client-suggest-timer client) nil))
    (when (timerp (egaf-ncm-client-blur-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-blur-timer client)))
      (setf (egaf-ncm-client-blur-timer client) nil))
    (when (timerp (egaf-ncm-client-sleep-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-sleep-timer client)))
      (setf (egaf-ncm-client-sleep-timer client) nil))
    (when-let* ((qr-png (egaf-ncm-client-qr-last-png client)))
      (when (file-exists-p qr-png) (ignore-errors (delete-file qr-png)))
      (setf (egaf-ncm-client-qr-last-png client) nil))
    (setf (egaf-ncm-client-sleep-track-id client) nil
          (egaf-ncm-client-fm-fetching client) nil
          (egaf-ncm-client-win-polling client) nil
          (egaf-ncm-client-download-busy client) nil)))

(defun egaf-ncm-api--track (client job)
  "Register JOB in CLIENT's active job list and prune completed jobs."
  (when (and client job)
    (setf (egaf-ncm-client-jobs client)
          (cons job (cl-remove-if-not #'egaf-process-live-p
                                      (egaf-ncm-client-jobs client)))))
  job)

(defun egaf-ncm-api--cache-policy (args)
  "Return TTL seconds for read ARGS, `'invalidate' for writes, or nil."
  (let* ((cmd (car args))
         (ep (and (equal cmd "raw") (cadr args))))
    (cond
     ((member cmd '("like" "dislike" "sms-send" "sms-login" "cookie-login"
                    "setup" "download-song"))
      'invalidate)
     ((and ep (or (string-prefix-p "playlist/" ep)
                  (equal ep "artist/sub")
                  (equal ep "artist/unsub")
                  (equal ep "song/order/update")
                  (string-prefix-p "v1/comment/" ep)
                  (string-prefix-p "resource/comments/" ep)))
      'invalidate)
     ((member cmd '("playlist" "artist" "podcast" "play-ids")) 120.0)
     ((member cmd '("daily" "recent" "liked" "liked-ids" "myplaylists")) 30.0)
     ((null ep) nil)
     ((or (equal ep "v2/banner/get")
          (string-prefix-p "personalized/" ep)
          (equal ep "toplist/detail")
          (string-prefix-p "djradio/recommend" ep)
          (string-prefix-p "djradio/hot" ep)
          (equal ep "artist/list")
          (string-prefix-p "artist/albums/" ep)
          (equal ep "artist/introduction")
          (string-prefix-p "v1/album/" ep)
          (equal ep "song/lyric/v1"))
      120.0)
     ((or (string-prefix-p "v1/resource/comments/" ep)
          (equal ep "cloudsearch/pc")
          (string-prefix-p "search/" ep)
          (equal ep "v1/play/record")
          (equal ep "album/sublist")
          (equal ep "artist/sublist")
          (equal ep "djradio/get/subed")
          (equal ep "user/playlist"))
      30.0)
     (t nil))))

(defun egaf-ncm-api--deliver-safe (cb data err)
  "Invoke CB with (DATA ERR), deferring only if inside EGAF render/observer."
  (when (functionp cb)
    (if (or (bound-and-true-p egaf--render-phase-p)
            (bound-and-true-p egaf--observer))
        (run-at-time 0 nil (lambda () (funcall cb data err)))
      (funcall cb data err))))

(defun egaf-ncm-api--worker-filter (client _proc chunk)
  "Accumulate NDJSON CHUNK from CLIENT's Keep-Alive worker and dispatch lines."
  (let ((buf (egaf-ncm-client-worker-buf client)))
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
                                               :false-object :false)
                          (error nil))))
            (when (and parsed (numberp (plist-get parsed :id)))
              (let* ((rid (plist-get parsed :id))
                     (pend (egaf-ncm-client-worker-pending client))
                     (entry (gethash rid pend)))
                (when entry
                  (remhash rid pend)
                  (when (timerp (cdr entry))
                    (ignore-errors (cancel-timer (cdr entry))))
                  (if (eq (plist-get parsed :ok) t)
                      (egaf-ncm-api--deliver-safe
                       (car entry) (plist-get parsed :data) nil)
                    (egaf-ncm-api--deliver-safe
                     (car entry) nil (or (plist-get parsed :error) "API request failed"))))))))))))

(defun egaf-ncm-api--ensure-worker (client)
  "Return live persistent Keep-Alive Node worker for CLIENT, spawning if needed."
  (setq egaf-ncm-api--mpv-active t)
  (let ((proc (egaf-ncm-client-worker-proc client)))
    (if (process-live-p proc)
        proc
      (when-let* ((node-bin (egaf-ncm-api--node-executable))
                  (wpath (egaf-ncm-api--worker-path)))
        (let* ((st-dir (egaf-ncm-api--local-dir))
               (sock (egaf-ncm-api--mpv-sock-path))
               (mpv-bin (or (egaf-ncm-api--mpv-executable) "mpv"))
               (buf (generate-new-buffer " *egaf-ncm-worker*" t))
               (err-proc nil)
               (p nil))
          (condition-case err
              (progn
                (setq err-proc (make-pipe-process
                                :name "egaf-ncm-worker-stderr"
                                :buffer nil
                                :noquery t
                                :filter #'ignore
                                :sentinel #'ignore))
                (setq p (make-process
                         :name "egaf-ncm-worker"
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
                                   (egaf-ncm-api--worker-filter client pr chunk))
                         :sentinel (lambda (pr _ev)
                                     (when (memq (process-status pr) '(exit signal failed))
                                       (when (eq pr (egaf-ncm-client-worker-proc client))
                                         (let ((pend (egaf-ncm-client-worker-pending client))
                                               (cbs nil))
                                           (maphash (lambda (_id pair)
                                                      (when (timerp (cdr pair))
                                                        (ignore-errors (cancel-timer (cdr pair))))
                                                      (push (car pair) cbs))
                                                    pend)
                                           (clrhash pend)
                                           (setf (egaf-ncm-client-worker-proc client) nil)
                                           (when (process-live-p err-proc)
                                             (ignore-errors (delete-process err-proc)))
                                           (setf (egaf-ncm-client-worker-stderr client) nil)
                                           (when (buffer-live-p buf)
                                             (let ((kill-buffer-query-functions nil))
                                               (ignore-errors (kill-buffer buf))))
                                           (setf (egaf-ncm-client-worker-buf client) nil)
                                           (dolist (cb cbs)
                                             (egaf-ncm-api--deliver-safe cb nil "Worker exited"))))))))
                (setf (egaf-ncm-client-worker-buf client) buf
                      (egaf-ncm-client-worker-stderr client) err-proc
                      (egaf-ncm-client-worker-proc client) p)
                p)
            (error
             (when (process-live-p err-proc) (ignore-errors (delete-process err-proc)))
             (when (buffer-live-p buf)
               (let ((kill-buffer-query-functions nil))
                 (ignore-errors (kill-buffer buf))))
             (ignore err)
             nil)))))))

(defun egaf-ncm-api--cacheable-response-p (args data)
  "Return non-nil when DATA for ARGS is a valid cacheable response."
  (and data
       (or (not (equal (car args) "raw"))
           (not (listp data))
           (let ((code (plist-get data :code)))
             (or (null code) (equal code 200))))))

(defun egaf-ncm-api--run-node (client args callback &optional timeout)
  "Run NetEase API ARGS over persistent Keep-Alive worker with TTL cache & dedupe."
  (let* ((policy (egaf-ncm-api--cache-policy args))
         (ttl (and (numberp policy) policy))
         (ckey (and ttl (cons (not (null (egaf-ncm-api--read-cookie))) args)))
         (cache (and (egaf-ncm-client-p client)
                     (egaf-ncm-client-response-cache client)))
         (inflight (and (egaf-ncm-client-p client)
                        (egaf-ncm-client-inflight-map client)))
         (now (float-time)))
    (when (eq policy 'invalidate)
      (egaf-ncm-api-clear-cache client))
    (let ((start-epoch (and (egaf-ncm-client-p client)
                            (egaf-ncm-client-cache-epoch client))))
      (cond
       ;; 1. 0ms in-memory TTL cache hit
       ((and ckey cache
             (let ((hit (gethash ckey cache)))
               (and hit (> (car hit) now))))
        (let ((data (cdr (gethash ckey cache))))
          (egaf-ncm-api--deliver-safe callback data nil)))
       ;; 2. Coalesce duplicate in-flight reads to the same endpoint
       ((and ckey inflight (gethash ckey inflight))
        (puthash ckey (cons callback (gethash ckey inflight)) inflight))
       ;; 3. Dispatch over persistent Keep-Alive worker
       (t
        (when (and ckey inflight)
          (puthash ckey (list callback) inflight))
        (let* ((finish
                (lambda (data err)
                  (when (and (eq policy 'invalidate) (null err) (egaf-ncm-client-p client))
                    (egaf-ncm-api-clear-cache client))
                  (when (and ckey cache (null err)
                             (egaf-ncm-api--cacheable-response-p args data)
                             (eql start-epoch (egaf-ncm-client-cache-epoch client)))
                    (puthash ckey (cons (+ (float-time) ttl) data) cache))
                  (let ((waiters (if (and ckey inflight)
                                     (prog1 (nreverse (gethash ckey inflight))
                                       (remhash ckey inflight))
                                   (list callback))))
                    (dolist (cb waiters)
                      (egaf-ncm-api--deliver-safe cb data err)))))
             (worker (and (egaf-ncm-client-p client)
                          (egaf-ncm-api--ensure-worker client))))
        (if (process-live-p worker)
            (let* ((rid (cl-incf (egaf-ncm-client-worker-seq client)))
                   (cookie (or (egaf-ncm-api--read-cookie) ""))
                   (pend (egaf-ncm-client-worker-pending client))
                   (eff-timeout (if (and (numberp timeout) (> timeout 0))
                                    (float timeout)
                                  15.0))
                   (tm (run-at-time
                        eff-timeout nil
                        (lambda ()
                          (when-let* ((entry (gethash rid pend)))
                            (remhash rid pend)
                            (egaf-ncm-api--deliver-safe
                             (car entry) nil "请求超时，请点击重试")))))
                   (line (concat (json-encode
                                  `((id . ,rid)
                                    (args . ,(vconcat args))
                                    (cookie . ,cookie)
                                    (stateDir . ,(egaf-ncm-api--local-dir))
                                    (downloadDir . ,(egaf-ncm-api-download-dir))
                                    (mpvSock . ,(egaf-ncm-api--mpv-sock-path))
                                    (mpvBin . ,(or (egaf-ncm-api--mpv-executable) "mpv"))))
                                 "\n")))
              (puthash rid (cons finish tm) pend)
              (condition-case err
                  (process-send-string worker line)
                (error
                 (remhash rid pend)
                 (when (timerp tm) (ignore-errors (cancel-timer tm)))
                 (funcall finish nil (error-message-string err)))))
          (funcall finish nil
                   (cond
                    ((null (egaf-ncm-api--node-executable))
                     "未检测到 Node.js（需 >= 18），请安装 Node.js 后重试")
                    ((null (egaf-ncm-api--worker-path))
                     "未找到内置 scripts/netease-worker.mjs，请重新安装 egaf-ncm")
                    (t "NetEase worker 启动失败"))))))))))

(defun egaf-ncm-api--humanize-skill-error (err)
  "Extract clean user-facing message from worker error string ERR."
  (let ((s (string-trim (or err ""))))
    (cond
     ((string-empty-p s) "操作失败")
     ((string-match "^hint=[ \t]*\\(.+\\)$" s)
      (string-trim (match-string 1 s)))
     ((string-match "\"hint\"[ \t]*:[ \t]*\"\\([^\"]+\\)\"" s)
      (string-trim (match-string 1 s)))
     (t
      (car (split-string s "[\r\n]+" t))))))

;;;; Normalizers

(defun egaf-ncm-api--num (v &optional default)
  "Coerce number or numeric string V to float, falling back to DEFAULT."
  (cond
   ((numberp v) (float v))
   ((and (stringp v) (not (string-empty-p v))) (float (string-to-number v)))
   (t (float (or default 0.0)))))

(defun egaf-ncm-api--id-equal (a b)
  "Compare NetEase IDs A and B tolerant of string vs integer encoding."
  (and a b (string= (format "%s" a) (format "%s" b))))

(defun egaf-ncm-api--norm-song (raw &optional idx)
  "Normalize a song plist from NetEase API or queue into canonical shape."
  (let* ((id (plist-get raw :id))
         (name (or (plist-get raw :name) "未知歌曲"))
         (sub (or (let ((al (plist-get raw :alia)))
                    (and (consp al) (stringp (car al)) (car al)))
                  (plist-get raw :subtitle)
                  ""))
         (artist-list (or (plist-get raw :artists) (plist-get raw :ar)))
         (artist-id (or (plist-get raw :artist-id)
                        (let ((aid (plist-get raw :artistId)))
                          (and (numberp aid) (> aid 0) aid))
                        (and (consp artist-list) (listp (car artist-list))
                             (plist-get (car artist-list) :id))))
         (artist (or (plist-get raw :artist)
                     (when (consp artist-list)
                       (mapconcat (lambda (a) (or (plist-get a :name) "")) artist-list " / "))
                     "未知歌手"))
         (album-id (or (plist-get raw :album-id)
                       (let ((alid (plist-get raw :albumId)))
                         (and (numberp alid) (> alid 0) alid))
                       (and (listp (plist-get raw :al))
                            (plist-get (plist-get raw :al) :id))
                       (and (listp (plist-get raw :album))
                            (plist-get (plist-get raw :album) :id))))
         (album (or (and (stringp (plist-get raw :album)) (plist-get raw :album))
                    (and (listp (plist-get raw :album))
                         (plist-get (plist-get raw :album) :name))
                    (and (listp (plist-get raw :al))
                         (plist-get (plist-get raw :al) :name))
                    ""))
         (ms (or (plist-get raw :ms)
                 (plist-get raw :dt)
                 (plist-get raw :duration)
                 0))
         (cover-raw (or (plist-get raw :cover)
                        (plist-get raw :picUrl)
                        (and (listp (plist-get raw :al))
                             (plist-get (plist-get raw :al) :picUrl))
                        (and (listp (plist-get raw :album))
                             (plist-get (plist-get raw :album) :picUrl))
                        ""))
         (fee (plist-get raw :fee))
         (vip (or (eq (plist-get raw :vip) t) (equal fee 1)))
         (priv (plist-get raw :privilege))
         (level (or (plist-get raw :level)
                    (and (listp priv) (plist-get priv :maxBrLevel))
                    (and (plist-get raw :hr) "hires")
                    (and (plist-get raw :sq) "lossless")
                    "exhigh")))
    (list :id id
          :idx (or idx 0)
          :name name
          :subtitle sub
          :artist artist
          :artist-id artist-id
          :album album
          :album-id album-id
          :ms ms
          :duration-str (egaf-ncm-api-format-ms ms)
          :cover (egaf-ncm-api-thumb cover-raw 120 120)
          :cover-lg (egaf-ncm-api-thumb cover-raw 420 420)
          :vip (and vip t)
          :level level
          :program-id (plist-get raw :programId)
          :file (plist-get raw :file))))

(defun egaf-ncm-api--norm-newsong (item idx)
  "Normalize an item from `personalized/newsong' into a canonical song plist."
  (let* ((s (plist-get item :song))
         (priv (plist-get s :privilege))
         (max-lv (and (listp priv) (plist-get priv :maxBrLevel)))
         (ars (plist-get s :artists))
         (al (plist-get s :album))
         (cover (or (plist-get item :picUrl) (and (listp al) (plist-get al :picUrl)))))
    (list :id (plist-get item :id)
          :idx idx
          :name (or (plist-get item :name) "未知歌曲")
          :subtitle ""
          :artist (if (consp ars)
                      (mapconcat (lambda (a) (or (plist-get a :name) "")) ars " / ")
                    "")
          :artist-id (and (consp ars) (listp (car ars)) (plist-get (car ars) :id))
          :album (or (and (listp al) (plist-get al :name)) "")
          :album-id (and (listp al) (plist-get al :id))
          :ms (or (plist-get s :duration) 0)
          :duration-str (egaf-ncm-api-format-ms (or (plist-get s :duration) 0))
          :cover (egaf-ncm-api-thumb cover 160 160)
          :cover-lg (egaf-ncm-api-thumb cover 420 420)
          :vip (equal (plist-get s :fee) 1)
          :level (or max-lv "lossless")
          :origin (equal (plist-get s :originCoverType) 1))))

(defun egaf-ncm-api--norm-album (raw)
  "Normalize an album plist from NetEase APIs into canonical shape."
  (let* ((pt (plist-get raw :publishTime))
         (yr (or (and (numberp (plist-get raw :year)) (> (plist-get raw :year) 0)
                      (plist-get raw :year))
                 (and (numberp pt) (> pt 0)
                      (nth 5 (decode-time (seconds-to-time (/ (float pt) 1000.0)))))))
         (ars (or (plist-get raw :artists)
                  (and (listp (plist-get raw :artist)) (list (plist-get raw :artist)))))
         (art-name (or (and (stringp (plist-get raw :artist)) (plist-get raw :artist))
                       (and (consp ars)
                            (mapconcat (lambda (a) (or (plist-get a :name) "")) ars " / "))
                       ""))
         (art-id (and (consp ars) (listp (car ars)) (plist-get (car ars) :id)))
         (pic (or (plist-get raw :picUrl) (plist-get raw :cover) "")))
    (list :id (plist-get raw :id)
          :name (or (plist-get raw :name) "未知专辑")
          :artist art-name
          :artist-id art-id
          :size (or (plist-get raw :size) (plist-get raw :songCount) 0)
          :year yr
          :cover (egaf-ncm-api-thumb pic 320 320)
          :cover-lg (egaf-ncm-api-thumb pic 420 420)
          :desc (or (plist-get raw :description) ""))))

(defun egaf-ncm-api--norm-comment (raw)
  "Normalize a comment plist from `v1/resource/comments/*' into canonical shape."
  (let* ((user (plist-get raw :user))
         (br (car (plist-get raw :beReplied)))
         (br-user (and (listp br) (plist-get br :user)))
         (ts (plist-get raw :timeStr))
         (t-ms (plist-get raw :time))
         (time-label
          (cond
           ((and (stringp ts) (not (string-empty-p ts))) ts)
           ((and (numberp t-ms) (> t-ms 0))
            (format-time-string "%Y-%m-%d" (seconds-to-time (/ (float t-ms) 1000.0))))
           (t ""))))
    (list :id (plist-get raw :commentId)
          :content (or (plist-get raw :content) "")
          :time-str time-label
          :liked-count (or (plist-get raw :likedCount) 0)
          :liked (eq (plist-get raw :liked) t)
          :user-name (or (and (listp user) (plist-get user :nickname)) "网易云乐迷")
          :user-avatar (and (listp user)
                            (egaf-ncm-api-thumb (plist-get user :avatarUrl) 72 72))
          :be-replied (when (and (listp br) (stringp (plist-get br :content))
                                 (not (string-empty-p (plist-get br :content))))
                        (list :user (or (and (listp br-user) (plist-get br-user :nickname)) "用户")
                              :content (plist-get br :content))))))

(defun egaf-ncm-api-read-local-queue ()
  "Read local `queue.json' cached by modification time as song plists."
  (let* ((path (expand-file-name "queue.json" (egaf-ncm-api--local-dir)))
         (attrs (and (file-readable-p path) (file-attributes path)))
         (mtime (and attrs (file-attribute-modification-time attrs))))
    (cond
     ((null attrs)
      (setq egaf-ncm-api--queue-cache nil)
      nil)
     ((and egaf-ncm-api--queue-cache
           (equal (car egaf-ncm-api--queue-cache) path)
           (equal (cadr egaf-ncm-api--queue-cache) mtime))
      (cddr egaf-ncm-api--queue-cache))
     (t
      (let* ((q (egaf-ncm-api--read-json-file path))
             (songs (and q (plist-get q :songs)))
             (parsed (cl-loop for s in songs
                              for i from 0
                              collect (egaf-ncm-api--norm-song s i))))
        (when q
          (setq egaf-ncm-api--queue-cache (cons path (cons mtime parsed))))
        parsed)))))

;;;; Deterministic Headless Mock Fixtures

(defun egaf-ncm-api--mock-songs ()
  "Return realistic sample track plists for headless ERT testing."
  (list
   (list :id 316109 :idx 0 :name "花与虫" :subtitle "" :artist "杨乃文" :artist-id 10204
         :album "One" :album-id 31325 :ms 288026 :duration-str "04:48"
         :cover nil :cover-lg nil :vip t :level "hires")
   (list :id 407759451 :idx 1 :name "阿楚姑娘" :subtitle "" :artist "梁凡" :artist-id 10205
         :album "阿楚姑娘" :album-id 34588012 :ms 252000 :duration-str "04:12"
         :cover nil :cover-lg nil :vip nil :level "lossless")
   (list :id 441491828 :idx 2 :name "水星记" :subtitle "" :artist "郭顶" :artist-id 2843
         :album "飞行器的执行周期" :album-id 35005583 :ms 325000 :duration-str "05:25"
         :cover nil :cover-lg nil :vip nil :level "lossless")
   (list :id 189315 :idx 3 :name "慢慢" :subtitle "" :artist "张学友" :artist-id 6460
         :album "忘记你我做不到" :album-id 19112 :ms 284000 :duration-str "04:44"
         :cover nil :cover-lg nil :vip t :level "hires")
   (list :id 3462903358 :idx 4 :name "成全" :subtitle "" :artist "江辰" :artist-id 12138269
         :album "成全" :album-id 901234 :ms 220753 :duration-str "03:41"
         :cover nil :cover-lg nil :vip nil :level "hires")))

(defun egaf-ncm-api--mock-albums ()
  "Return deterministic mock albums for ERT testing."
  (list
   (list :id 35005583 :name "飞行器的执行周期" :artist "郭顶" :artist-id 2843
         :size 10 :year 2016 :cover nil :cover-lg nil :desc "科幻概念经典专辑")
   (list :id 31325 :name "One" :artist "杨乃文" :artist-id 10204
         :size 11 :year 1997 :cover nil :cover-lg nil :desc "华语摇滚代表作")
   (list :id 19112 :name "忘记你我做不到" :artist "张学友" :artist-id 6460
         :size 11 :year 1996 :cover nil :cover-lg nil :desc "经典国语情歌专辑")))

(defun egaf-ncm-api--mock-comments ()
  "Return deterministic `(HOT . LATEST)' mock comments for ERT testing."
  (cons
   (list
    (list :id 8001 :content "前奏一响瞬间回到那个夏天的晚风里。"
          :time-str "2024-08-15" :liked-count 12840 :liked nil
          :user-name "林间听风" :user-avatar nil :be-replied nil)
    (list :id 8002 :content "水星离太阳最近，却永远无法拥抱它。"
          :time-str "2023-11-02" :liked-count 9421 :liked t
          :user-name "宇宙漫游者" :user-avatar nil :be-replied nil))
   (list
    (list :id 9001 :content "在 Emacs 里用 GPU 原生听无损，这体验太绝了。"
          :time-str "刚刚" :liked-count 18 :liked nil
          :user-name "Kinney" :user-avatar nil :be-replied nil)
    (list :id 9002 :content "深夜循环第十遍，编曲细节真耐听。"
          :time-str "12 分钟前" :liked-count 5 :liked nil
          :user-name "月光奏鸣曲" :user-avatar nil
          :be-replied (list :user "林间听风" :content "前奏一响瞬间回到那个夏天的晚风里。")))))

(defun egaf-ncm-api--mock-home-data ()
  "Return deterministic mock home bundle for ERT tests."
  (let ((songs (egaf-ncm-api--mock-songs)))
    (list
     :banners (list (list :id 1 :title "全新专辑 · 醒时梦" :tag "新歌首发"
                          :target-id 316109 :target-type 1 :image nil)
                    (list :id 2 :title "几田莉拉 · The New World" :tag "新碟首发"
                          :target-id 441491828 :target-type 1 :image nil))
     :playlists (list (list :id 19723756 :name "《声生不息·全集》歌曲全收录 (Live)"
                            :play-count 2549000 :track-count 88 :cover nil)
                      (list :id 3779629 :name "深夜独白 | 毛不易：人间烟火的温柔诗篇"
                            :play-count 54552 :track-count 45 :cover nil)
                      (list :id 2884035 :name "李健 | 娓娓道来的空灵嗓音"
                            :play-count 201000 :track-count 60 :cover nil)
                      (list :id 3778678 :name "钢琴与原声吉他间的岁月低语"
                            :play-count 48504 :track-count 50 :cover nil)
                      (list :id 71385702 :name "「单依纯唱情歌·一听就上瘾」"
                            :play-count 3201000 :track-count 42 :cover nil)
                      (list :id 991319590 :name "高级感女嗓：林忆莲 王菲 莫文蔚 那英"
                            :play-count 132100 :track-count 65 :cover nil))
     :charts (list (list :id 19723756 :name "飙升榜" :freq "每天更新" :cover nil
                         :tracks '(("花与虫" . "杨乃文") ("水星记" . "郭顶") ("成全" . "江辰")))
                   (list :id 3779629 :name "新歌榜" :freq "每天更新" :cover nil
                         :tracks '(("成全" . "江辰") ("慢慢" . "张学友") ("阿楚姑娘" . "梁凡")))
                   (list :id 2884035 :name "原创榜" :freq "每周四更新" :cover nil
                         :tracks '(("阿楚姑娘" . "梁凡") ("水星记" . "郭顶") ("花与虫" . "杨乃文")))
                   (list :id 3778678 :name "热歌榜" :freq "每周四更新" :cover nil
                         :tracks '(("水星记" . "郭顶") ("慢慢" . "张学友") ("花与虫" . "杨乃文"))))
     :new-songs songs
     :podcasts (list (list :id 1230174483 :name "你，静不下来" :category "情感"
                           :dj "李静" :play-count 2030811 :episodes 77 :cover nil)
                     (list :id 1230174484 :name "6 Minute English (BBC 6分钟英语)" :category "知识"
                           :dj "BBC Learning" :play-count 5398000 :episodes 240 :cover nil)
                     (list :id 1230174485 :name "声音来信 Voicemail" :category "脱口秀"
                           :dj "声音来信" :play-count 2459000 :episodes 92 :cover nil))
     :artists (list (list :id 6452 :name "周杰伦" :music-size 520 :cover nil)
                    (list :id 10559 :name "张惠妹" :music-size 380 :cover nil)
                    (list :id 10204 :name "杨乃文" :music-size 190 :cover nil)
                    (list :id 2116 :name "陈奕迅" :music-size 610 :cover nil))
     :downloads songs
     :queue songs
     :lyric (egaf-ncm-api-parse-lrc
             "[00:00.00] 作词 : 黄家惠\n[00:01.00] 作曲 : 林暐哲\n[00:02.00] 编曲 : 林暐哲\n[00:05.00] 我是一朵半开的花 我是一朵半开的花\n[00:12.00] 娇嫩的花瓣 还来不及绽放\n[00:20.00] 就给虫吃了 就给虫吃了 就给虫吃了"))))

;;;; Progressive Async Data Loaders

(defun egaf-ncm-api-hydrate-local (client app)
  "Hydrate local quality, `queue.json', and live `mpv' status into APP.
Used by lightweight sidebars without crawling the full Home endpoints."
  (if (egaf-ncm-api--mock-p)
      (let ((m (egaf-ncm-api--mock-home-data)))
        (egaf-batch
          (egaf-set app :queue (plist-get m :queue))
          (egaf-set app :current-song (car (plist-get m :queue)))
          (egaf-set app :loading nil)))
    (egaf-set app :audio-quality (egaf-ncm-api-read-quality))
    (let* ((q-path (expand-file-name "queue.json" (egaf-ncm-api--local-dir)))
           (raw-q (egaf-ncm-api--read-json-file q-path))
           (local-q (egaf-ncm-api-read-local-queue)))
      (when local-q
        (let* ((start-1 (or (plist-get raw-q :start) 1))
               (init-idx (max 0 (min (1- (length local-q)) (1- start-1))))
               (init-s (or (nth init-idx local-q) (car local-q))))
          (egaf-batch
            (egaf-set app :queue local-q)
            (unless (egaf-untracked (egaf-get app :current-song))
              (egaf-set app :current-song init-s)
              (when (and init-s (> (or (plist-get init-s :ms) 0) 0))
                (egaf-set app :dur-sec (/ (float (plist-get init-s :ms)) 1000.0))))))))
    (egaf-set app :loading nil)
    (egaf-ncm-api-poll-status client app nil t)))

(defun egaf-ncm-api-load-home (client app)
  "Load all Home, Discovery, Podcast, Artist, Local, and Account data into APP."
  (if (egaf-ncm-api--mock-p)
      (let ((m (egaf-ncm-api--mock-home-data)))
        (egaf-batch
          (egaf-set app :banners (plist-get m :banners))
          (egaf-set app :playlists (plist-get m :playlists))
          (egaf-set app :charts (plist-get m :charts))
          (egaf-set app :new-songs (plist-get m :new-songs))
          (egaf-set app :podcasts (plist-get m :podcasts))
          (egaf-set app :artists (plist-get m :artists))
          (egaf-set app :downloads (plist-get m :downloads))
          (egaf-set app :queue (plist-get m :queue))
          (egaf-set app :current-song (car (plist-get m :queue)))
          (egaf-set app :lyric-lines (plist-get m :lyric))
          (egaf-set app :liked-ids '(316109 441491828))
          (egaf-set app :my-playlists
                    (list (list :id 50101 :name "深夜写代码精选" :description "" :track-count 18
                                :sub nil :special-type 0 :cover nil :cover-sm nil)
                          (list :id 50102 :name "华语独立摇滚" :description "" :track-count 32
                                :sub nil :special-type 0 :cover nil :cover-sm nil)
                          (list :id 19723756 :name "《声生不息·全集》歌曲全收录 (Live)"
                                :description "" :track-count 88 :sub t :special-type 0 :cover nil :cover-sm nil)))
          (egaf-set app :hot-searches '("周杰伦" "水星记" "陈奕迅" "林俊杰" "毛不易" "单依纯"))
          (egaf-set app :loading nil)))
    ;; Immediately hydrate local queue & quality preference from disk!
    (egaf-set app :audio-quality (egaf-ncm-api-read-quality))
    (egaf-ncm-api-load-hot-searches client app)
    (let* ((q-path (expand-file-name "queue.json" (egaf-ncm-api--local-dir)))
           (raw-q (egaf-ncm-api--read-json-file q-path))
           (local-q (egaf-ncm-api-read-local-queue)))
      (when local-q
        (let* ((start-1 (or (plist-get raw-q :start) 1))
               (init-idx (max 0 (min (1- (length local-q)) (1- start-1))))
               (init-s (or (nth init-idx local-q) (car local-q))))
          (egaf-batch
            (egaf-set app :queue local-q)
            (unless (egaf-untracked (egaf-get app :current-song))
              (egaf-set app :current-song init-s)
              (when (and init-s (> (or (plist-get init-s :ms) 0) 0))
                (egaf-set app :dur-sec (/ (float (plist-get init-s :ms)) 1000.0))))))))
    ;; Immediately sync live `mpv.sock' track/position so startup never flashes track 1
    (egaf-ncm-api-poll-status client app nil t)
    ;; 1. Banners
    (egaf-ncm-api--run-node
     client '("raw" "v2/banner/get" "{\"clientType\":\"pc\"}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((bs (cl-loop for b in (plist-get data :banners)
                            for i from 0
                            collect (list :id i
                                          :title (or (plist-get b :typeTitle) "精选推荐")
                                          :tag (or (plist-get b :typeTitle) "推荐")
                                          :target-id (plist-get b :targetId)
                                          :target-type (plist-get b :targetType)
                                          :image (egaf-ncm-api-thumb
                                                  (or (plist-get b :bigImageUrl)
                                                      (plist-get b :imageUrl))
                                                  720 280)))))
           (when bs (egaf-set app :banners bs))))))
    ;; 2. Personalized playlists
    (egaf-ncm-api--run-node
     client '("raw" "personalized/playlist" "{\"limit\":24}")
     (lambda (data err)
       (when (egaf-live-p app)
         (if (or err (null data))
             (progn
               (egaf-set app :loading nil)
               (when err
                 (egaf-ncm-api-notify
                  app (format "首页加载失败：%s" (egaf-ncm-api--humanize-skill-error err))
                  'warning 2.8)))
           (let ((pls (cl-loop for p in (plist-get data :result)
                               collect (list :id (plist-get p :id)
                                             :name (or (plist-get p :name) "")
                                             :play-count (or (plist-get p :playCount) 0)
                                             :track-count (or (plist-get p :trackCount) 0)
                                             :cover (egaf-ncm-api-thumb
                                                     (plist-get p :picUrl) 320 320)
                                             :cover-sm (egaf-ncm-api-thumb
                                                        (plist-get p :picUrl) 80 80)))))
             (egaf-batch
               (when pls (egaf-set app :playlists pls))
               (egaf-set app :loading nil)))))))
    ;; 3. Top charts with top-3 track preview
    (egaf-ncm-api--run-node
     client '("raw" "toplist/detail" "{}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((chs (cl-loop for c in (cl-subseq (plist-get data :list)
                                                 0 (min 12 (length (plist-get data :list))))
                             collect (list :id (plist-get c :id)
                                           :name (or (plist-get c :name) "")
                                           :freq (or (plist-get c :updateFrequency) "每日更新")
                                           :play-count (or (plist-get c :playCount) 0)
                                           :cover (egaf-ncm-api-thumb
                                                   (plist-get c :coverImgUrl) 320 320)
                                           :cover-sm (egaf-ncm-api-thumb
                                                      (plist-get c :coverImgUrl) 80 80)
                                           :tracks (mapcar (lambda (t3)
                                                             (cons (or (plist-get t3 :first) "")
                                                                   (or (plist-get t3 :second) "")))
                                                           (plist-get c :tracks))))))
           (when chs (egaf-set app :charts chs))))))
    ;; 4. Personalized new songs
    (egaf-ncm-api--run-node
     client '("raw" "personalized/newsong" "{\"limit\":18}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((ns (cl-loop for item in (plist-get data :result)
                            for i from 0
                            collect (egaf-ncm-api--norm-newsong item i))))
           (when ns (egaf-set app :new-songs ns))))))
    ;; 5. Recommended + Hot podcasts (merged & deduplicated for rich categories)
    (let ((merge-pods
           (lambda (raw-list)
             (let* ((existing (egaf-untracked (egaf-get app :podcasts)))
                    (seen (make-hash-table :test #'equal))
                    (out nil))
               (dolist (p existing)
                 (puthash (plist-get p :id) t seen)
                 (push p out))
               (dolist (r raw-list)
                 (let ((rid (plist-get r :id)))
                   (when (and rid (not (gethash rid seen)))
                     (puthash rid t seen)
                     (push (list :id rid
                                 :name (or (plist-get r :name) "")
                                 :category (or (plist-get r :category) "播客")
                                 :desc (or (plist-get r :rcmdtext) "")
                                 :dj (or (and (listp (plist-get r :dj))
                                              (plist-get (plist-get r :dj) :nickname))
                                         "")
                                 :play-count (or (plist-get r :playCount) 0)
                                 :episodes (or (plist-get r :programCount) 0)
                                 :cover (egaf-ncm-api-thumb
                                         (plist-get r :picUrl) 320 320))
                           out))))
               (when out (egaf-set app :podcasts (nreverse out)))))))
      (egaf-ncm-api--run-node
       client '("raw" "djradio/recommend/v1" "{}")
       (lambda (data _err)
         (when (and data (egaf-live-p app))
           (funcall merge-pods (plist-get data :djRadios)))))
      (egaf-ncm-api--run-node
       client '("raw" "djradio/hot/v1" "{\"limit\":30}")
       (lambda (data _err)
         (when (and data (egaf-live-p app))
           (funcall merge-pods (plist-get data :djRadios))))))
    ;; 6. Hot artists
    (egaf-ncm-api--run-node
     client '("raw" "artist/list" "{\"type\":-1,\"area\":-1,\"limit\":24}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((arts (cl-loop for a in (plist-get data :artists)
                              collect (list :id (plist-get a :id)
                                            :name (or (plist-get a :name) "")
                                            :music-size (or (plist-get a :musicSize) 0)
                                            :album-size (or (plist-get a :albumSize) 0)
                                            :cover (egaf-ncm-api-thumb
                                                    (or (plist-get a :img1v1Url)
                                                        (plist-get a :picUrl))
                                                    240 240)))))
           (when arts (egaf-set app :artists arts))))))
    ;; 7. Local lossless downloads (+ batch cover & duration hydration via `play-ids')
    (egaf-ncm-api--run-node
     client '("downloads-list")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((dls (cl-loop for d in (plist-get data :downloads)
                             for i from 0
                             collect (list :id (plist-get d :id)
                                           :idx i
                                           :name (or (plist-get d :name) "")
                                           :subtitle ""
                                           :artist (or (plist-get d :artist) "")
                                           :album "本地无损 FLAC"
                                           :ms 0
                                           :duration-str "FLAC"
                                           :cover nil
                                           :cover-lg nil
                                           :vip nil
                                           :level (or (plist-get d :level) "lossless")
                                           :file (plist-get d :file)))))
           (egaf-set app :downloads dls)
           (let ((ids (delq nil (mapcar (lambda (d)
                                          (let ((id (plist-get d :id)))
                                            (when (and (numberp id) (> id 0))
                                              (format "%s" id))))
                                        (cl-subseq dls 0 (min 200 (length dls)))))))
             (when ids
               (egaf-ncm-api--run-node
                client (list "play-ids" (string-join ids ","))
                (lambda (meta _merr)
                  (when (and meta (egaf-live-p app))
                    (let ((by-id (make-hash-table :test #'equal)))
                      (dolist (ms (plist-get meta :songs))
                        (puthash (format "%s" (plist-get ms :id)) ms by-id))
                      (let ((cur-dls (egaf-untracked (egaf-get app :downloads))))
                        (egaf-set
                         app :downloads
                         (mapcar
                          (lambda (d)
                            (let ((m (gethash (format "%s" (plist-get d :id)) by-id)))
                              (if (null m) d
                                (let* ((ms (or (plist-get m :ms) 0))
                                       (cov (plist-get m :cover))
                                       (alb (plist-get m :album)))
                                  (append
                                   (list :cover (egaf-ncm-api-thumb cov 120 120)
                                         :cover-lg (egaf-ncm-api-thumb cov 420 420)
                                         :album (if (and (stringp alb) (not (string-empty-p alb)))
                                                    alb "本地无损 FLAC")
                                         :ms ms
                                         :duration-str (if (> ms 0)
                                                           (egaf-ncm-api-format-ms ms)
                                                         "FLAC"))
                                   d)))))
                          cur-dls)))))))))))))
    ;; 8. Account profile & personal playlists (real `session' + `w/nuser/account/get')
    (egaf-ncm-api--run-node
     client '("raw" "w/nuser/account/get" "{}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((prof (plist-get data :profile))
               (acct (plist-get data :account)))
           (if (and (listp prof) (plist-get prof :userId))
               (progn
                 (egaf-set app :account
                           (list :uid (plist-get prof :userId)
                                 :nickname (or (plist-get prof :nickname) "网易云用户")
                                 :vip (or (and (numberp (plist-get prof :vipType))
                                               (> (plist-get prof :vipType) 0))
                                          (and (listp acct)
                                               (numberp (plist-get acct :vipType))
                                               (> (plist-get acct :vipType) 0)))
                                 :avatar (egaf-ncm-api-thumb
                                          (plist-get prof :avatarUrl) 96 96)))
                 (egaf-ncm-api--load-personal client app (plist-get prof :userId)))
             (egaf-set app :account nil))))))))

(defun egaf-ncm-api--load-personal (client app &optional uid)
  "Load logged-in user's personal playlists (with covers) and liked song IDs."
  (let ((pl-args (if uid
                     (list "raw" "user/playlist"
                           (format "{\"uid\":%s,\"limit\":60,\"includeVideo\":true}" uid))
                   '("myplaylists"))))
    (egaf-ncm-api--run-node
     client pl-args
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let ((pls (cl-loop for p in (or (plist-get data :playlist)
                                          (plist-get data :playlists)
                                          data)
                             when (and (listp p) (plist-get p :id))
                             collect (list :id (plist-get p :id)
                                           :name (or (plist-get p :name) "")
                                           :description (or (plist-get p :description) "")
                                           :track-count (or (plist-get p :count)
                                                            (plist-get p :trackCount) 0)
                                           :sub (or (eq (plist-get p :subscribed) t)
                                                    (eq (plist-get p :sub) t)
                                                    (and uid (plist-get p :userId)
                                                         (not (egaf-ncm-api--id-equal
                                                               uid (plist-get p :userId)))))
                                           :special-type (or (plist-get p :specialType)
                                                             (plist-get p :special) 0)
                                           :cover (egaf-ncm-api-thumb
                                                   (or (plist-get p :cover)
                                                       (plist-get p :coverImgUrl))
                                                   320 320)
                                           :cover-sm (egaf-ncm-api-thumb
                                                      (or (plist-get p :cover)
                                                          (plist-get p :coverImgUrl))
                                                      80 80)))))
           (when pls (egaf-set app :my-playlists pls)))))))
  (egaf-ncm-api--run-node
   client '("liked-ids")
   (lambda (data err)
     (when (and (null err) data (egaf-live-p app))
       (let ((ids (cond
                   ((and (listp data) (plist-member data :ids))
                    (plist-get data :ids))
                   ((and (listp data) (or (null data) (numberp (car data))))
                    data)
                   (t nil))))
         (egaf-set app :liked-ids (if (listp ids) ids nil)))))))

;;;; Detail, Search & Lyrics Loaders

(defun egaf-ncm-api--load-artist-albums (client app artist-id &optional gen)
  "Fetch albums for numeric ARTIST-ID into `:artist-albums'."
  (when (and artist-id (string-match-p "\\`[0-9]+\\'" (format "%s" artist-id)))
    (let ((req-gen (or gen (egaf-ncm-client-detail-gen client))))
      (egaf-ncm-api--run-node
       client (list "raw" (format "artist/albums/%s" artist-id)
                    "{\"limit\":30,\"offset\":0,\"total\":true}")
       (lambda (data _err)
         (when (and data (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-detail-gen client)))
           (let ((albs (mapcar #'egaf-ncm-api--norm-album
                               (plist-get data :hotAlbums))))
             (egaf-set app :artist-albums albs))))))))

(defun egaf-ncm-api-load-collection (client app kind id title &optional cover subtitle)
  "Load a track collection into APP's `:detail' view.
KIND is `playlist', `album', `artist', `podcast', `daily', `liked', or `recent'."
  (let ((req-gen (cl-incf (egaf-ncm-client-detail-gen client))))
    (egaf-batch
      (egaf-set app :detail-tab 'songs)
      (egaf-set app :artist-albums nil)
      (egaf-set app :detail (list :kind kind :id id :title title
                                  :cover cover :subtitle (or subtitle "")
                                  :description ""
                                  :songs nil :loading t)))
    (if (egaf-ncm-api--mock-p)
        (egaf-batch
          (when (eq kind 'artist)
            (egaf-set app :artist-albums (egaf-ncm-api--mock-albums)))
          (when (eq kind 'artist)
            (egaf-set app :artist-desc
                      (list :brief "华语流行乐坛极具辨识度的实力唱作歌手，代表作品横跨摇滚、抒情与电子流行。"
                            :sections (list (cons "艺术风格" "声线冷冽通透，兼具情绪张力与现场爆发力，专辑制作精良。")
                                            (cons "代表成就" "多次获得金曲奖最佳女歌手及年度专辑提名。"))))
            (egaf-set app :artist-followed nil))
          (egaf-set app :detail (list :kind kind :id id :title title
                                      :cover cover :subtitle (or subtitle "共 5 首歌曲")
                                      :description ""
                                      :songs (egaf-ncm-api--mock-songs)
                                      :loading nil)))
      (let* ((id-str (when id (format "%s" id)))
             (num-id-p (and id-str (string-match-p "\\`[0-9]+\\'" id-str)))
             (args (pcase kind
                     ('playlist (list "playlist" (or id-str title)))
                     ('album    (if num-id-p
                                    (list "raw" (format "v1/album/%s" id-str) "{}")
                                  (list "album" (or id-str title))))
                     ('artist   (list "artist"   (or id-str title)))
                     ('podcast  (list "podcast"  (or id-str title) "--limit" "30"))
                     ('daily    '("daily" "--limit" "40"))
                     ('liked    '("liked"))
                     ('recent   '("recent"))
                     ('fm       '("fm"))
                     (_         (list "playlist" (or id-str title))))))
        (when (and (eq kind 'artist) num-id-p)
          (egaf-ncm-api--load-artist-albums client app id-str req-gen)
          (egaf-ncm-api--load-artist-desc client app id-str req-gen))
        (egaf-ncm-api--run-node
         client args
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (= req-gen (egaf-ncm-client-detail-gen client)))
             (if (or err (null data))
                 (egaf-set app :detail
                           (list :kind kind :id id :title title
                                 :cover cover
                                 :subtitle (or subtitle "")
                                 :description ""
                                 :error (if (memq kind '(daily liked recent fm))
                                            "需要登录网易云账号（点击右上角「登录」）"
                                          (or err "加载失败"))
                                 :songs nil :loading nil))
               (let* ((alb-meta (and (eq kind 'album) (listp (plist-get data :album))
                                     (plist-get data :album)))
                      (raw-songs (or (plist-get data :songs)
                                     (plist-get data :data)
                                     (and (listp data) (listp (car data)) data)))
                      (songs (cl-loop for s in raw-songs
                                      for i from 0
                                      when (and (listp s) (plist-get s :id))
                                      collect (egaf-ncm-api--norm-song s i)))
                      (resolved-id (or id (plist-get data :id)
                                       (and alb-meta (plist-get alb-meta :id))))
                      (resolved-cover (or cover
                                          (and alb-meta
                                               (egaf-ncm-api-thumb
                                                (plist-get alb-meta :picUrl) 420 420))
                                          (and (car songs) (plist-get (car songs) :cover-lg))))
                      (resolved-title (or (and alb-meta (plist-get alb-meta :name))
                                          (plist-get data :name)
                                          title))
                      (resolved-desc (or (and (stringp (plist-get data :description))
                                              (plist-get data :description))
                                         (and alb-meta (stringp (plist-get alb-meta :description))
                                              (plist-get alb-meta :description))
                                         ""))
                      (resolved-sub
                       (or (and (stringp subtitle) (not (string-empty-p subtitle)) subtitle)
                           (when alb-meta
                             (let* ((norm-a (egaf-ncm-api--norm-album alb-meta))
                                    (yr (plist-get norm-a :year))
                                    (ar (plist-get norm-a :artist)))
                               (string-join
                                (delq nil (list (unless (string-empty-p ar) ar)
                                                (when (and yr (> yr 0)) (format "%d年" yr))
                                                (format "共 %d 首" (length songs))))
                                " · ")))
                           (format "共 %d 首歌曲" (length songs)))))
                 (when (and (eq kind 'artist) (not num-id-p) resolved-id)
                   (egaf-ncm-api--load-artist-albums client app resolved-id req-gen)
                   (egaf-ncm-api--load-artist-desc client app resolved-id req-gen))
                 (egaf-set app :detail
                           (list :kind kind :id resolved-id
                                 :title resolved-title
                                 :cover resolved-cover
                                 :subtitle resolved-sub
                                 :description resolved-desc
                                 :songs songs
                                 :loading nil)))))))))))

(defun egaf-ncm-api-load-fm (client app)
  "Load Personal FM tracks (falls back to personalized new songs if not logged in)."
  (if (egaf-ncm-api--mock-p)
      (egaf-set app :fm-songs (egaf-ncm-api--mock-songs))
    (egaf-ncm-api--run-node
     client '("fm" "--limit" "12")
     (lambda (data err)
       (when (egaf-live-p app)
         (let* ((raw (and (null err) (or (plist-get data :songs) data)))
                (songs (when (and (consp raw) (listp (car raw)))
                         (cl-loop for s in raw
                                  for i from 0
                                  when (plist-get s :id)
                                  collect (egaf-ncm-api--norm-song s i)))))
           (egaf-set app :fm-songs
                     (or songs
                         (egaf-untracked (egaf-get app :new-songs))
                         (egaf-untracked (egaf-get app :queue))))))))))

(defun egaf-ncm-api-fm-ensure-more (client app cur-idx)
  "Seamlessly append fresh Personal FM tracks when CUR-IDX nears end of pool."
  (let ((pool (egaf-untracked (egaf-get app :fm-songs))))
    (when (and (consp pool)
               (<= (- (length pool) (or cur-idx 0)) 2)
               (not (egaf-ncm-client-fm-fetching client)))
      (if (egaf-ncm-api--mock-p)
          (let ((extra (mapcar (lambda (s)
                                 (let ((copy (copy-sequence s)))
                                   (plist-put copy :id (+ (plist-get s :id) 900000))))
                               (cl-subseq (egaf-ncm-api--mock-songs) 0 3))))
            (egaf-set app :fm-songs (append pool extra)))
        (setf (egaf-ncm-client-fm-fetching client) t)
        (egaf-ncm-api--run-node
         client '("fm" "--limit" "12")
         (lambda (data err)
           (setf (egaf-ncm-client-fm-fetching client) nil)
           (when (and (null err) data (egaf-live-p app))
             (let* ((cur (egaf-untracked (egaf-get app :fm-songs)))
                    (seen (make-hash-table :test #'equal))
                    (added nil))
               (dolist (s cur)
                 (puthash (format "%s" (plist-get s :id)) t seen))
               (dolist (r (or (plist-get data :songs) (and (listp data) data)))
                 (let ((rid (and (listp r) (plist-get r :id))))
                   (when (and rid (not (gethash (format "%s" rid) seen)))
                     (puthash (format "%s" rid) t seen)
                     (push (egaf-ncm-api--norm-song r (+ (length cur) (length added))) added))))
               (when added
                 (let ((fresh (nreverse added)))
                   (egaf-set app :fm-songs (append cur fresh))
                   (when (egaf-ncm-client-fm-active client)
                     (let ((q (egaf-untracked (egaf-get app :queue))))
                       (egaf-set app :queue (append q fresh))
                       (egaf-ncm-api--run-node
                        client (list "player-add-ids"
                                     (mapconcat (lambda (s) (format "%s" (plist-get s :id)))
                                                fresh ","))
                        #'ignore)))))))))))))

(defun egaf-ncm-api--load-artist-desc (client app artist-id &optional gen)
  "Load biography and introduction sections for ARTIST-ID via `artist/desc'."
  (let ((req-gen (or gen (egaf-ncm-client-detail-gen client)))
        (followed (cl-some (lambda (a)
                             (egaf-ncm-api--id-equal (plist-get a :id) artist-id))
                           (egaf-untracked (egaf-get app :my-artists)))))
    (egaf-batch
      (egaf-set app :artist-desc nil)
      (egaf-set app :artist-followed (not (null followed))))
    (unless (egaf-ncm-api--mock-p)
      (egaf-ncm-api--run-node
       client (list "raw" "artist/introduction" (json-encode `((id . ,artist-id))))
       (lambda (data _err)
         (when (and data (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-detail-gen client)))
           (let* ((brief (or (plist-get data :briefDesc) ""))
                  (intros (cl-loop for sec in (plist-get data :introduction)
                                   when (and (listp sec) (plist-get sec :ti))
                                   collect (cons (plist-get sec :ti)
                                                 (or (plist-get sec :txt) "")))))
             (egaf-set app :artist-desc (list :brief brief :sections intros)))))))))

(defun egaf-ncm-api-toggle-follow-artist (client app artist-id name cover followed-p)
  "Follow or unfollow ARTIST-ID via `artist/sub' or `artist/unsub'."
  (when artist-id
    (let ((apply-local
           (lambda ()
             (let ((arts (egaf-untracked (egaf-get app :my-artists))))
               (egaf-batch
                 (egaf-set app :artist-followed (not followed-p))
                 (egaf-set app :my-artists
                           (if followed-p
                               (cl-remove artist-id arts
                                          :key (lambda (a) (plist-get a :id))
                                          :test #'egaf-ncm-api--id-equal)
                             (cons (list :id artist-id :name (or name "歌手")
                                         :music-size 0 :album-size 0 :cover cover)
                                   arts))))))))
      (if (egaf-ncm-api--mock-p)
          (progn
            (funcall apply-local)
            (egaf-ncm-api-notify app (if followed-p "已取消关注歌手" "已关注歌手") 'success 1.8))
        (let ((ep (if followed-p "artist/unsub" "artist/sub"))
              (payload (json-encode `((artistId . ,artist-id)
                                      (artistIds . ,(format "[%s]" artist-id))))))
          (egaf-ncm-api--run-node
           client (list "raw" ep payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (if (or err (not (equal (plist-get data :code) 200)))
                   (egaf-ncm-api-notify app "关注操作需要登录网易云账号" 'warning 2.2)
                 (funcall apply-local)
                 (egaf-ncm-api-notify app (if followed-p "已取消关注歌手" "已关注歌手")
                                          'success 1.8))))))))))

(defun egaf-ncm-api-load-collections (client app)
  "Load subscribed albums, followed artists, and subscribed podcasts (`我的收藏')."
  (if (egaf-ncm-api--mock-p)
      (let ((hm (egaf-ncm-api--mock-home-data)))
        (egaf-batch
          (egaf-set app :my-albums (egaf-ncm-api--mock-albums))
          (egaf-set app :my-artists (plist-get hm :artists))
          (egaf-set app :my-podcasts (plist-get hm :podcasts))
          (egaf-set app :collections-loading nil)))
    (egaf-set app :collections-loading t)
    (egaf-ncm-api--run-node
     client '("raw" "album/sublist" "{\"limit\":60,\"offset\":0,\"total\":true}")
     (lambda (data _err)
       (when (egaf-live-p app)
         (let ((albs (when (listp (plist-get data :data))
                       (mapcar #'egaf-ncm-api--norm-album (plist-get data :data)))))
           (egaf-batch
             (egaf-set app :my-albums albs)
             (egaf-set app :collections-loading nil))))))
    (egaf-ncm-api--run-node
     client '("raw" "artist/sublist" "{\"limit\":60,\"offset\":0,\"total\":true}")
     (lambda (data _err)
       (when (egaf-live-p app)
         (let ((arts (when (listp (plist-get data :data))
                       (cl-loop for a in (plist-get data :data)
                                collect (list :id (plist-get a :id)
                                              :name (or (plist-get a :name) "")
                                              :music-size (or (plist-get a :musicSize) 0)
                                              :album-size (or (plist-get a :albumSize) 0)
                                              :cover (egaf-ncm-api-thumb
                                                      (or (plist-get a :img1v1Url)
                                                          (plist-get a :picUrl))
                                                      240 240))))))
           (egaf-set app :my-artists arts)))))
    (egaf-ncm-api--run-node
     client '("raw" "djradio/get/subed" "{\"limit\":60,\"offset\":0,\"total\":true}")
     (lambda (data _err)
       (when (egaf-live-p app)
         (let ((pods (when (listp (plist-get data :djRadios))
                       (cl-loop for d in (plist-get data :djRadios)
                                collect (list :id (plist-get d :id)
                                              :name (or (plist-get d :name) "")
                                              :category (or (plist-get d :category) "播客")
                                              :dj (or (and (listp (plist-get d :dj))
                                                           (plist-get (plist-get d :dj) :nickname))
                                                      "")
                                              :play-count (or (plist-get d :subCount) 0)
                                              :episodes (or (plist-get d :programCount) 0)
                                              :cover (egaf-ncm-api-thumb
                                                      (plist-get d :picUrl) 260 260))))))
           (egaf-set app :my-podcasts pods)))))))

(defun egaf-ncm-api-load-rank (client app)
  "Load logged-in user's weekly & all-time listening rank (`v1/play/record')."
  (let* ((acct (egaf-untracked (egaf-get app :account)))
         (uid (and acct (plist-get acct :uid))))
    (cond
     ((egaf-ncm-api--mock-p)
      (let* ((songs (egaf-ncm-api--mock-songs))
             (week (cl-loop for s in songs for i from 0
                            collect (append s (list :play-count (- 24 (* i 4))
                                                    :score (- 100 (* i 16))))))
             (all (cl-loop for s in (reverse songs) for i from 0
                           collect (append s (list :play-count (- 180 (* i 25))
                                                   :score (- 100 (* i 14)))))))
        (egaf-batch
          (egaf-set app :rank-week week)
          (egaf-set app :rank-all all)
          (egaf-set app :rank-loading nil))))
     ((null uid)
      (egaf-set app :rank-loading nil)
      (egaf-ncm-api-notify app "听歌排行需要先登录网易云账号" 'warning 2.2))
     (t
      (egaf-set app :rank-loading t)
      (dolist (pair '((1 :weekData :rank-week) (0 :allData :rank-all)))
        (let ((rtype (nth 0 pair))
              (dkey (nth 1 pair))
              (skey (nth 2 pair)))
          (egaf-ncm-api--run-node
           client (list "raw" "v1/play/record" (json-encode `((uid . ,uid) (type . ,rtype))))
           (lambda (data _err)
             (when (egaf-live-p app)
               (let* ((raw (and (listp data) (plist-get data dkey)))
                      (items (cl-loop for entry in raw
                                      for i from 0
                                      for song = (and (listp entry) (plist-get entry :song))
                                      when (and (listp song) (plist-get song :id))
                                      collect (append
                                               (egaf-ncm-api--norm-song song i)
                                               (list :play-count (or (plist-get entry :playCount) 0)
                                                     :score (or (plist-get entry :score) 0))))))
                 (egaf-batch
                   (egaf-set app skey items)
                   (egaf-set app :rank-loading nil))))))))))))

(defun egaf-ncm-api-logout (client app)
  "Sign out of current NetEase account, clearing local cookie and personal data."
  (egaf-ncm-api-clear-cache client)
  (setq egaf-ncm-api--cookie-cache nil)
  (unless (egaf-ncm-api--mock-p)
    (egaf-ncm-api--stop-worker client)
    (let ((cfg-path (expand-file-name "config.json" (egaf-ncm-api--local-dir))))
      (when (file-readable-p cfg-path)
        (condition-case nil
            (let ((raw (let ((coding-system-for-read 'utf-8))
                         (with-temp-buffer
                           (insert-file-contents cfg-path)
                           (json-parse-buffer :object-type 'hash-table
                                              :array-type 'array
                                              :null-object :null
                                              :false-object :false)))))
              (when (hash-table-p raw)
                (remhash "cookie" raw)
                (egaf-ncm-api--write-json-file cfg-path raw #o600)))
          (error nil)))))
  (egaf-batch
    (egaf-set app :account nil)
    (egaf-set app :my-playlists nil)
    (egaf-set app :liked-ids nil)
    (egaf-set app :my-albums nil)
    (egaf-set app :my-artists nil)
    (egaf-set app :my-podcasts nil)
    (egaf-set app :rank-week nil)
    (egaf-set app :rank-all nil)
    (egaf-set app :search-loading nil)
    (egaf-set app :comments-loading nil)
    (egaf-set app :collections-loading nil)
    (egaf-set app :rank-loading nil)
    (egaf-set app :download-progress nil)
    (egaf-set app :nav 'home))
  (egaf-ncm-api-notify app "已退出登录" 'info 2.0))

;;;; Playlist Management (Create / Delete / Add & Remove Track / Subscribe)

(defun egaf-ncm-api-create-playlist (client app name)
  "Create a new user playlist named NAME."
  (let ((trim (string-trim (or name ""))))
    (if (string-empty-p trim)
        (egaf-ncm-api-notify app "请输入歌单名称" 'warning 1.8)
      (if (egaf-ncm-api--mock-p)
          (let* ((pls (egaf-untracked (egaf-get app :my-playlists)))
                 (new-pl (list :id (+ 990000 (length pls)) :name trim :track-count 0
                               :sub nil :special-type 0 :cover nil :cover-sm nil)))
            (egaf-batch
              (egaf-set app :my-playlists (cons new-pl pls))
              (egaf-set app :create-pl-open nil)
              (egaf-set app :create-pl-name ""))
            (egaf-ncm-api-notify app (format "已创建歌单「%s」" trim) 'success 2.0))
        (let ((payload (json-encode `((name . ,trim) (privacy . "0") (type . "NORMAL")))))
          (egaf-ncm-api--run-node
           client (list "raw" "playlist/create" payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (if (or err (not (equal (plist-get data :code) 200)))
                   (egaf-ncm-api-notify
                    app (format "创建失败：%s" (or (plist-get data :message) err "需要登录"))
                    'danger 2.6)
                 (egaf-batch
                   (egaf-set app :create-pl-open nil)
                   (egaf-set app :create-pl-name ""))
                 (egaf-ncm-api-notify app (format "已创建歌单「%s」" trim) 'success 2.2)
                 (let ((acct (egaf-untracked (egaf-get app :account))))
                   (egaf-ncm-api--load-personal client app (and acct (plist-get acct :uid)))))))))))))

(defun egaf-ncm-api-delete-playlist (client app playlist-id title)
  "Delete user-owned playlist PLAYLIST-ID."
  (when playlist-id
    (let ((drop-local
           (lambda ()
             (let ((pls (egaf-untracked (egaf-get app :my-playlists))))
               (egaf-set app :my-playlists
                         (cl-remove playlist-id pls
                                    :key (lambda (p) (plist-get p :id))
                                    :test #'egaf-ncm-api--id-equal)))
             (let ((det (egaf-untracked (egaf-get app :detail))))
               (when (and det (egaf-ncm-api--id-equal (plist-get det :id) playlist-id))
                 (egaf-set app :nav 'home))))))
      (if (egaf-ncm-api--mock-p)
          (progn
            (funcall drop-local)
            (egaf-ncm-api-notify app (format "已删除歌单「%s」" (or title "")) 'success 2.0))
        (let ((payload (json-encode `((ids . ,(format "[%s]" playlist-id))))))
          (egaf-ncm-api--run-node
           client (list "raw" "playlist/remove" payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (if (or err (not (equal (plist-get data :code) 200)))
                   (egaf-ncm-api-notify app "删除歌单失败（仅支持删除自己创建的歌单）" 'danger 2.6)
                 (funcall drop-local)
                 (egaf-ncm-api-notify app (format "已删除歌单「%s」" (or title "")) 'success 2.0))))))))))

(defun egaf-ncm-api-update-playlist (client app playlist-id name desc)
  "Rename and update description of user-owned playlist PLAYLIST-ID."
  (let ((trim-name (string-trim (or name "")))
        (trim-desc (string-trim (or desc ""))))
    (if (string-empty-p trim-name)
        (egaf-ncm-api-notify app "歌单名称不能为空" 'warning 1.8)
      (let ((apply-local
             (lambda ()
               (let ((pls (mapcar
                           (lambda (p)
                             (if (egaf-ncm-api--id-equal (plist-get p :id) playlist-id)
                                 (let ((cp (copy-sequence p)))
                                   (plist-put cp :name trim-name)
                                   (unless (string-empty-p trim-desc)
                                     (plist-put cp :description trim-desc))
                                   cp)
                               p))
                           (egaf-untracked (egaf-get app :my-playlists))))
                     (det (egaf-untracked (egaf-get app :detail))))
                 (egaf-batch
                   (egaf-set app :my-playlists pls)
                   (when (and det (egaf-ncm-api--id-equal (plist-get det :id) playlist-id))
                     (let ((cp (copy-sequence det)))
                       (plist-put cp :title trim-name)
                       (unless (string-empty-p trim-desc)
                         (plist-put cp :description trim-desc)
                         (plist-put cp :subtitle trim-desc))
                       (egaf-set app :detail cp)))
                   (egaf-set app :edit-pl-open nil))))))
        (if (egaf-ncm-api--mock-p)
            (progn
              (funcall apply-local)
              (egaf-ncm-api-notify app (format "歌单已更新为「%s」" trim-name) 'success 2.0))
          (egaf-ncm-api--run-node
           client (list "raw" "playlist/name/update"
                        (json-encode `((id . ,playlist-id) (name . ,trim-name))))
           (lambda (data err)
             (when (egaf-live-p app)
               (if (or err (not (equal (plist-get data :code) 200)))
                   (egaf-ncm-api-notify app "更新歌单名称失败" 'danger 2.4)
                 (funcall apply-local)
                 (egaf-ncm-api-notify app (format "歌单已更新为「%s」" trim-name) 'success 2.0)
                 (unless (string-empty-p trim-desc)
                   (egaf-ncm-api--run-node
                    client (list "raw" "playlist/desc/update"
                                 (json-encode `((id . ,playlist-id) (desc . ,trim-desc))))
                    #'ignore)))))))))))

(defun egaf-ncm-api--write-code (data)
  "Extract NetEase write response code from DATA, prioritizing `:code'."
  (and (listp data) (or (plist-get data :code) (plist-get data :status))))

(defun egaf-ncm-api-playlist-add-songs (client app playlist-id playlist-name songs &optional on-error)
  "Batch-add SONGS list to user-owned playlist PLAYLIST-ID."
  (when (and playlist-id (consp songs))
    (let* ((ids (delq nil (mapcar (lambda (s) (plist-get s :id)) songs)))
           (n (length ids)))
      (egaf-batch
        (egaf-set app :collect-song nil)
        (egaf-set app :collect-batch-songs nil))
      (when (> n 0)
        (if (egaf-ncm-api--mock-p)
            (egaf-ncm-api-notify
             app (format "已批量收藏 %d 首歌曲到「%s」" n (or playlist-name "歌单")) 'success 2.2)
          (let ((payload (json-encode `((op . "add")
                                        (pid . ,playlist-id)
                                        (trackIds . ,(format "[%s]" (mapconcat (lambda (x) (format "%s" x)) ids ",")))
                                        (imme . "true")))))
            (egaf-ncm-api--run-node
             client (list "raw" "playlist/manipulate/tracks" payload)
             (lambda (data err)
               (when (egaf-live-p app)
                 (let ((code (egaf-ncm-api--write-code data)))
                   (if (or err (null data) (not (memq code '(200 502))))
                       (progn
                         (when (functionp on-error) (funcall on-error (or err "批量收藏失败")))
                         (egaf-ncm-api-notify app "批量收藏失败，请检查登录状态" 'danger 2.4))
                     (egaf-ncm-api-notify
                      app (format "已批量收藏 %d 首歌曲到「%s」" n (or playlist-name "")) 'success 2.2)
                     (let ((acct (egaf-untracked (egaf-get app :account))))
                       (egaf-ncm-api--load-personal client app (and acct (plist-get acct :uid)))))))))))))))

(defun egaf-ncm-api-playlist-add-song (client app playlist-id playlist-name song)
  "Add SONG to user-owned playlist PLAYLIST-ID."
  (when (and playlist-id song)
    (let ((sid (plist-get song :id))
          (sname (or (plist-get song :name) "歌曲")))
      (egaf-set app :collect-song nil)
      (if (egaf-ncm-api--mock-p)
          (egaf-ncm-api-notify
           app (format "已收藏「%s」到「%s」" sname (or playlist-name "歌单")) 'success 2.0)
        (let ((payload (json-encode `((op . "add")
                                      (pid . ,playlist-id)
                                      (trackIds . ,(format "[%s]" sid))
                                      (imme . "true")))))
          (egaf-ncm-api--run-node
           client (list "raw" "playlist/manipulate/tracks" payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (let ((code (egaf-ncm-api--write-code data)))
                 (if (or err (null data) (not (memq code '(200 502))))
                     (egaf-ncm-api-notify app "收藏到歌单失败，请检查登录状态" 'danger 2.4)
                   (egaf-ncm-api-notify
                    app (if (equal code 502)
                            (format "「%s」已在歌单「%s」中" sname (or playlist-name ""))
                          (format "已收藏「%s」到「%s」" sname (or playlist-name "")))
                    'success 2.0)
                   (let ((acct (egaf-untracked (egaf-get app :account))))
                     (egaf-ncm-api--load-personal client app (and acct (plist-get acct :uid))))))))))))))

(defun egaf-ncm-api-playlist-remove-song (client app playlist-id song)
  "Remove SONG from user-owned playlist PLAYLIST-ID."
  (when (and playlist-id song)
    (let* ((sid (plist-get song :id))
           (det (egaf-untracked (egaf-get app :detail)))
           (prev-songs (and det (plist-get det :songs))))
      (when (and det (egaf-ncm-api--id-equal (plist-get det :id) playlist-id))
        (let ((next-songs (cl-remove sid prev-songs
                                     :key (lambda (s) (plist-get s :id))
                                     :test #'egaf-ncm-api--id-equal)))
          (egaf-set app :detail
                    (plist-put (copy-sequence det) :songs next-songs))))
      (if (egaf-ncm-api--mock-p)
          (egaf-ncm-api-notify app (format "已从歌单移除「%s」" (plist-get song :name)) 'success 1.8)
        (let ((payload (json-encode `((op . "del")
                                      (pid . ,playlist-id)
                                      (trackIds . ,(format "[%s]" sid))
                                      (imme . "true")))))
          (egaf-ncm-api--run-node
           client (list "raw" "playlist/manipulate/tracks" payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (let ((code (egaf-ncm-api--write-code data)))
                 (if (or err (null data) (not (equal code 200)))
                     (progn
                       (let ((cur-det (egaf-untracked (egaf-get app :detail))))
                         (when (and cur-det det
                                    (egaf-ncm-api--id-equal (plist-get cur-det :id) playlist-id))
                           (egaf-set app :detail det)))
                       (egaf-ncm-api-notify app "移除歌曲失败" 'danger 2.2))
                   (egaf-ncm-api-notify app (format "已从歌单移除「%s」" (plist-get song :name))
                                            'success 1.8)))))))))))

(defun egaf-ncm-api-playlist-remove-songs (client app playlist-id songs &optional on-error)
  "Batch-remove SONGS list from user-owned playlist PLAYLIST-ID."
  (when (and playlist-id (consp songs))
    (let* ((ids (delq nil (mapcar (lambda (s) (plist-get s :id)) songs)))
           (n (length ids)))
      (when (> n 0)
        (if (egaf-ncm-api--mock-p)
            (egaf-ncm-api-notify
             app (format "已从歌单批量移除 %d 首歌曲" n) 'success 1.8)
          (let ((payload (json-encode
                          `((op . "del")
                            (pid . ,playlist-id)
                            (trackIds . ,(format "[%s]"
                                                 (mapconcat (lambda (x) (format "%s" x))
                                                            ids ",")))
                            (imme . "true")))))
            (egaf-ncm-api--run-node
             client (list "raw" "playlist/manipulate/tracks" payload)
             (lambda (data err)
               (when (egaf-live-p app)
                 (let ((code (egaf-ncm-api--write-code data)))
                   (if (or err (null data) (not (equal code 200)))
                       (progn
                         (when (functionp on-error) (funcall on-error (or err "批量移除歌曲失败")))
                         (egaf-ncm-api-notify app "批量移除歌曲失败，已回滚" 'danger 2.4))
                     (egaf-ncm-api-notify
                      app (format "已从歌单批量移除 %d 首歌曲" n) 'success 1.8))))))))))))

(defun egaf-ncm-api-playlist-reorder-songs (client app playlist-id songs &optional on-error)
  "Sync reordered SONGS track sequence to user-owned playlist PLAYLIST-ID."
  (when (and playlist-id (consp songs))
    (let ((ids (delq nil (mapcar (lambda (s) (plist-get s :id)) songs))))
      (when (> (length ids) 1)
        (if (egaf-ncm-api--mock-p)
            (egaf-ncm-api-notify app "已同步歌单曲目顺序" 'success 1.6)
          (let ((payload (json-encode
                          `((pid . ,playlist-id)
                            (ids . ,(format "[%s]"
                                            (mapconcat (lambda (x) (format "%s" x))
                                                       ids ",")))))))
            (egaf-ncm-api--run-node
             client (list "raw" "song/order/update" payload)
             (lambda (data err)
               (when (egaf-live-p app)
                 (let ((code (egaf-ncm-api--write-code data)))
                   (if (or err (null data) (not (equal code 200)))
                       (progn
                         (when (functionp on-error) (funcall on-error (or err "同步歌单顺序失败")))
                         (egaf-ncm-api-notify app "同步歌单顺序失败，已回滚" 'warning 2.4))
                     (egaf-ncm-api-notify app "已同步歌单曲目顺序" 'success 1.8))))))))))))

(defun egaf-ncm-api-toggle-subscribe-playlist (client app playlist-id subscribed-p &optional meta)
  "Subscribe or unsubscribe public playlist PLAYLIST-ID."
  (when playlist-id
    (let ((apply-local
           (lambda ()
             (let ((pls (egaf-untracked (egaf-get app :my-playlists))))
               (if subscribed-p
                   (egaf-set app :my-playlists
                             (cl-remove playlist-id pls
                                        :key (lambda (p) (plist-get p :id))
                                        :test #'egaf-ncm-api--id-equal))
                 (let ((entry (list :id playlist-id
                                    :name (or (plist-get meta :title) (plist-get meta :name) "收藏歌单")
                                    :track-count (length (plist-get meta :songs))
                                    :sub t :special-type 0
                                    :cover (plist-get meta :cover)
                                    :cover-sm (plist-get meta :cover))))
                   (egaf-set app :my-playlists (append pls (list entry)))))))))
      (if (egaf-ncm-api--mock-p)
          (progn
            (funcall apply-local)
            (egaf-ncm-api-notify app (if subscribed-p "已取消收藏歌单" "已收藏歌单") 'success 1.8))
        (let ((ep (if subscribed-p "playlist/unsubscribe" "playlist/subscribe"))
              (payload (json-encode `((id . ,playlist-id)))))
          (egaf-ncm-api--run-node
           client (list "raw" ep payload)
           (lambda (data err)
             (when (egaf-live-p app)
               (if (or err (not (equal (plist-get data :code) 200)))
                   (egaf-ncm-api-notify app "操作失败，请先登录网易云账号" 'warning 2.2)
                 (funcall apply-local)
                 (egaf-ncm-api-notify app (if subscribed-p "已取消收藏歌单" "已收藏歌单")
                                          'success 1.8)
                 (let ((acct (egaf-untracked (egaf-get app :account))))
                   (egaf-ncm-api--load-personal client app (and acct (plist-get acct :uid)))))))))))))

;;;; Song Comments (Hot + Paginated Latest + Like + Post)

(defun egaf-ncm-api-load-comments (client app song &optional append-p)
  "Load hot and paginated latest comments for SONG into the comments drawer."
  (when (and song (plist-get song :id))
    (let* ((sid (plist-get song :id))
           (cur-off (or (egaf-untracked (egaf-get app :comments-offset)) 0))
           (cur-more (egaf-untracked (egaf-get app :comments-more)))
           (cur-loading (egaf-untracked (egaf-get app :comments-loading))))
      (unless (and append-p (or (not cur-more) cur-loading))
        (let ((next-off (if append-p (+ cur-off 20) 0))
              (req-gen (if append-p
                           (egaf-ncm-client-comments-gen client)
                         (cl-incf (egaf-ncm-client-comments-gen client)))))
          (if append-p
              (egaf-set app :comments-loading t)
            (egaf-scroll-to app 'ncm-cmt-scroll 0.0 nil)
            (egaf-batch
              (egaf-set app :comments-open t)
              (egaf-set app :queue-open nil)
              (egaf-set app :comments-song song)
              (egaf-set app :comment-reply-target nil)
              (egaf-set app :comments-hot nil)
              (egaf-set app :comments-list nil)
              (egaf-set app :comments-total 0)
              (egaf-set app :comments-offset 0)
              (egaf-set app :comments-more nil)
              (egaf-set app :comments-error nil)
              (egaf-set app :comments-loading t)))
          (if (egaf-ncm-api--mock-p)
              (let ((mc (egaf-ncm-api--mock-comments)))
                (egaf-batch
                  (unless append-p (egaf-set app :comments-hot (car mc)))
                  (egaf-set app :comments-list
                            (if append-p
                                (append (egaf-untracked (egaf-get app :comments-list))
                                        (list (list :id 9099 :content "分页加载的更多乐评内容。"
                                                    :time-str "1 小时前" :liked-count 3 :liked nil
                                                    :user-name "分页测试用户" :user-avatar nil)))
                              (cdr mc)))
                  (egaf-set app :comments-total 128)
                  (egaf-set app :comments-offset next-off)
                  (egaf-set app :comments-more (not append-p))
                  (egaf-set app :comments-loading nil)))
            (let ((ep (format "v1/resource/comments/R_SO_4_%s" sid))
                  (payload (json-encode `((limit . 20) (offset . ,next-off)))))
              (egaf-ncm-api--run-node
               client (list "raw" ep payload)
               (lambda (data err)
                 (when (and (egaf-live-p app)
                            (= req-gen (egaf-ncm-client-comments-gen client))
                            (egaf-ncm-api--id-equal
                             sid (plist-get (egaf-untracked (egaf-get app :comments-song)) :id)))
                   (if (or err (null data))
                       (egaf-batch
                         (egaf-set app :comments-error (or err "评论加载失败"))
                         (egaf-set app :comments-loading nil))
                     (let* ((hots (unless append-p
                                    (mapcar #'egaf-ncm-api--norm-comment
                                            (plist-get data :hotComments))))
                            (latest (mapcar #'egaf-ncm-api--norm-comment
                                            (plist-get data :comments)))
                            (prev (and append-p (egaf-untracked (egaf-get app :comments-list))))
                            (total (or (plist-get data :total) (length latest)))
                            (more (eq (plist-get data :more) t)))
                       (egaf-batch
                         (unless append-p (egaf-set app :comments-hot hots))
                         (egaf-set app :comments-list (if append-p (append prev latest) latest))
                         (egaf-set app :comments-total total)
                         (egaf-set app :comments-offset next-off)
                         (egaf-set app :comments-more more)
                         (egaf-set app :comments-error nil)
                         (egaf-set app :comments-loading nil))))))))))))))

(defun egaf-ncm-api--toggle-comment-in (lst cid new-liked delta)
  "Return copy of comment list LST with comment CID toggled by DELTA."
  (mapcar (lambda (c)
            (if (egaf-ncm-api--id-equal (plist-get c :id) cid)
                (let ((cp (copy-sequence c)))
                  (plist-put cp :liked new-liked)
                  (plist-put cp :liked-count (max 0 (+ (or (plist-get cp :liked-count) 0) delta)))
                  cp)
              c))
          lst))

(defun egaf-ncm-api-like-comment (client app song-id comment-id currently-liked)
  "Toggle like on COMMENT-ID for SONG-ID."
  (when (and song-id comment-id)
    (let ((new-liked (not currently-liked))
          (delta (if currently-liked -1 1)))
      (egaf-batch
        (egaf-set app :comments-hot
                  (egaf-ncm-api--toggle-comment-in
                   (egaf-untracked (egaf-get app :comments-hot)) comment-id new-liked delta))
        (egaf-set app :comments-list
                  (egaf-ncm-api--toggle-comment-in
                   (egaf-untracked (egaf-get app :comments-list)) comment-id new-liked delta)))
      (unless (egaf-ncm-api--mock-p)
        (let ((ep (if currently-liked "v1/comment/unlike" "v1/comment/like"))
              (payload (json-encode `((threadId . ,(format "R_SO_4_%s" song-id))
                                      (commentId . ,comment-id)))))
          (egaf-ncm-api--run-node
           client (list "raw" ep payload)
           (lambda (data err)
             (when (and (egaf-live-p app)
                        (or err (not (equal (plist-get data :code) 200))))
               (when (egaf-ncm-api--id-equal
                      song-id (plist-get (egaf-untracked (egaf-get app :comments-song)) :id))
                 (egaf-batch
                   (egaf-set app :comments-hot
                             (egaf-ncm-api--toggle-comment-in
                              (egaf-untracked (egaf-get app :comments-hot))
                              comment-id currently-liked (- delta)))
                   (egaf-set app :comments-list
                             (egaf-ncm-api--toggle-comment-in
                              (egaf-untracked (egaf-get app :comments-list))
                              comment-id currently-liked (- delta)))))
               (egaf-ncm-api-notify app "点赞评论需要登录网易云账号" 'warning 2.2)))))))))

(defun egaf-ncm-api-post-comment (client app song-id content &optional reply-target)
  "Post a new comment CONTENT on SONG-ID (or reply to REPLY-TARGET plist)."
  (let ((trim (string-trim (or content "")))
        (rcid (and (listp reply-target) (plist-get reply-target :id)))
        (ruser (and (listp reply-target) (plist-get reply-target :user))))
    (when (and song-id (not (string-empty-p trim)))
      (let ((display-txt (if (and rcid (stringp ruser) (not (string-empty-p ruser)))
                             (format "回复 @%s：%s" ruser trim)
                           trim)))
        (if (egaf-ncm-api--mock-p)
            (let* ((acct (egaf-untracked (egaf-get app :account)))
                   (new-c (list :id (+ 9500 (random 1000))
                                :content display-txt :time-str "刚刚"
                                :liked-count 0 :liked nil
                                :user-name (or (and acct (plist-get acct :nickname)) "我")
                                :user-avatar (and acct (plist-get acct :avatar)))))
              (egaf-batch
                (egaf-set app :comments-list (cons new-c (egaf-untracked (egaf-get app :comments-list))))
                (egaf-set app :comments-total (1+ (or (egaf-untracked (egaf-get app :comments-total)) 0)))
                (egaf-set app :comment-draft "")
                (egaf-set app :comment-reply-target nil))
              (egaf-ncm-api-notify app (if rcid "回复已发布" "评论已发布") 'success 1.8))
          (let ((ep (if rcid "resource/comments/reply" "resource/comments/add"))
                (payload (if rcid
                             (json-encode `((threadId . ,(format "R_SO_4_%s" song-id))
                                            (commentId . ,rcid)
                                            (content . ,trim)))
                           (json-encode `((threadId . ,(format "R_SO_4_%s" song-id))
                                          (content . ,trim))))))
            (egaf-ncm-api--run-node
             client (list "raw" ep payload)
             (lambda (data err)
               (when (egaf-live-p app)
                 (if (or err (not (equal (plist-get data :code) 200)))
                     (egaf-ncm-api-notify
                      app (format "发表失败：%s" (or (plist-get data :msg) (plist-get data :message) "需要登录"))
                      'danger 2.6)
                   (let* ((same-song (egaf-ncm-api--id-equal
                                      song-id (plist-get (egaf-untracked (egaf-get app :comments-song)) :id)))
                          (raw-c (plist-get data :comment))
                          (new-c (if (listp raw-c)
                                     (egaf-ncm-api--norm-comment raw-c)
                                   (list :id (round (float-time)) :content display-txt :time-str "刚刚"
                                         :liked-count 0 :liked nil :user-name "我"))))
                     (when same-song
                       (egaf-batch
                         (egaf-set app :comments-list (cons new-c (egaf-untracked (egaf-get app :comments-list))))
                         (egaf-set app :comments-total (1+ (or (egaf-untracked (egaf-get app :comments-total)) 0)))
                         (egaf-set app :comment-draft "")
                         (egaf-set app :comment-reply-target nil)))
                     (egaf-ncm-api-notify app (if rcid "回复已发布" "评论已发布") 'success 1.8))))))))))))

;;;; Search History, Hot Searches, Autocomplete & Search

(defun egaf-ncm-api--search-history-file ()
  "Return local JSON file path for persisted search history."
  (expand-file-name "egaf-search-history.json" (egaf-ncm-api--local-dir)))

(defun egaf-ncm-api-read-search-history ()
  "Read persisted search history strings (empty in mock mode)."
  (if (egaf-ncm-api--mock-p)
      nil
    (let ((raw (egaf-ncm-api--read-json-file (egaf-ncm-api--search-history-file))))
      (when (listp raw)
        (cl-remove-if-not #'stringp raw)))))

(defun egaf-ncm-api--write-search-history (items)
  "Persist search history ITEMS list to disk (skipped in mock mode)."
  (unless (egaf-ncm-api--mock-p)
    (condition-case nil
        (egaf-ncm-api--write-json-file
         (egaf-ncm-api--search-history-file)
         (vconcat items))
      (error nil))))

(defun egaf-ncm-api-search-history-add (app kw)
  "Record KW at the top of search history (deduplicated, max 12)."
  (let ((trim (string-trim (or kw ""))))
    (unless (string-empty-p trim)
      (let* ((cur (egaf-untracked (egaf-get app :search-history)))
             (clean (cl-remove trim cur :test (lambda (a b) (string-equal-ignore-case a b))))
             (next (cons trim (cl-subseq clean 0 (min 11 (length clean))))))
        (egaf-set app :search-history next)
        (egaf-ncm-api--write-search-history next)))))

(defun egaf-ncm-api-search-history-remove (app kw)
  "Remove single KW from search history."
  (let* ((cur (egaf-untracked (egaf-get app :search-history)))
         (next (cl-remove kw cur :test #'equal)))
    (egaf-set app :search-history next)
    (egaf-ncm-api--write-search-history next)))

(defun egaf-ncm-api-search-history-clear (app)
  "Clear all search history entries."
  (egaf-set app :search-history nil)
  (egaf-ncm-api--write-search-history nil))

(defun egaf-ncm-api-load-hot-searches (client app)
  "Fetch live trending NetEase search keywords via `search/hot'."
  (if (egaf-ncm-api--mock-p)
      (egaf-set app :hot-searches '("周杰伦" "水星记" "陈奕迅" "林俊杰" "毛不易" "单依纯"))
    (egaf-ncm-api--run-node
     client '("raw" "search/hot" "{\"type\":1111}")
     (lambda (data _err)
       (when (and data (egaf-live-p app))
         (let* ((res (plist-get data :result))
                (hots (and (listp res) (plist-get res :hots)))
                (terms (delq nil (mapcar (lambda (h) (and (listp h) (plist-get h :first))) hots))))
           (when terms (egaf-set app :hot-searches terms))))))))

(defun egaf-ncm-api-suggest (client app kw)
  "Debounced live search autocomplete for KW via `search/suggest/web'."
  (when (timerp (egaf-ncm-client-suggest-timer client))
    (ignore-errors (cancel-timer (egaf-ncm-client-suggest-timer client)))
    (setf (egaf-ncm-client-suggest-timer client) nil))
  (let ((trim (string-trim (or kw ""))))
    (cond
     ((string-empty-p trim)
      (egaf-set app :search-suggest nil))
     ((egaf-ncm-api--mock-p)
      (egaf-set app :search-suggest
                (list :songs (cl-subseq (egaf-ncm-api--mock-songs) 0 3)
                      :artists (list (list :id 6452 :name (format "%s · 歌手" trim)))
                      :albums (cl-subseq (egaf-ncm-api--mock-albums) 0 2))))
     (t
      (setf (egaf-ncm-client-suggest-timer client)
            (run-at-time
             0.18 nil
             (lambda ()
               (setf (egaf-ncm-client-suggest-timer client) nil)
               (when (egaf-live-p app)
                 (egaf-ncm-api--run-node
                  client (list "raw" "search/suggest/web" (json-encode `((s . ,trim))))
                  (lambda (data _err)
                    (when (and data (egaf-live-p app)
                               (string= trim (string-trim (or (egaf-untracked (egaf-get app :search-draft)) ""))))
                      (let* ((res (plist-get data :result))
                             (songs (when (listp res)
                                      (cl-loop for s in (plist-get res :songs)
                                               for i from 0
                                               collect (egaf-ncm-api--norm-song s i))))
                             (arts (when (listp res)
                                     (cl-loop for a in (plist-get res :artists)
                                              collect (list :id (plist-get a :id)
                                                            :name (or (plist-get a :name) "")
                                                            :cover (egaf-ncm-api-thumb
                                                                    (or (plist-get a :img1v1Url)
                                                                        (plist-get a :picUrl))
                                                                    96 96)))))
                             (albs (when (listp res)
                                     (mapcar #'egaf-ncm-api--norm-album
                                             (plist-get res :albums))))
                             (pls (when (listp res)
                                    (cl-loop for p in (plist-get res :playlists)
                                             collect (list :id (plist-get p :id)
                                                           :name (or (plist-get p :name) "")
                                                           :cover (egaf-ncm-api-thumb
                                                                   (plist-get p :coverImgUrl)
                                                                   96 96))))))
                        (egaf-set app :search-suggest
                                  (when (or songs arts albs pls)
                                    (list :songs songs :artists arts
                                          :albums albs :playlists pls)))))))))))))))

(defun egaf-ncm-api--norm-search-podcast (d)
  "Normalize a DJ radio / podcast plist D from NetEase cloudsearch."
  (list :id (plist-get d :id)
        :name (or (plist-get d :name) "")
        :category (or (plist-get d :category) "播客")
        :dj (or (and (listp (plist-get d :dj))
                     (plist-get (plist-get d :dj) :nickname))
                "")
        :play-count (or (plist-get d :subCount) (plist-get d :playCount) 0)
        :episodes (or (plist-get d :programCount) 0)
        :cover (egaf-ncm-api-thumb (plist-get d :picUrl) 260 260)))

(defun egaf-ncm-api--norm-search-lyric-song (s idx)
  "Normalize a `type=1006' lyric search hit song S at IDX."
  (let* ((base (egaf-ncm-api--norm-song s idx))
         (lyrs (plist-get s :lyrics))
         (snip (cond
                ((and (consp lyrs) (stringp (car lyrs)))
                 (mapconcat (lambda (l) (replace-regexp-in-string "</?b>" "" l))
                            (cl-subseq lyrs 0 (min 3 (length lyrs))) " / "))
                ((stringp lyrs) (replace-regexp-in-string "</?b>" "" lyrs))
                (t ""))))
    (append base (list :lyric-snippet snip))))

(defun egaf-ncm-api-search (client app kw)
  "Search songs, playlists, artists, albums, podcasts, and lyrics for KW."
  (let ((q (string-trim (or kw ""))))
    (unless (string-empty-p q)
      (let ((req-gen (cl-incf (egaf-ncm-client-search-gen client))))
        (egaf-batch
          (egaf-set app :search-query q)
          (egaf-set app :search-loading t)
          (egaf-set app :search-songs nil)
          (egaf-set app :search-playlists nil)
          (egaf-set app :search-artists nil)
          (egaf-set app :search-albums nil)
          (egaf-set app :search-podcasts nil)
          (egaf-set app :search-lyrics nil)
          (egaf-set app :search-offsets (list :songs 30 :playlists 24 :artists 18
                                              :albums 20 :podcasts 18 :lyrics 20)))
        (egaf-ncm-api-search-history-add app q)
        (if (egaf-ncm-api--mock-p)
            (let ((m (egaf-ncm-api--mock-home-data)))
              (egaf-batch
                (egaf-set app :search-songs (egaf-ncm-api--mock-songs))
                (egaf-set app :search-playlists (plist-get m :playlists))
                (egaf-set app :search-artists (plist-get m :artists))
                (egaf-set app :search-albums (egaf-ncm-api--mock-albums))
                (egaf-set app :search-podcasts (plist-get m :podcasts))
                (egaf-set app :search-lyrics
                          (mapcar (lambda (s)
                                    (append s (list :lyric-snippet
                                                    (format "…%s 我是一朵半开的花 娇嫩的花瓣…" q))))
                                  (egaf-ncm-api--mock-songs)))
                (egaf-set app :search-loading nil)))
          (let ((payload-s (json-encode `((s . ,q) (type . 1) (limit . 30) (offset . 0))))
                (payload-p (json-encode `((s . ,q) (type . 1000) (limit . 24) (offset . 0))))
                (payload-a (json-encode `((s . ,q) (type . 100) (limit . 18) (offset . 0))))
                (payload-b (json-encode `((s . ,q) (type . 10) (limit . 20) (offset . 0))))
                (payload-d (json-encode `((s . ,q) (type . 1009) (limit . 18) (offset . 0))))
                (payload-l (json-encode `((s . ,q) (type . 1006) (limit . 20) (offset . 0)))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-s)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-songs (and (listp res) (plist-get res :songs)))
                        (songs (cl-loop for s in raw-songs
                                        for i from 0
                                        collect (egaf-ncm-api--norm-song s i))))
                   (egaf-batch
                     (egaf-set app :search-songs songs)
                     (egaf-set app :search-loading nil))))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-p)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-pls (and (listp res) (plist-get res :playlists)))
                        (pls (cl-loop for p in raw-pls
                                      collect (list :id (plist-get p :id)
                                                    :name (or (plist-get p :name) "")
                                                    :play-count (or (plist-get p :playCount) 0)
                                                    :track-count (or (plist-get p :trackCount)
                                                                     (plist-get p :count) 0)
                                                    :cover (egaf-ncm-api-thumb
                                                            (or (plist-get p :coverImgUrl)
                                                                (plist-get p :cover))
                                                            320 320)))))
                   (egaf-set app :search-playlists pls)))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-a)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-arts (and (listp res) (plist-get res :artists)))
                        (arts (cl-loop for a in raw-arts
                                       collect (list :id (plist-get a :id)
                                                     :name (or (plist-get a :name) "")
                                                     :music-size (or (plist-get a :musicSize) 0)
                                                     :album-size (or (plist-get a :albumSize) 0)
                                                     :cover (egaf-ncm-api-thumb
                                                             (or (plist-get a :img1v1Url)
                                                                 (plist-get a :picUrl))
                                                             240 240)))))
                   (egaf-set app :search-artists arts)))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-b)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-albs (and (listp res) (plist-get res :albums)))
                        (albs (mapcar #'egaf-ncm-api--norm-album raw-albs)))
                   (egaf-set app :search-albums albs)))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-d)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-pods (and (listp res) (plist-get res :djRadios)))
                        (pods (mapcar #'egaf-ncm-api--norm-search-podcast raw-pods)))
                   (egaf-set app :search-podcasts pods)))))
            (egaf-ncm-api--run-node
             client (list "raw" "cloudsearch/pc" payload-l)
             (lambda (data _err)
               (when (and (egaf-live-p app)
                          (= req-gen (egaf-ncm-client-search-gen client)))
                 (let* ((res (plist-get data :result))
                        (raw-ls (and (listp res) (plist-get res :songs)))
                        (ls (cl-loop for s in raw-ls for i from 0
                                     collect (egaf-ncm-api--norm-search-lyric-song s i))))
                   (egaf-set app :search-lyrics ls)))))))))))

(defun egaf-ncm-api-search-more (client app tab)
  "Load the next search results page for TAB in APP."
  (let* ((q (string-trim (or (egaf-untracked (egaf-get app :search-query)) "")))
         (req-gen (egaf-ncm-client-search-gen client))
         (offs (or (egaf-untracked (egaf-get app :search-offsets)) nil))
         (kw-key (pcase tab
                   ('songs :songs) ('playlists :playlists) ('artists :artists)
                   ('albums :albums) ('podcasts :podcasts) ('lyrics :lyrics)))
         (cur-off (or (and kw-key (plist-get offs kw-key)) 20)))
    (when (and kw-key (not (string-empty-p q)) (not (egaf-untracked (egaf-get app :search-loading))))
      (if (egaf-ncm-api--mock-p)
          (when (eq tab 'songs)
            (let* ((prev (egaf-untracked (egaf-get app :search-songs)))
                   (extra (list (list :id (+ 880000 (length prev)) :idx (length prev)
                                      :name "分页加载更多单曲" :subtitle "" :artist "测试歌手"
                                      :album "精选集" :ms 210000 :duration-str "03:30"))))
              (egaf-set app :search-songs (append prev extra))))
        (let* ((spec (pcase tab
                       ('songs     '(1 30 :search-songs :songs))
                       ('playlists '(1000 24 :search-playlists :playlists))
                       ('artists   '(100 18 :search-artists :artists))
                       ('albums    '(10 20 :search-albums :albums))
                       ('podcasts  '(1009 18 :search-podcasts :djRadios))
                       ('lyrics    '(1006 20 :search-lyrics :songs))))
               (stype (nth 0 spec))
               (lim (nth 1 spec))
               (state-k (nth 2 spec))
               (res-k (nth 3 spec)))
          (egaf-set app :search-loading t)
          (egaf-ncm-api--run-node
           client (list "raw" "cloudsearch/pc"
                        (json-encode `((s . ,q) (type . ,stype) (limit . ,lim) (offset . ,cur-off))))
           (lambda (data _err)
             (when (and (egaf-live-p app)
                        (= req-gen (egaf-ncm-client-search-gen client)))
               (let* ((res (and (listp data) (plist-get data :result)))
                      (raw (and (listp res) (plist-get res res-k)))
                      (prev (egaf-untracked (egaf-get app state-k)))
                      (live-offs (or (egaf-untracked (egaf-get app :search-offsets)) offs))
                      (base-i (length prev))
                      (added
                       (pcase tab
                         ('songs (cl-loop for s in raw for i from base-i
                                          collect (egaf-ncm-api--norm-song s i)))
                         ('playlists (cl-loop for p in raw
                                              collect (list :id (plist-get p :id)
                                                            :name (or (plist-get p :name) "")
                                                            :play-count (or (plist-get p :playCount) 0)
                                                            :track-count (or (plist-get p :trackCount) 0)
                                                            :cover (egaf-ncm-api-thumb
                                                                    (or (plist-get p :coverImgUrl)
                                                                        (plist-get p :cover)) 320 320))))
                         ('artists (cl-loop for a in raw
                                            collect (list :id (plist-get a :id)
                                                          :name (or (plist-get a :name) "")
                                                          :music-size (or (plist-get a :musicSize) 0)
                                                          :album-size (or (plist-get a :albumSize) 0)
                                                          :cover (egaf-ncm-api-thumb
                                                                  (or (plist-get a :img1v1Url)
                                                                      (plist-get a :picUrl)) 240 240))))
                         ('albums (mapcar #'egaf-ncm-api--norm-album raw))
                         ('podcasts (mapcar #'egaf-ncm-api--norm-search-podcast raw))
                         ('lyrics (cl-loop for s in raw for i from base-i
                                           collect (egaf-ncm-api--norm-search-lyric-song s i))))))
                 (egaf-batch
                   (when added (egaf-set app state-k (append prev added)))
                   (egaf-set app :search-offsets
                             (plist-put (copy-sequence live-offs) kw-key (+ cur-off lim)))
                   (egaf-set app :search-loading nil)))))))))))

(defun egaf-ncm-api--build-trans-map (trans-lrc)
  "Parse translated LRC TRANS-LRC into an alist of `(SEC . LINE)'."
  (egaf-ncm-api-parse-lrc trans-lrc))

(defun egaf-ncm-api-lyric-trans-at (trans-lines sec)
  "Return translated lyric line matching timestamp SEC within 0.6s, or nil."
  (when (and (consp trans-lines) (numberp sec))
    (cl-loop for pair in trans-lines
             when (<= (abs (- (car pair) sec)) 0.6)
             return (cdr pair))))

(defun egaf-ncm-api-sync-lyric-scroll (app)
  "Smoothly center the active lyric line in `ncm-lrc-scroll'."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :lyrics-open)))
    (let* ((lines (egaf-untracked (egaf-get app :lyric-lines)))
           (off (float (or (egaf-untracked (egaf-get app :lyric-offset)) 0.0)))
           (pos (+ (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)) off))
           (act (egaf-ncm-api-active-lyric-index lines pos))
           (prev (egaf-untracked (egaf-get app :last-lyric-scroll-idx))))
      (when (and (>= act 0) (not (equal act prev)))
        (egaf-set app :last-lyric-scroll-idx act)
        (when-let* ((slb (egaf-layout-rect app 'ncm-lrc-scroll))
                    (trect (egaf-layout-rect app (intern (format "ncm-lrc-ln-%d" act)))))
          (let* ((vy (nth 1 slb))
                 (vh (nth 3 slb))
                 (cur-sy (cdr (egaf-scroll-offset app 'ncm-lrc-scroll)))
                 (ty (nth 1 trect))
                 (th (nth 3 trect))
                 (rel-top (+ (- ty vy) cur-sy))
                 (target-y (max 0.0 (- (+ rel-top (* 0.5 th)) (* 0.38 vh)))))
            (egaf-scroll-to app 'ncm-lrc-scroll target-y t)))))))

(defun egaf-ncm-api-load-lyric (client app song-id)
  "Fetch LRC, translation, romaji (`romalrc'), and YRC karaoke lyrics for SONG-ID."
  (when song-id
    (if (egaf-ncm-api--id-equal song-id (egaf-ncm-client-last-lyric-id client))
        (progn
          (egaf-set app :last-lyric-scroll-idx -1)
          (egaf-ncm-api-sync-lyric-scroll app))
      (let ((req-gen (cl-incf (egaf-ncm-client-lyric-gen client))))
        (setf (egaf-ncm-client-last-lyric-id client) song-id)
        (if (egaf-ncm-api--mock-p)
            (egaf-batch
              (egaf-set app :lyric-lines
                        (plist-get (egaf-ncm-api--mock-home-data) :lyric))
              (egaf-set app :lyric-trans
                        (egaf-ncm-api-parse-lrc
                         "[00:05.00] I am a half-blooming flower\n[00:12.00] Delicate petals yet to open"))
              (egaf-set app :lyric-roma
                        (egaf-ncm-api-parse-lrc
                         "[00:05.00] wo shi yi duo ban kai de hua\n[00:12.00] jiao nen de hua ban"))
              (egaf-set app :lyric-yrc
                        (egaf-ncm-api-parse-yrc
                         "[5000,6000](5000,1500,0)我是(6500,1500,0)一朵(8000,3000,0)半开的花"))
              (egaf-set app :lyric-offset 0.0)
              (egaf-set app :last-lyric-scroll-idx -1))
          (egaf-batch
            (egaf-set app :lyric-lines nil)
            (egaf-set app :lyric-trans nil)
            (egaf-set app :lyric-roma nil)
            (egaf-set app :lyric-yrc nil)
            (egaf-set app :lyric-offset 0.0)
            (egaf-set app :last-lyric-scroll-idx -1))
          (egaf-ncm-api--run-node
           client (list "raw" "song/lyric/v1"
                        (json-encode `((id . ,song-id) (cp . :false)
                                       (tv . 0) (lv . 0) (rv . 0) (kv . 0)
                                       (yv . 0) (ytv . 0) (yrv . 0))))
           (lambda (data err)
             (when (and (egaf-live-p app)
                        (= req-gen (egaf-ncm-client-lyric-gen client))
                        (egaf-ncm-api--id-equal song-id (egaf-ncm-client-last-lyric-id client)))
               (if (or err (null data))
                   (setf (egaf-ncm-client-last-lyric-id client) nil)
                 (let* ((lrc-str (and (listp (plist-get data :lrc))
                                      (plist-get (plist-get data :lrc) :lyric)))
                        (tlrc-str (and (listp (plist-get data :tlyric))
                                       (plist-get (plist-get data :tlyric) :lyric)))
                        (roma-str (and (listp (plist-get data :romalrc))
                                       (plist-get (plist-get data :romalrc) :lyric)))
                        (yrc-str (and (listp (plist-get data :yrc))
                                      (plist-get (plist-get data :yrc) :lyric)))
                        (parsed (egaf-ncm-api-parse-lrc lrc-str))
                        (trans (egaf-ncm-api--build-trans-map tlrc-str))
                        (roma (egaf-ncm-api-parse-lrc roma-str))
                        (yrc (egaf-ncm-api-parse-yrc yrc-str)))
                   (egaf-batch
                     (egaf-set app :lyric-lines parsed)
                     (egaf-set app :lyric-trans trans)
                     (egaf-set app :lyric-roma roma)
                     (egaf-set app :lyric-yrc yrc))
                   (egaf-ncm-api-sync-lyric-scroll app)
                   (egaf-ncm-api--notify-emacs client app)))))))))))

;;;; Live Playback Status Poll & Control Commands

(defun egaf-ncm-api--emacs-consumers-active-p ()
  "Return non-nil when global Emacs `mode-line' lyrics/status is enabled."
  (and (boundp 'egaf-ncm-mode-line-mode) egaf-ncm-mode-line-mode))

(defun egaf-ncm-api--notify-emacs (client app)
  "Run `egaf-ncm-track-change-hook' and `egaf-ncm-state-change-hook'."
  (when (and (egaf-live-p app)
             (or egaf-ncm-state-change-hook
                 egaf-ncm-track-change-hook))
    (let* ((st (egaf-untracked (egaf-get app :play-state)))
           (song (egaf-untracked (egaf-get app :current-song)))
           (sid (and song (plist-get song :id)))
           (lines (egaf-untracked (egaf-get app :lyric-lines)))
           (off (float (or (egaf-untracked (egaf-get app :lyric-offset)) 0.0)))
           (pos (+ (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)) off))
           (act (egaf-ncm-api-active-lyric-index lines pos))
           (sig (list st sid act)))
      (when (and sid egaf-ncm-track-change-hook
                 (not (and (egaf-ncm-client-p client)
                           (egaf-ncm-api--id-equal
                            sid (egaf-ncm-client-last-track-id client)))))
        (when (egaf-ncm-client-p client)
          (setf (egaf-ncm-client-last-track-id client) sid))
        (run-hook-with-args 'egaf-ncm-track-change-hook song))
      (when egaf-ncm-state-change-hook
        (unless (and (egaf-ncm-client-p client)
                     (equal sig (egaf-ncm-client-last-hook-sig client)))
          (when (egaf-ncm-client-p client)
            (setf (egaf-ncm-client-last-hook-sig client) sig))
          (run-hook-with-args 'egaf-ncm-state-change-hook app))))))

(defun egaf-ncm-api--stop-clock (client)
  "Stop local smooth playback progress timer on CLIENT (0% idle CPU)."
  (when (and (egaf-ncm-client-p client)
             (timerp (egaf-ncm-client-clock-timer client)))
    (ignore-errors (cancel-timer (egaf-ncm-client-clock-timer client)))
    (setf (egaf-ncm-client-clock-timer client) nil)))

(defun egaf-ncm-api--desired-clock-interval (app)
  "Return adaptive clock tick interval (0.25s for YRC karaoke, 0.5s otherwise)."
  (if (and (egaf-untracked (egaf-get app :lyrics-open))
           (consp (egaf-untracked (egaf-get app :lyric-yrc))))
      0.25
    0.5))

(defun egaf-ncm-api--sync-clock (client app)
  "Start or stop CLIENT's local playback clock based on APP play state."
  (when (egaf-ncm-client-p client)
    (if (and (not (egaf-ncm-api--mock-p))
             (egaf-live-p app)
             (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
        (let ((want-iv (egaf-ncm-api--desired-clock-interval app)))
          (when (and (timerp (egaf-ncm-client-clock-timer client))
                     (/= want-iv (or (egaf-ncm-client-clock-interval client) 0.5)))
            (egaf-ncm-api--stop-clock client))
          (unless (timerp (egaf-ncm-client-clock-timer client))
            (setf (egaf-ncm-client-clock-interval client) want-iv
                  (egaf-ncm-client-clock-timer client)
                  (run-at-time
                   want-iv want-iv
                   (lambda ()
                     (if (or (not (egaf-live-p app))
                             (not (eq (egaf-untracked (egaf-get app :play-state)) 'playing)))
                         (egaf-ncm-api--stop-clock client)
                       (let* ((buf (egaf-app-buffer app))
                              (vis (and (buffer-live-p buf) (get-buffer-window buf t)))
                              (ext (egaf-ncm-api--emacs-consumers-active-p)))
                         (when (or vis ext)
                           (let* ((spd (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
                                  (elapsed (* spd (max 0.0 (- (float-time)
                                                              (egaf-ncm-client-clock-anchor-time client)))))
                                  (dur (max 1.0 (float (or (egaf-untracked (egaf-get app :dur-sec))
                                                           240.0))))
                                  (next (min dur (+ (egaf-ncm-client-clock-anchor-pos client)
                                                    elapsed)))
                                  (cur (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
                             (when (>= (abs (- next cur)) 0.08)
                               (egaf-set app :pos-sec next)
                               (when vis (egaf-ncm-api-sync-lyric-scroll app))
                               (egaf-ncm-api--notify-emacs client app))))
                         (let ((cur-want (egaf-ncm-api--desired-clock-interval app)))
                           (when (/= cur-want (egaf-ncm-client-clock-interval client))
                             (egaf-ncm-api--sync-clock client app))))))))))
      (egaf-ncm-api--stop-clock client))))

(defun egaf-ncm-api--anchor-clock (client app pos)
  "Anchor CLIENT's local playback clock at POS seconds and sync timer."
  (when (egaf-ncm-client-p client)
    (setf (egaf-ncm-client-clock-anchor-time client) (float-time)
          (egaf-ncm-client-clock-anchor-pos client) (max 0.0 (float (or pos 0.0))))
    (egaf-ncm-api--sync-clock client app)
    (egaf-ncm-api--notify-emacs client app)))

(defun egaf-ncm-api-ambient-gradient (client app cover)
  "Return cached WCAG-safe dark ambient gradient for COVER image URL or file.
Extracts dominant cover hue once via `egfx-image-dominant-color' and transforms
it with `egaf-color-ambient-gradient'.  Returns nil when unavailable."
  (when (and (egaf-ncm-client-p client)
             (egaf-live-p app)
             (stringp cover)
             (not (string-empty-p cover)))
    (let* ((is-url (or (string-prefix-p "http://" cover)
                       (string-prefix-p "https://" cover)))
           (local (if is-url
                      (egaf-image-resolve-url
                       cover
                       (lambda ()
                         (when (egaf-live-p app)
                           (egaf-update app :cover-ambient-tick #'1+))))
                    cover)))
      (when (and (stringp local) (not (string-empty-p local)))
        (let* ((tbl (egaf-ncm-client-ambient-cache client))
               (cached (gethash local tbl 'miss)))
          (cond
           ((not (eq cached 'miss)) cached)
           ((file-readable-p local)
            (let* ((cv (egaf-canvas-of app))
                   (hex (and cv (egfx-image-dominant-color cv local)))
                   (grad (when hex (egaf-color-ambient-gradient hex 155.0))))
              (when grad
                (puthash local grad tbl))
              grad))
           (t nil)))))))

(defun egaf-ncm-api--begin-control (client &optional hold-sec)
  "Advance CLIENT's control generation, cancel stale status poll, and hold sync."
  (when (egaf-ncm-client-p client)
    (cl-incf (egaf-ncm-client-ctrl-gen client))
    (setf (egaf-ncm-client-poll-hold-until client)
          (max (or (egaf-ncm-client-poll-hold-until client) 0.0)
               (+ (float-time) (float (or hold-sec 1.1)))))
    (when (egaf-process-live-p (egaf-ncm-client-status-job client))
      (egaf-process-cancel (egaf-ncm-client-status-job client)))
    (setf (egaf-ncm-client-status-job client) nil)
    (when (timerp (egaf-ncm-client-mpv-poll-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-mpv-poll-timer client)))
      (setf (egaf-ncm-client-mpv-poll-timer client) nil))
    (when (process-live-p (egaf-ncm-client-mpv-poll-proc client))
      (ignore-errors (delete-process (egaf-ncm-client-mpv-poll-proc client)))
      (setf (egaf-ncm-client-mpv-poll-proc client) nil))))

(defun egaf-ncm-api--mpv-send (command)
  "Send JSON IPC COMMAND vector directly to local `mpv.sock' in < 1 ms.
Returns non-nil when delivered to a live `mpv' daemon, or nil to fall back."
  (when (not (eq system-type 'windows-nt))
    (let ((sock (egaf-ncm-api--mpv-sock-path)))
      (when (file-exists-p sock)
        (condition-case nil
            (let ((proc (make-network-process
                         :name "egaf-mpv-ipc"
                         :family 'local
                         :service sock
                         :coding 'binary
                         :noquery t
                         :filter #'ignore
                         :sentinel #'ignore))
                  (payload (concat (json-serialize (list :command command)) "\n")))
              (process-send-string proc payload)
              (ignore-errors (process-send-eof proc))
              (run-at-time 0.06 nil (lambda ()
                                      (when (process-live-p proc)
                                        (ignore-errors (delete-process proc)))))
              t)
          (error nil))))))

(defun egaf-ncm-api--mpv-socket-quit ()
  "Send IPC `quit' directly over POSIX `mpv.sock' without spawning Node.
Return `:sent' when `mpv' accepted quit, `:dead' when no live socket or lock
exists, or `:fallback' when the Node CLI quit path should handle it."
  (let* ((state-dir (egaf-ncm-api--local-dir))
         (sock (egaf-ncm-api--mpv-sock-path))
         (lock (expand-file-name "mpv.start.lock" state-dir)))
    (if (not (file-exists-p sock))
        (if (file-exists-p lock) :fallback :dead)
      (let ((proc (condition-case nil
                      (make-network-process :name "egaf-ncm-mpv-quit"
                                            :family 'local
                                            :service sock
                                            :coding 'utf-8-unix
                                            :noquery t
                                            :filter #'ignore
                                            :sentinel #'ignore)
                    ((file-error process-error) nil))))
        (if (null proc)
            (if (file-exists-p lock) :fallback :dead)
          (unwind-protect
              (condition-case nil
                  (progn
                    (process-send-string proc "{\"command\":[\"quit\"]}\n")
                    (let ((deadline (+ (float-time) 0.5)))
                      (while (and (process-live-p proc) (< (float-time) deadline))
                        (accept-process-output proc 0.02)))
                    (when (file-exists-p sock)
                      (ignore-errors (delete-file sock)))
                    :sent)
                ((file-error process-error) :fallback))
            (when (process-live-p proc)
              (ignore-errors (delete-process proc)))))))))

(defun egaf-ncm-api-quit-mpv (&optional client)
  "Synchronously stop CLIENT's worker and exit the background `mpv' daemon.
On POSIX, sends IPC `quit' directly over `mpv.sock' without spawning Node.
On Windows (where `mpv' listens on a named pipe) or when direct socket
delivery needs fallback, runs `netease-worker.mjs --quit-mpv' synchronously
without ever spawning a new `mpv' instance."
  (when client
    (egaf-ncm-api-cancel-all client))
  (setq egaf-ncm-api--mpv-active nil)
  (unless (egaf-ncm-api--mock-p)
    (when (or (eq system-type 'windows-nt)
              (eq (egaf-ncm-api--mpv-socket-quit) :fallback))
      (when-let* ((node-bin (egaf-ncm-api--node-executable))
                  (wpath (egaf-ncm-api--worker-path)))
        (condition-case nil
            (call-process node-bin nil nil nil
                          wpath "--quit-mpv"
                          "--state-dir" (egaf-ncm-api--local-dir)
                          "--mpv-sock" (egaf-ncm-api--mpv-sock-path))
          ((file-error process-error) nil))))))

(defun egaf-ncm-api--stop-mpv-on-exit ()
  "Exit any `egaf-ncm' background `mpv' process during `kill-emacs'."
  (when (or egaf-ncm-api--mpv-active
            (egaf-app-find 'egaf-ncm)
            (egaf-app-find 'egaf-ncm-sidebar))
    (let ((app (or (egaf-app-find 'egaf-ncm)
                   (egaf-app-find 'egaf-ncm-sidebar))))
      (egaf-ncm-api-quit-mpv (and app (egaf-untracked (egaf-get app :client)))))))

(add-hook 'kill-emacs-hook #'egaf-ncm-api--stop-mpv-on-exit)

(defun egaf-ncm-api--match-song-by-title (media-title queue)
  "Match song in QUEUE by `[#<ID>]' tag inside MPV MEDIA-TITLE, or nil."
  (when (and (stringp media-title) (consp queue)
             (string-match "\\[#\\([0-9]+\\)\\]" media-title))
    (let ((tid (match-string 1 media-title)))
      (cl-find tid queue
               :key (lambda (s) (plist-get s :id))
               :test #'egaf-ncm-api--id-equal))))

(defun egaf-ncm-api--apply-mpv-props (client app props &optional seen)
  "Commit parsed `mpv.sock' property vector PROPS onto APP cleanly.
When SEEN is supplied, omitted properties retain their prior values."
  (cl-flet ((have (i) (or (null seen) (and (< i (length seen)) (aref seen i)))))
    (let* ((idle (and (have 1) (eq (aref props 1) t)))
           (paused (and (have 2) (eq (aref props 2) t)))
           (have-state (and (have 1) (have 2)))
           (playing (and have-state (not idle) (not paused)))
           (active-p (and have-state (not idle)))
           (pos-raw (and (have 3) (numberp (aref props 3)) (float (aref props 3))))
           (pos (or pos-raw (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
           (dur (if (and (have 4) (numberp (aref props 4))) (float (aref props 4)) 0.0))
           (vol-raw (and (have 5) (numberp (aref props 5)) (float (aref props 5))))
           (ppos (and (have 6) (numberp (aref props 6)) (round (aref props 6))))
           (spd (let ((s (and (have 7) (aref props 7))))
                  (if (and (numberp s) (> s 0.0)) (float s) nil)))
           (have-rep (and (have 8) (have 9)))
           (lfile (and have-rep (aref props 8)))
           (lpl (and have-rep (aref props 9)))
           (have-shuf (have 10))
           (shuf (and have-shuf (eq (aref props 10) t)))
           (mtitle (and (> (length props) 11) (have 11) (aref props 11)))
           (rep (when have-rep
                  (cond
                   ((or (eq lfile t) (equal lfile "inf") (equal lfile "yes")) 'single)
                   ((or (eq lpl t) (equal lpl "inf") (equal lpl "yes")) 'list)
                   (t 'off))))
           (q (egaf-ncm-api-read-local-queue))
           (matched (and active-p
                         (or (egaf-ncm-api--match-song-by-title mtitle q)
                             (and (integerp ppos) (>= ppos 0) (< ppos (length q))
                                  (nth ppos q)))))
           (cur-id (and matched (plist-get matched :id)))
           (prev-st (egaf-untracked (egaf-get app :play-state)))
           (prev-song (egaf-untracked (egaf-get app :current-song)))
           (prev-vol (float (or (egaf-untracked (egaf-get app :volume)) 70.0)))
           (prev-pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))
           (prev-dur (float (or (egaf-untracked (egaf-get app :dur-sec)) 0.0)))
           (prev-poll-pos (float (or (egaf-ncm-client-last-poll-pos client) 0.0)))
           (next-st (if have-state
                        (cond (playing 'playing) (active-p 'paused) (t 'idle))
                      prev-st))
           (next-dur (cond
                      ((> dur 0.0) dur)
                      ((and matched (> (or (plist-get matched :ms) 0) 0))
                       (/ (float (plist-get matched :ms)) 1000.0))
                      (t prev-dur)))
           (track-changed (and matched
                               (not (egaf-ncm-api--id-equal
                                     cur-id (and prev-song (plist-get prev-song :id)))))))
      (egaf-batch
        (unless (eq prev-st next-st)
          (egaf-set app :play-state next-st))
        (when (and active-p pos-raw (>= (abs (- pos prev-pos)) 0.35))
          (egaf-set app :pos-sec pos))
        (when (and active-p pos-raw)
          (egaf-set app :mpv-pos-sec pos))
        (when (and (> next-dur 0.0) (>= (abs (- next-dur prev-dur)) 0.5))
          (egaf-set app :dur-sec next-dur))
        (when (and vol-raw (>= (abs (- vol-raw prev-vol)) 0.5))
          (egaf-set app :volume vol-raw))
        (when (and spd (>= (abs (- spd (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))) 0.01))
          (egaf-set app :playback-speed spd))
        (when (and have-rep (not (eq (egaf-untracked (egaf-get app :repeat-mode)) rep)))
          (egaf-set app :repeat-mode rep))
        (when (and have-shuf (not (eq (not (not (egaf-untracked (egaf-get app :shuffle)))) shuf)))
          (egaf-set app :shuffle shuf))
        (when (and q (not (eq q (egaf-untracked (egaf-get app :queue)))))
          (egaf-set app :queue q))
        (when track-changed
          (egaf-set app :current-song matched)))
      (when pos-raw
        (setf (egaf-ncm-client-last-poll-pos client) pos))
      (when cur-id
        (egaf-ncm-api-load-lyric client app cur-id))
      ;; Sync Private FM index & auto-refill when mpv naturally advances through FM
      (when (and track-changed (egaf-ncm-client-fm-active client))
        (let* ((fm-pool (egaf-untracked (egaf-get app :fm-songs)))
               (fm-pos (and cur-id fm-pool
                            (cl-position cur-id fm-pool
                                         :key (lambda (s) (plist-get s :id))
                                         :test #'egaf-ncm-api--id-equal))))
          (when fm-pos
            (egaf-set app :fm-idx fm-pos)
            (egaf-ncm-api-fm-ensure-more client app fm-pos))))
      ;; `'after-track' sleep timer: disarm on idle, trigger on track change OR single-loop wrap
      (when (eq (egaf-untracked (egaf-get app :sleep-mode)) 'after-track)
        (cond
         ((and have-state (eq next-st 'idle))
          (setf (egaf-ncm-client-sleep-track-id client) nil)
          (egaf-set app :sleep-mode nil))
         ((and playing (egaf-ncm-client-sleep-track-id client)
               (or (and cur-id
                        (not (egaf-ncm-api--id-equal
                              cur-id (egaf-ncm-client-sleep-track-id client))))
                   (and (eq (egaf-untracked (egaf-get app :repeat-mode)) 'single)
                        pos-raw (> next-dur 10.0)
                        (> prev-poll-pos (- next-dur 6.0))
                        (< pos 5.0))))
          (egaf-ncm-api--begin-control client 1.4)
          (setf (egaf-ncm-client-sleep-track-id client) nil)
          (egaf-batch
            (egaf-set app :sleep-mode nil)
            (egaf-set app :play-state 'paused))
          (unless (egaf-ncm-api--mpv-send ["set_property" "pause" t])
            (egaf-ncm-api--run-node client '("player-ctl" "pause") #'ignore))
          (egaf-ncm-api-notify app "当前曲目已播完，已自动暂停" 'info 2.6))))
      (egaf-ncm-api--anchor-clock client app pos)
      (egaf-ncm-api-sync-lyric-scroll app))))

(defun egaf-ncm-api-poll-status (client app done &optional force)
  "Poll live `mpv' playback status over direct `mpv.sock' IPC (0 subprocesses).
Respects CLIENT's control generation and hold window unless FORCE is non-nil."
  (cond
   ((egaf-ncm-api--mock-p)
    (when (functionp done) (funcall done nil)))
   ((and (not force)
         (< (float-time) (or (egaf-ncm-client-poll-hold-until client) 0.0)))
    (when (functionp done) (funcall done nil)))
   ((or (process-live-p (egaf-ncm-client-mpv-poll-proc client))
        (egaf-process-live-p (egaf-ncm-client-status-job client))
        (egaf-ncm-client-win-polling client))
    (when (functionp done) (funcall done nil)))
   ((eq system-type 'windows-nt)
    (let ((gen (egaf-ncm-client-ctrl-gen client)))
      (setf (egaf-ncm-client-win-polling client) t)
      (egaf-ncm-api--run-node
       client '("player-status")
       (lambda (data err)
         (setf (egaf-ncm-client-win-polling client) nil)
         (when (and (egaf-live-p app)
                    (= gen (egaf-ncm-client-ctrl-gen client)))
           (let ((raw-props (and (null err) (listp data) (plist-get data :props))))
             (if (and (plist-get data :active) (listp raw-props) (>= (length raw-props) 10))
                 (let ((vec (make-vector 12 nil))
                       (seen (make-vector 12 nil)))
                   (cl-loop for v in raw-props for i from 1 while (< i 12) do
                            (unless (and (listp v) (plist-member v :__error))
                              (aset seen i t)
                              (aset vec i (if (eq v :false) nil v))))
                   (egaf-ncm-api--apply-mpv-props client app vec seen))
               (unless (or err (eq (egaf-untracked (egaf-get app :play-state)) 'idle))
                 (egaf-set app :play-state 'idle)
                 (egaf-ncm-api--stop-clock client)
                 (egaf-ncm-api--notify-emacs client app)))))
         (when (functionp done) (funcall done nil)))
       3.0)))
   (t
    (let* ((gen (egaf-ncm-client-ctrl-gen client))
           (sock (egaf-ncm-api--mpv-sock-path))
           (props (make-vector 12 nil))
           (seen (make-vector 12 nil))
           (count 0)
           (buf-str "")
           (finished nil)
           (finish
            (lambda (ok)
              (unless finished
                (setq finished t)
                (when (timerp (egaf-ncm-client-mpv-poll-timer client))
                  (ignore-errors (cancel-timer (egaf-ncm-client-mpv-poll-timer client)))
                  (setf (egaf-ncm-client-mpv-poll-timer client) nil))
                (when (process-live-p (egaf-ncm-client-mpv-poll-proc client))
                  (ignore-errors (delete-process (egaf-ncm-client-mpv-poll-proc client))))
                (setf (egaf-ncm-client-mpv-poll-proc client) nil)
                (when (and (egaf-live-p app)
                           (= gen (egaf-ncm-client-ctrl-gen client)))
                  (if (and ok (aref seen 1) (aref seen 2))
                      (egaf-ncm-api--apply-mpv-props client app props seen)
                    (unless (or (> count 0)
                                (eq (egaf-untracked (egaf-get app :play-state)) 'idle))
                      (egaf-set app :play-state 'idle)
                      (egaf-ncm-api--stop-clock client)
                      (egaf-ncm-api--notify-emacs client app))))
                (when (functionp done) (funcall done nil))))))
      (if (not (file-exists-p sock))
          (funcall finish nil)
        (condition-case nil
            (let ((proc (make-network-process
                         :name "egaf-mpv-poll"
                         :family 'local
                         :service sock
                         :coding 'utf-8-unix
                         :noquery t
                         :filter
                         (lambda (_p chunk)
                           (unless finished
                             (setq buf-str (concat buf-str chunk))
                             (let ((nl nil))
                               (while (and (not finished)
                                           (setq nl (string-search "\n" buf-str)))
                                 (let ((line (substring buf-str 0 nl)))
                                   (setq buf-str (substring buf-str (1+ nl)))
                                   (when (> (length line) 2)
                                     (condition-case nil
                                         (let* ((obj (json-parse-string
                                                      line :object-type 'plist
                                                      :null-object nil
                                                      :false-object nil))
                                                (rid (plist-get obj :request_id))
                                                (err-str (plist-get obj :error)))
                                           (when (and (integerp rid) (>= rid 1) (<= rid 11)
                                                      (not (aref seen rid)))
                                             (when (or (null err-str) (equal err-str "success"))
                                               (aset seen rid t)
                                               (aset props rid (plist-get obj :data)))
                                             (setq count (1+ count))
                                             (when (>= count 11)
                                               (funcall finish t))))
                                       (error nil))))))))
                         :sentinel
                         (lambda (_p _ev)
                           (unless finished
                             (funcall finish (> count 0)))))))
              (setf (egaf-ncm-client-mpv-poll-proc client) proc
                    (egaf-ncm-client-mpv-poll-timer client)
                    (run-at-time 0.45 nil (lambda () (funcall finish (> count 0)))))
              (process-send-string
               proc
               (concat
                "{\"command\":[\"get_property\",\"idle-active\"],\"request_id\":1}\n"
                "{\"command\":[\"get_property\",\"pause\"],\"request_id\":2}\n"
                "{\"command\":[\"get_property\",\"time-pos\"],\"request_id\":3}\n"
                "{\"command\":[\"get_property\",\"duration\"],\"request_id\":4}\n"
                "{\"command\":[\"get_property\",\"volume\"],\"request_id\":5}\n"
                "{\"command\":[\"get_property\",\"playlist-pos\"],\"request_id\":6}\n"
                "{\"command\":[\"get_property\",\"speed\"],\"request_id\":7}\n"
                "{\"command\":[\"get_property\",\"loop-file\"],\"request_id\":8}\n"
                "{\"command\":[\"get_property\",\"loop-playlist\"],\"request_id\":9}\n"
                "{\"command\":[\"get_property\",\"shuffle\"],\"request_id\":10}\n"
                "{\"command\":[\"get_property\",\"media-title\"],\"request_id\":11}\n")))
          (error (funcall finish nil))))))))

(defun egaf-ncm-api--playable-id-p (id)
  "Return non-nil if ID is a positive integer or numeric NetEase ID string."
  (or (and (integerp id) (> id 0))
      (and (stringp id) (string-match-p "\\`[1-9][0-9]*\\'" id))))

(defun egaf-ncm-api--sync-sleep-track (client app song)
  "Keep `'after-track' sleep target aligned with manually selected SONG."
  (when (and (egaf-ncm-client-p client)
             (eq (egaf-untracked (egaf-get app :sleep-mode)) 'after-track))
    (setf (egaf-ncm-client-sleep-track-id client)
          (and song (plist-get song :id)))))

(defun egaf-ncm-api-play-songs (client app songs &optional start-index fm-p)
  "Play SONGS list starting at 0-based START-INDEX via `mpv'.
Supports arbitrary playlist sizes (`192', `500', etc.) by keeping a contiguous
up-to-200-track window centered around START-INDEX with `--start' strictly
within `[1, (length window)]' and `:queue' 1:1 aligned with `mpv'."
  (when (consp songs)
    (egaf-ncm-api--begin-control client 45.0)
    (setf (egaf-ncm-client-fm-active client) (and fm-p t)
          (egaf-ncm-client-last-poll-pos client) 0.0)
    (let* ((start-gen (egaf-ncm-client-ctrl-gen client))
           (idx (max 0 (min (1- (length songs)) (or start-index 0))))
           (song (nth idx songs))
           (prog-id (plist-get song :program-id))
           ;; Filter out any negative temporary DOM draft placeholders while
           ;; tracking the exact 0-based position of `song' in `valid'.
           (valid-vec (vconcat
                       (cl-remove-if-not
                        (lambda (s) (egaf-ncm-api--playable-id-p (plist-get s :id)))
                        songs)))
           (vlen (length valid-vec))
           (v-idx (or (and (> vlen 0)
                           (cl-loop for i from 0 below vlen
                                    when (egaf-ncm-api--id-equal
                                          (plist-get (aref valid-vec i) :id)
                                          (plist-get song :id))
                                    return i))
                      0))
           (max-win 200)
           (win-start (if (<= vlen max-win)
                          0
                        (max 0 (min (- vlen max-win) (- v-idx (/ max-win 2))))))
           (win-end (min vlen (+ win-start max-win)))
           (win-songs (if prog-id
                          (list song)
                        (cl-loop for i from win-start below win-end
                                 collect (plist-put (copy-sequence (aref valid-vec i))
                                                    :idx (- i win-start)))))
           (rel-start (1+ (max 0 (- v-idx win-start))))
           (ids (unless prog-id
                  (mapconcat (lambda (s) (format "%s" (plist-get s :id)))
                             win-songs ","))))
      (if (and (not prog-id) (= vlen 0))
          (progn
            (setf (egaf-ncm-client-poll-hold-until client) 0.0)
            (egaf-ncm-api-notify app "当前列表没有可播放的在线曲目" 'warning 2.2))
        (egaf-ncm-api--sync-sleep-track client app song)
        (egaf-batch
          (egaf-set app :queue win-songs)
          (egaf-set app :current-song song)
          (egaf-set app :play-state 'playing)
          (egaf-set app :pos-sec 0.0)
          (egaf-set app :mpv-pos-sec 0.0)
          (let ((ms (plist-get song :ms)))
            (egaf-set app :dur-sec (if (and (numberp ms) (> ms 0))
                                       (/ (float ms) 1000.0)
                                     240.0))))
        (egaf-ncm-api--anchor-clock client app 0.0)
        (egaf-ncm-api-load-lyric client app (plist-get song :id))
        (if (egaf-ncm-api--mock-p)
            t
          (if (not (egaf-ncm-api--mpv-executable))
              (progn
                (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                (egaf-set app :play-state 'idle)
                (egaf-ncm-api--stop-clock client)
                (egaf-ncm-api--notify-emacs client app)
                (egaf-ncm-api-notify
                 app "未检测到 mpv 播放器，请先安装 mpv（如 brew install mpv）"
                 'warning 3.5))
            (egaf-ncm-api-notify app (format "正在播放：%s - %s"
                                             (plist-get song :name)
                                             (plist-get song :artist))
                                 'info 2.0)
            (egaf-ncm-api--run-node
             client
             (if prog-id
                 (list "player-episode" (format "%s" prog-id))
               (list "player-play-ids" ids "--start" (format "%d" rel-start)))
             (lambda (out err)
               (when (and (egaf-live-p app)
                          (= start-gen (egaf-ncm-client-ctrl-gen client)))
                 (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                 (cond
                  (err
                   (egaf-set app :play-state 'idle)
                   (egaf-ncm-api--stop-clock client)
                   (egaf-ncm-api--notify-emacs client app)
                   (egaf-ncm-api-notify
                    app (format "播放失败：%s"
                                (egaf-ncm-api--humanize-skill-error err))
                    'danger 3.2))
                  ((and (listp out) (eq (plist-get out :superseded) t))
                   nil)
                  (t
                   (setq egaf-ncm-api--queue-cache nil)
                   (egaf-ncm-api-poll-status client app nil t)))))
             45.0)))))))

(defun egaf-ncm-api-play-podcast-id (client app radio-id title)
  "Fetch latest episodes of podcast RADIO-ID and start playback immediately."
  (if (egaf-ncm-api--mock-p)
      (egaf-ncm-api-play-songs client app (egaf-ncm-api--mock-songs) 0)
    (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client))))
      (egaf-ncm-api-notify app (format "正在加载播客「%s」…" (or title "播客")) 'info 1.8)
      (egaf-ncm-api--run-node
       client (list "podcast" (format "%s" radio-id) "--limit" "15")
       (lambda (data err)
         (when (and (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-ctrl-gen client)))
           (let ((eps (and (null err)
                           (cl-loop for s in (plist-get data :songs)
                                    for i from 0
                                    collect (egaf-ncm-api--norm-song s i)))))
             (if eps
                 (egaf-ncm-api-play-songs client app eps 0)
               (egaf-ncm-api-notify app "该播客暂无可播放节目" 'warning 2.4)))))))))

(defun egaf-ncm-api-play-playlist-id (client app playlist-id title)
  "Fetch PLAYLIST-ID tracks and immediately start playing from track 0."
  (if (egaf-ncm-api--mock-p)
      (egaf-ncm-api-play-songs client app (egaf-ncm-api--mock-songs) 0)
    (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client))))
      (egaf-ncm-api-notify app (format "正在加载歌单「%s」…" title) 'info 1.8)
      (egaf-ncm-api--run-node
       client (list "playlist" (format "%s" playlist-id))
       (lambda (data err)
         (when (and (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-ctrl-gen client)))
           (let ((songs (and (null err)
                             (cl-loop for s in (plist-get data :songs)
                                      for i from 0
                                      collect (egaf-ncm-api--norm-song s i)))))
             (if songs
                 (egaf-ncm-api-play-songs client app songs 0)
               (egaf-ncm-api-notify app "该歌单暂无可播放曲目" 'warning 2.5)))))))))

(defun egaf-ncm-api-play-album-id (client app album-id title)
  "Fetch ALBUM-ID tracks and immediately start playing from track 0."
  (if (egaf-ncm-api--mock-p)
      (egaf-ncm-api-play-songs client app (egaf-ncm-api--mock-songs) 0)
    (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client))))
      (egaf-ncm-api-notify app (format "正在加载专辑「%s」…" (or title "专辑")) 'info 1.8)
      (egaf-ncm-api--run-node
       client (list "album" (format "%s" album-id))
       (lambda (data err)
         (when (and (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-ctrl-gen client)))
           (let ((songs (and (null err)
                             (cl-loop for s in (plist-get data :songs)
                                      for i from 0
                                      collect (egaf-ncm-api--norm-song s i)))))
             (if songs
                 (egaf-ncm-api-play-songs client app songs 0)
               (egaf-ncm-api-notify app "该专辑暂无可播放曲目" 'warning 2.5)))))))))

(defun egaf-ncm-api-toggle-play (client app)
  "Toggle playback immediately via direct `mpv.sock' IPC with zero bounce."
  (let ((st (egaf-untracked (egaf-get app :play-state)))
        (q (egaf-untracked (egaf-get app :queue))))
    (cond
     ((eq st 'playing)
      (egaf-ncm-api--begin-control client 1.2)
      (let ((cur-pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
        (egaf-set app :play-state 'paused)
        (egaf-ncm-api--anchor-clock client app cur-pos))
      (unless (egaf-ncm-api--mock-p)
        (unless (egaf-ncm-api--mpv-send ["set_property" "pause" t])
          (egaf-ncm-api--run-node client '("player-ctl" "pause") #'ignore))))
     ((eq st 'paused)
      (egaf-ncm-api--begin-control client 1.2)
      (let ((cur-pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0))))
        (egaf-set app :play-state 'playing)
        (egaf-ncm-api--anchor-clock client app cur-pos))
      (unless (egaf-ncm-api--mock-p)
        (unless (egaf-ncm-api--mpv-send ["set_property" "pause" :false])
          (egaf-ncm-api--run-node client '("player-ctl" "resume") #'ignore))))
     ((consp q)
      (let* ((cur (egaf-untracked (egaf-get app :current-song)))
             (start-i (or (and cur (cl-position (plist-get cur :id) q
                                                :key (lambda (s) (plist-get s :id))
                                                :test #'egaf-ncm-api--id-equal))
                          0)))
        (egaf-ncm-api-play-songs client app q start-i)))
     (t
      (egaf-ncm-api--begin-control client 1.2)
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node client '("player-ctl" "toggle") #'ignore))))))

(defun egaf-ncm-api-step (client app delta)
  "Advance playback by DELTA (+1 next, -1 previous) via instant `mpv.sock' IPC."
  (let* ((st (egaf-untracked (egaf-get app :play-state)))
         (q (egaf-untracked (egaf-get app :queue)))
         (shuf (egaf-untracked (egaf-get app :shuffle)))
         (cur (egaf-untracked (egaf-get app :current-song)))
         (n (length q))
         (cur-idx (or (and cur q
                           (cl-position (plist-get cur :id) q
                                        :key (lambda (s) (plist-get s :id))
                                        :test #'egaf-ncm-api--id-equal))
                      0))
         (next-idx (when (and (> n 0) (or (not shuf) (egaf-ncm-api--mock-p)))
                     (mod (+ cur-idx delta) n))))
    (if (and (eq st 'idle) (consp q) (not (egaf-ncm-api--mock-p)))
        (egaf-ncm-api-play-songs client app q (or next-idx 0)
                                 (egaf-ncm-client-fm-active client))
      (egaf-ncm-api--begin-control client 0.9)
      (let ((start-gen (egaf-ncm-client-ctrl-gen client)))
        (when next-idx
          (let ((song (nth next-idx q)))
            (egaf-ncm-api--sync-sleep-track client app song)
            (egaf-batch
              (egaf-set app :current-song song)
              (egaf-set app :play-state 'playing)
              (egaf-set app :pos-sec 0.0)
              (egaf-set app :mpv-pos-sec 0.0)
              (let ((ms (plist-get song :ms)))
                (egaf-set app :dur-sec (if (and (numberp ms) (> ms 0))
                                           (/ (float ms) 1000.0)
                                         240.0))))
            (egaf-ncm-api--anchor-clock client app 0.0)
            (egaf-ncm-api-load-lyric client app (plist-get song :id))))
        (unless (egaf-ncm-api--mock-p)
          (let ((sent (if (and (not shuf) next-idx)
                          (egaf-ncm-api--mpv-send (vector "set_property" "playlist-pos" next-idx))
                        (egaf-ncm-api--mpv-send
                         (vector (if (> delta 0) "playlist-next" "playlist-prev") "weak")))))
            (if sent
                (progn
                  (egaf-ncm-api--mpv-send ["set_property" "pause" :false])
                  (run-at-time
                   0.08 nil
                   (lambda ()
                     (when (and (egaf-live-p app)
                                (= start-gen (egaf-ncm-client-ctrl-gen client)))
                       (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                       (egaf-ncm-api-poll-status client app nil t)))))
              (egaf-ncm-api--run-node
               client (if (and (not shuf) next-idx)
                          (list "player-jump" (format "%d" (1+ next-idx)))
                        (list "player-ctl" (if (> delta 0) "next" "prev")))
               (lambda (_out _err)
                 (when (and (egaf-live-p app)
                            (= start-gen (egaf-ncm-client-ctrl-gen client)))
                   (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                   (egaf-ncm-api-poll-status client app nil t)))))))))))

(defun egaf-ncm-api-seek (client app sec)
  "Seek current track to absolute target SEC seconds via instant mpv IPC."
  (let* ((target (max 0.0 (float sec)))
         (st (egaf-untracked (egaf-get app :play-state))))
    (if (and (not (egaf-ncm-api--mock-p)) (eq st 'idle))
        (egaf-ncm-api-notify app "请先点击播放再拖动进度条" 'info 1.8)
      (egaf-ncm-api--begin-control client 1.0)
      (let ((start-gen (egaf-ncm-client-ctrl-gen client)))
        (setf (egaf-ncm-client-last-poll-pos client) target)
        (egaf-batch
          (egaf-set app :pos-sec target)
          (egaf-set app :mpv-pos-sec target))
        (egaf-ncm-api--anchor-clock client app target)
        (egaf-ncm-api-sync-lyric-scroll app)
        (unless (egaf-ncm-api--mock-p)
          (unless (egaf-ncm-api--mpv-send (vector "seek" target "absolute"))
            (egaf-ncm-api--run-node
             client (list "player-ctl" "seek" (format "%.2f" target) "absolute")
             (lambda (_out _err)
               (when (and (egaf-live-p app)
                          (= start-gen (egaf-ncm-client-ctrl-gen client)))
                 (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                 (egaf-ncm-api-poll-status client app nil t))))))))))

(defun egaf-ncm-api-seek-relative (client app delta-sec)
  "Seek current track relative to current position by DELTA-SEC seconds."
  (let* ((pos (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))
         (dur (max 1.0 (float (or (egaf-untracked (egaf-get app :dur-sec)) 240.0))))
         (target (max 0.0 (min dur (+ pos (float delta-sec))))))
    (egaf-ncm-api-seek client app target)))

(defun egaf-ncm-api-set-volume (client app vol)
  "Set playback volume to VOL in 0..100 via instant mpv IPC."
  (let ((v (max 0 (min 100 (round vol)))))
    (egaf-ncm-api--begin-control client 1.0)
    (egaf-set app :volume (float v))
    (unless (egaf-ncm-api--mock-p)
      (unless (egaf-ncm-api--mpv-send (vector "set_property" "volume" v))
        (egaf-ncm-api--run-node client (list "player-ctl" "volume" (format "%d" v)) #'ignore)))))

(defun egaf-ncm-api-adjust-volume (client app delta)
  "Adjust playback volume by DELTA percentage points (`-5' or `+5')."
  (let* ((cur (float (or (egaf-untracked (egaf-get app :volume)) 70.0)))
         (next (max 0.0 (min 100.0 (+ cur (float delta))))))
    (egaf-ncm-api-set-volume client app next)))

(defun egaf-ncm-api-set-quality (client app level)
  "Persist preferred playback quality LEVEL (`standard'/`lossless'/`hires')."
  (egaf-set app :audio-quality level)
  (egaf-ncm-api-notify
   app (format "音质已切换：%s（下一首生效）"
               (pcase level
                 ("hires" "Hi-Res") ("lossless" "无损 FLAC")
                 ("exhigh" "极高 320k") (_ "标准")))
   'success 2.2)
  (unless (egaf-ncm-api--mock-p)
    (egaf-ncm-api--run-node client (list "setup" "--quality" level) #'ignore)))

(defun egaf-ncm-api-play-collection-kind (client app kind title)
  "Fetch collection KIND (`daily', `liked', `fm', `recent') and play track 0."
  (if (egaf-ncm-api--mock-p)
      (egaf-ncm-api-play-songs client app (egaf-ncm-api--mock-songs) 0 (eq kind 'fm))
    (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client)))
          (args (pcase kind
                  ('daily  '("daily" "--limit" "40"))
                  ('liked  '("liked"))
                  ('fm     '("fm" "--limit" "15"))
                  ('recent '("recent"))
                  (_       '("daily" "--limit" "40")))))
      (egaf-ncm-api-notify app (format "正在加载「%s」…" title) 'info 1.8)
      (egaf-ncm-api--run-node
       client args
       (lambda (data err)
         (when (and (egaf-live-p app)
                    (= req-gen (egaf-ncm-client-ctrl-gen client)))
           (let* ((raw (and (null err)
                            (or (plist-get data :songs)
                                (plist-get data :data)
                                (and (listp data) (listp (car data)) data))))
                  (songs (cl-loop for s in raw
                                  for i from 0
                                  when (and (listp s) (plist-get s :id))
                                  collect (egaf-ncm-api--norm-song s i))))
             (if songs
                 (progn
                   (when (eq kind 'fm)
                     (egaf-batch
                       (egaf-set app :fm-songs songs)
                       (egaf-set app :fm-idx 0)))
                   (egaf-ncm-api-play-songs client app songs 0 (eq kind 'fm)))
               (egaf-ncm-api-notify
                app (format "加载「%s」失败，请确认已登录网易云账号" title)
                'warning 2.6)))))))))

(defun egaf-ncm-api-play-query (client app id-or-query)
  "Play numeric song ID or first search match for ID-OR-QUERY."
  (let* ((raw-str (string-trim (format "%s" (or id-or-query ""))))
         (num-p (string-match-p "\\`[0-9]+\\'" raw-str)))
    (cond
     ((string-empty-p raw-str)
      (user-error "Song ID or search query must not be empty"))
     ((egaf-ncm-api--mock-p)
      (let* ((mock (egaf-ncm-api--mock-songs))
             (hit (if num-p
                      (or (cl-find (string-to-number raw-str) mock
                                   :key (lambda (s) (plist-get s :id))
                                   :test #'egaf-ncm-api--id-equal)
                          (list :id (string-to-number raw-str)
                                :name (format "曲目 #%s" raw-str)
                                :artist "测试歌手" :album "测试专辑"
                                :ms 210000 :duration-str "03:30"))
                    (or (cl-find-if (lambda (s)
                                      (string-search (downcase raw-str)
                                                     (downcase (or (plist-get s :name) ""))))
                                    mock)
                        (car mock)))))
        (egaf-ncm-api-play-songs client app (cons hit (remove hit mock)) 0)))
     (num-p
      (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client))))
        (egaf-ncm-api--run-node
         client (list "play-ids" raw-str)
         (lambda (data _err)
           (when (and (egaf-live-p app)
                      (= req-gen (egaf-ncm-client-ctrl-gen client)))
             (let* ((s0 (car (plist-get data :songs)))
                    (song (if (and (listp s0) (plist-get s0 :id))
                              (egaf-ncm-api--norm-song s0 0)
                            (list :id (string-to-number raw-str)
                                  :name (format "曲目 #%s" raw-str)
                                  :artist "" :album "" :ms 240000
                                  :duration-str "04:00"))))
               (egaf-ncm-api-play-songs client app (list song) 0)))))))
     (t
      (let ((req-gen (cl-incf (egaf-ncm-client-ctrl-gen client))))
        (egaf-ncm-api-notify app (format "正在检索并点播：%s…" raw-str) 'info 1.8)
        (egaf-ncm-api--run-node
         client (list "raw" "cloudsearch/pc"
                      (json-encode `((s . ,raw-str) (type . 1) (limit . 15) (offset . 0))))
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (= req-gen (egaf-ncm-client-ctrl-gen client)))
             (let* ((res (and (null err) (plist-get data :result)))
                    (songs (cl-loop for s in (and (listp res) (plist-get res :songs))
                                    for i from 0
                                    when (and (listp s) (plist-get s :id))
                                    collect (egaf-ncm-api--norm-song s i))))
               (if songs
                   (egaf-ncm-api-play-songs client app songs 0)
                 (egaf-ncm-api-notify
                  app (format "未找到匹配「%s」的可播放歌曲" raw-str)
                  'warning 2.4)))))))))))

(defun egaf-ncm-api-resolve-song-query (client app query callback)
  "Resolve song ID or search text QUERY into a song plist and call CALLBACK."
  (let* ((raw-str (string-trim (format "%s" (or query ""))))
         (num-p (string-match-p "\\`[0-9]+\\'" raw-str)))
    (cond
     ((string-empty-p raw-str)
      (funcall callback nil "空曲目查询"))
     ((egaf-ncm-api--mock-p)
      (let* ((mock (egaf-ncm-api--mock-songs))
             (hit (if num-p
                      (or (cl-find (string-to-number raw-str) mock
                                   :key (lambda (s) (plist-get s :id))
                                   :test #'egaf-ncm-api--id-equal)
                          (list :id (string-to-number raw-str)
                                :name (format "曲目 #%s" raw-str)
                                :artist "测试歌手" :album "测试专辑"
                                :ms 210000 :duration-str "03:30"))
                    (or (cl-find-if
                         (lambda (s)
                           (or (string-search (downcase raw-str)
                                              (downcase (or (plist-get s :name) "")))
                               (string-search (downcase raw-str)
                                              (downcase (or (plist-get s :artist) "")))))
                         mock)
                        (list :id (+ 900000 (abs (sxhash raw-str)))
                              :name raw-str
                              :artist "检索曲目" :album "单曲"
                              :ms 240000 :duration-str "04:00")))))
        (funcall callback hit nil)))
     (num-p
      (egaf-ncm-api--run-node
       client (list "play-ids" raw-str)
       (lambda (data err)
         (when (egaf-live-p app)
           (let ((s0 (and (null err) (car (plist-get data :songs)))))
             (if (and (listp s0) (plist-get s0 :id))
                 (funcall callback (egaf-ncm-api--norm-song s0 0) nil)
               (funcall callback nil (or err "未找到该歌曲 ID"))))))))
     (t
      (egaf-ncm-api--run-node
       client (list "raw" "cloudsearch/pc"
                    (json-encode `((s . ,raw-str) (type . 1) (limit . 1) (offset . 0))))
       (lambda (data err)
         (when (egaf-live-p app)
           (let* ((res (and (null err) (plist-get data :result)))
                  (s0 (car (and (listp res) (plist-get res :songs)))))
             (if (and (listp s0) (plist-get s0 :id))
                 (funcall callback (egaf-ncm-api--norm-song s0 0) nil)
               (funcall callback nil (or err (format "未找到「%s」" raw-str))))))))))))

(defun egaf-ncm-api-set-repeat (client app mode)
  "Set playback repeat MODE explicitly (`list', `single', `shuffle', or `off')."
  (egaf-ncm-api--begin-control client 1.4)
  (let ((m (if (memq mode '(list single shuffle off)) mode 'list)))
    (if (eq m 'shuffle)
        (progn
          (egaf-batch (egaf-set app :shuffle t) (egaf-set app :repeat-mode 'list))
          (egaf-ncm-api-notify app "播放模式：随机播放" 'info 1.5)
          (unless (egaf-ncm-api--mock-p)
            (egaf-ncm-api--run-node client '("player-ctl" "repeat" "list") #'ignore)
            (egaf-ncm-api--run-node client '("player-ctl" "shuffle" "on") #'ignore)))
      (egaf-batch (egaf-set app :shuffle nil) (egaf-set app :repeat-mode m))
      (egaf-ncm-api-notify
       app (pcase m ('single "播放模式：单曲循环") ('list "播放模式：列表循环") (_ "播放模式：顺序播放"))
       'info 1.5)
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node client '("player-ctl" "shuffle" "off") #'ignore)
        (egaf-ncm-api--run-node client (list "player-ctl" "repeat" (symbol-name m)) #'ignore)))
    m))

(defun egaf-ncm-api-cycle-repeat (client app)
  "Cycle repeat / shuffle mode (`list' -> `single' -> `shuffle' -> `off')."
  (let* ((rep (egaf-untracked (egaf-get app :repeat-mode)))
         (shuf (egaf-untracked (egaf-get app :shuffle)))
         (next (cond
                (shuf 'off)
                ((eq rep 'list) 'single)
                ((eq rep 'single) 'shuffle)
                (t 'list))))
    (egaf-ncm-api-set-repeat client app next)))

(defun egaf-ncm-api-dislike (client app song-id)
  "Submit Private FM dislike for SONG-ID, remove from FM pool, and skip playback."
  (let* ((pool (or (egaf-untracked (egaf-get app :fm-songs)) nil))
         (idx (or (egaf-untracked (egaf-get app :fm-idx)) 0))
         (cur (egaf-untracked (egaf-get app :current-song)))
         (playing (eq (egaf-untracked (egaf-get app :play-state)) 'playing))
         (filtered (if (and song-id (> (length pool) 1))
                       (cl-remove song-id pool
                                  :key (lambda (s) (plist-get s :id))
                                  :test #'egaf-ncm-api--id-equal)
                     pool))
         (next-len (length filtered))
         (next-idx (if (> next-len 0)
                       (mod (if (< next-len (length pool)) idx (1+ idx)) next-len)
                     0)))
    (egaf-batch
      (when filtered (egaf-set app :fm-songs filtered))
      (egaf-set app :fm-idx next-idx))
    (egaf-ncm-api-fm-ensure-more client app next-idx)
    (when (and filtered
               (or playing
                   (and cur song-id (egaf-ncm-api--id-equal (plist-get cur :id) song-id))))
      (egaf-ncm-api-play-songs client app filtered next-idx t))
    (if (or (null song-id) (egaf-ncm-api--mock-p))
        (egaf-ncm-api-notify app "已跳过该曲目" 'info 1.6)
      (egaf-ncm-api--run-node
       client (list "dislike" (format "%s" song-id))
       (lambda (_out err)
         (when (egaf-live-p app)
           (if err
               (egaf-ncm-api-notify app "已本地跳过（登录后将同步不喜欢记录）" 'info 2.0)
             (egaf-ncm-api-notify app "已标记不喜欢并跳过" 'success 1.8))))))))

(defun egaf-ncm-api-toggle-like (client app song-id)
  "Toggle like status for SONG-ID."
  (when song-id
    (let* ((liked (egaf-untracked (egaf-get app :liked-ids)))
           (is-liked (cl-member song-id liked :test #'egaf-ncm-api--id-equal))
           (sid-str (format "%s" song-id)))
      (egaf-set app :liked-ids
                (if is-liked
                    (cl-remove song-id liked :test #'egaf-ncm-api--id-equal)
                  (cons song-id liked)))
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node
         client (if is-liked (list "like" sid-str "--unlike") (list "like" sid-str))
         (lambda (_out err)
           (when (egaf-live-p app)
             (if err
                 (let ((cur-liked (egaf-untracked (egaf-get app :liked-ids))))
                   ;; Targeted rollback for SONG-ID only (preserves concurrent toggles)
                   (egaf-set app :liked-ids
                             (if is-liked
                                 (if (cl-member song-id cur-liked :test #'egaf-ncm-api--id-equal)
                                     cur-liked
                                   (cons song-id cur-liked))
                               (cl-remove song-id cur-liked :test #'egaf-ncm-api--id-equal)))
                   (egaf-ncm-api-notify app "喜欢操作需要登录网易云账号（点击右上角「登录」）"
                                            'warning 2.4))
               (egaf-ncm-api-notify app (if is-liked "已取消喜欢" "已加入「我喜欢的音乐」")
                                        'success 1.8)))))))))

(defun egaf-ncm-api-set-liked-batch (client app songs like-p &optional on-error)
  "Batch-set red-heart status LIKE-P across SONGS."
  (when (consp songs)
    (if (egaf-ncm-api--mock-p)
        (egaf-ncm-api-notify
         app (format (if like-p "已批量加入红心 %d 首" "已批量取消红心 %d 首")
                     (length songs))
         'success 1.8)
      (let* ((ids (delq nil (mapcar (lambda (s) (plist-get s :id)) songs)))
             (rem (length ids))
             (ok-cnt 0)
             (first-err nil))
        (dolist (sid ids)
          (egaf-ncm-api--run-node
           client
           (if like-p
               (list "like" (format "%s" sid))
             (list "like" (format "%s" sid) "--unlike"))
           (lambda (_out err)
             (setq rem (1- rem))
             (if err
                 (unless first-err (setq first-err err))
               (setq ok-cnt (1+ ok-cnt)))
             (when (and (= rem 0) (egaf-live-p app))
               (if first-err
                   (progn
                     (when (functionp on-error) (funcall on-error first-err))
                     (egaf-ncm-api-notify
                      app (format "红心同步失败（成功 %d / %d），请检查登录状态"
                                  ok-cnt (length ids))
                      'warning 2.6))
                 (egaf-ncm-api-notify
                  app (format (if like-p "已批量加入红心 %d 首" "已批量取消红心 %d 首")
                              ok-cnt)
                  'success 1.8))))))))))

(defun egaf-ncm-api-queue-jump (client app idx)
  "Jump directly to 0-based queue index IDX."
  (let* ((q (egaf-untracked (egaf-get app :queue)))
         (song (and (>= idx 0) (< idx (length q)) (nth idx q))))
    (when song
      (egaf-ncm-api--begin-control client 1.8)
      (egaf-ncm-api--sync-sleep-track client app song)
      (let ((start-gen (egaf-ncm-client-ctrl-gen client))
            (ms (plist-get song :ms)))
        (egaf-batch
          (egaf-set app :current-song song)
          (egaf-set app :play-state 'playing)
          (egaf-set app :pos-sec 0.0)
          (egaf-set app :mpv-pos-sec 0.0)
          (egaf-set app :dur-sec (if (and (numberp ms) (> ms 0))
                                     (/ (float ms) 1000.0)
                                   240.0)))
        (egaf-ncm-api--anchor-clock client app 0.0)
        (egaf-ncm-api-load-lyric client app (plist-get song :id))
        (unless (egaf-ncm-api--mock-p)
          (egaf-ncm-api--run-node
           client (list "player-jump" (format "%d" (1+ idx)))
           (lambda (_out err)
             (when (and (egaf-live-p app)
                        (= start-gen (egaf-ncm-client-ctrl-gen client)))
               (if err
                   ;; Fallback cleanly to `play-songs' if external queue drifted
                   (egaf-ncm-api-play-songs client app q idx)
                 (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                 (egaf-ncm-api-poll-status client app nil t))))))))))

(defun egaf-ncm-api-queue-remove (client app idx)
  "Remove 0-based queue index IDX."
  (egaf-ncm-api--begin-control client 1.2)
  (let* ((start-gen (egaf-ncm-client-ctrl-gen client))
         (q (egaf-untracked (egaf-get app :queue)))
         (next (cl-loop for s in q for i from 0 unless (= i idx) collect s)))
    (egaf-set app :queue next)
    (unless (egaf-ncm-api--mock-p)
      (egaf-ncm-api--run-node
       client (list "player-remove" (format "%d" (1+ idx)))
       (lambda (_out _err)
         (when (and (egaf-live-p app)
                    (= start-gen (egaf-ncm-client-ctrl-gen client)))
           (setq egaf-ncm-api--queue-cache nil)
           (setf (egaf-ncm-client-poll-hold-until client) 0.0)
           (egaf-ncm-api-poll-status client app nil t)))))))

(defun egaf-ncm-api-queue-clear (client app)
  "Clear entire playback queue."
  (egaf-ncm-api--begin-control client 1.2)
  (setf (egaf-ncm-client-fm-active client) nil
        (egaf-ncm-client-sleep-track-id client) nil)
  (egaf-batch
    (egaf-set app :queue nil)
    (egaf-set app :play-state 'idle))
  (egaf-ncm-api--stop-clock client)
  (egaf-ncm-api--notify-emacs client app)
  (unless (egaf-ncm-api--mock-p)
    (egaf-ncm-api--run-node client '("player-clear") #'ignore)))

(defun egaf-ncm-api-queue-add-batch (client app songs)
  "Append multiple SONGS to the playback queue in exact order."
  (when (consp songs)
    (egaf-ncm-api--begin-control client 4.0)
    (let* ((q (egaf-untracked (egaf-get app :queue)))
           (valid (cl-remove-if-not
                   (lambda (s) (egaf-ncm-api--playable-id-p (plist-get s :id)))
                   songs))
           (n (length valid)))
      (when (> n 0)
        (egaf-set app :queue (append q valid))
        (egaf-ncm-api-notify app (format "已批量加入 %d 首歌曲到播放列表" n) 'success 2.0)
        (unless (egaf-ncm-api--mock-p)
          (let ((ids (mapconcat (lambda (s) (format "%s" (plist-get s :id))) valid ",")))
            (egaf-ncm-api--run-node
             client (list "player-add-ids" ids)
             (lambda (out err)
               (when (egaf-live-p app)
                 (setq egaf-ncm-api--queue-cache nil)
                 (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                 (if err
                     (egaf-ncm-api-notify
                      app (format "批量加入失败：%s" (egaf-ncm-api--humanize-skill-error err))
                      'warning 2.4)
                   (let ((skipped (or (and (listp out) (plist-get out :skipped)) 0)))
                     (when (> skipped 0)
                       (egaf-ncm-api-notify
                        app (format "已跳过 %d 首无版权/需 VIP 曲目" skipped) 'info 2.2))))))
             45.0)))))))

(defun egaf-ncm-api-queue-add (client app song)
  "Append SONG to the playback queue."
  (when song
    (let ((q (egaf-untracked (egaf-get app :queue))))
      (egaf-set app :queue (append q (list song)))
      (egaf-ncm-api-notify app (format "已加入播放列表：%s" (plist-get song :name))
                               'success 1.8)
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node
         client (list "player-add" (format "%s" (plist-get song :id))) #'ignore)))))

(defun egaf-ncm-api--reorder-list (lst from-idx to-idx)
  "Return new list with element at FROM-IDX moved to TO-IDX."
  (let* ((n (length lst))
         (f (max 0 (min (1- n) from-idx)))
         (tgt (max 0 (min (1- n) to-idx))))
    (if (or (< n 2) (= f tgt))
        lst
      (let* ((item (nth f lst))
             (without (cl-loop for x in lst for i from 0 unless (= i f) collect x))
             (out nil)
             (ins nil))
        (cl-loop for x in without for i from 0 do
                 (when (= i tgt)
                   (push item out)
                   (setq ins t))
                 (push x out))
        (unless ins (push item out))
        (nreverse out)))))

(defun egaf-ncm-api--sync-local-queue-file (from-idx to-idx)
  "Apply `(FROM-IDX -> TO-IDX)' reorder to local `queue.json' synchronously."
  (unless (egaf-ncm-api--mock-p)
    (condition-case nil
        (let* ((path (expand-file-name "queue.json" (egaf-ncm-api--local-dir)))
               (raw (when (file-readable-p path)
                      (let ((coding-system-for-read 'utf-8))
                        (with-temp-buffer
                          (insert-file-contents path)
                          (json-parse-buffer :object-type 'hash-table
                                             :array-type 'array
                                             :null-object :null
                                             :false-object :false))))))
          (when (hash-table-p raw)
            (let* ((songs-vec (gethash "songs" raw))
                   (songs (and (vectorp songs-vec) (append songs-vec nil))))
              (when (and songs (> (length songs) (max from-idx to-idx)))
                (puthash "songs"
                         (vconcat (egaf-ncm-api--reorder-list songs from-idx to-idx))
                         raw)
                (egaf-ncm-api--write-json-file path raw #o644)
                (setq egaf-ncm-api--queue-cache nil)))))
      (error nil))))

(defun egaf-ncm-api--song-to-queue-hash (song)
  "Serialize normalized SONG plist into a `queue.json'-compatible hash-table."
  (let ((ht (make-hash-table :test #'equal)))
    (puthash "id" (plist-get song :id) ht)
    (puthash "name" (or (plist-get song :name) "") ht)
    (puthash "artist" (or (plist-get song :artist) "") ht)
    (when (plist-get song :artist-id)
      (puthash "artistId" (plist-get song :artist-id) ht))
    (puthash "album" (or (plist-get song :album) "") ht)
    (when (plist-get song :album-id)
      (puthash "albumId" (plist-get song :album-id) ht))
    (puthash "ms" (or (plist-get song :ms) 240000) ht)
    (puthash "vip" (if (plist-get song :vip) t :false) ht)
    (puthash "cover" (or (plist-get song :cover-lg) (plist-get song :cover) "") ht)
    (puthash "level" (or (plist-get song :level) "lossless") ht)
    ht))

(defun egaf-ncm-api--write-local-queue-songs (songs)
  "Atomically write SONGS list to local `queue.json' and invalidate cache."
  (unless (egaf-ncm-api--mock-p)
    (condition-case nil
        (let* ((path (expand-file-name "queue.json" (egaf-ncm-api--local-dir)))
               (raw (or (when (file-readable-p path)
                          (let ((coding-system-for-read 'utf-8))
                            (with-temp-buffer
                              (insert-file-contents path)
                              (json-parse-buffer :object-type 'hash-table
                                                 :array-type 'array
                                                 :null-object :null
                                                 :false-object :false))))
                        (make-hash-table :test #'equal))))
          (when (hash-table-p raw)
            (puthash "songs"
                     (vconcat (mapcar #'egaf-ncm-api--song-to-queue-hash songs))
                     raw)
            (egaf-ncm-api--write-json-file path raw #o644)
            (setq egaf-ncm-api--queue-cache nil)))
      (error nil))))

(defun egaf-ncm-api-queue-reconcile (client app old-songs diff-items)
  "Atomically reconcile DIFF-ITEMS onto `:queue', `queue.json', and `mpv'.
Executes surviving removals and permutations in order over a single serialized
worker IPC connection so audio continues gaplessly on all platforms."
  (if (null diff-items)
      (egaf-ncm-api-queue-clear client app)
    (egaf-ncm-api--begin-control client 3.0)
    (let* ((old-n (length old-songs))
           (used-old (make-vector old-n nil))
           (surviving-old-indices nil)
           (next-queue nil)
           (pending-inserts nil)
           (out-i 0))
      ;; Match each `:existing' item to its first unused slot in `old-songs'
      (dolist (spec diff-items)
        (pcase (plist-get spec :kind)
          (:existing
           (let* ((obj (plist-get spec :object))
                  (sid (plist-get spec :id))
                  (old-i (cl-loop for i from 0 below old-n
                                  when (and (not (aref used-old i))
                                            (egaf-ncm-api--id-equal
                                             (plist-get (nth i old-songs) :id) sid))
                                  return i)))
             (when old-i
               (aset used-old old-i t)
               (push old-i surviving-old-indices))
             (push (plist-put (copy-sequence obj) :idx out-i) next-queue)
             (setq out-i (1+ out-i))))
          (:inserted-object
           (let ((obj (plist-put (copy-sequence (plist-get spec :object)) :idx out-i)))
             (push obj next-queue)
             (push (list :kind :object :target-idx out-i :song obj) pending-inserts)
             (setq out-i (1+ out-i))))
          (:inserted-text
           (let* ((qtxt (plist-get spec :text))
                  (ph-id (- -1000 out-i))
                  (ph (list :id ph-id :idx out-i
                            :name (format "正在检索：%s…" qtxt)
                            :artist "NetEase Search" :album ""
                            :ms 240000 :duration-str "--:--")))
             (push ph next-queue)
             (push (list :kind :text :target-idx out-i :placeholder-id ph-id :query qtxt)
                   pending-inserts)
             (setq out-i (1+ out-i))))))
      (setq surviving-old-indices (nreverse surviving-old-indices)
            next-queue (nreverse next-queue)
            pending-inserts (nreverse pending-inserts))
      (let* ((cur (egaf-untracked (egaf-get app :current-song)))
             (cur-still-there
              (and cur (cl-find (plist-get cur :id) next-queue
                                :key (lambda (s) (plist-get s :id))
                                :test #'egaf-ncm-api--id-equal))))
        (egaf-batch
          (egaf-set app :queue next-queue)
          (when (and cur (not cur-still-there))
            (egaf-set app :current-song (car next-queue)))))
      ;; 1. Single serialized batch of `playlist-remove' / `playlist-move' ops on `mpv'
      ;;    (surviving items only; worker's `player-add --insert' owns inserted songs)
      (unless (egaf-ncm-api--mock-p)
        (let ((mpv-ops nil))
          (cl-loop for i from (1- old-n) downto 0
                   unless (aref used-old i)
                   do (push (vector "playlist-remove" i) mpv-ops))
          (let ((cur-order (sort (copy-sequence surviving-old-indices) #'<))
                (m (length surviving-old-indices)))
            (dotimes (pos m)
              (let* ((want (nth pos surviving-old-indices))
                     (src (cl-position want cur-order :test #'=)))
                (when (and src (> src pos))
                  (push (vector "playlist-move" src pos) mpv-ops)
                  (setq cur-order
                        (let ((picked (nth src cur-order))
                              (without (cl-loop for x in cur-order for j from 0
                                                unless (= j src) collect x)))
                          (append (cl-subseq without 0 pos)
                                  (list picked)
                                  (cl-subseq without pos))))))))
          (let ((surviving-songs
                 (mapcar (lambda (oi) (nth oi old-songs)) surviving-old-indices)))
            (egaf-ncm-api--write-local-queue-songs surviving-songs))
          (when mpv-ops
            (egaf-ncm-api--run-node
             client (list "player-ops" (json-encode (vconcat (nreverse mpv-ops))))
             #'ignore))))
      ;; 2. Append & position newly inserted objects / search queries (worker owns queue.json!)
      (dolist (ins pending-inserts)
        (pcase (plist-get ins :kind)
          (:object
           (let* ((song (plist-get ins :song))
                  (tidx (plist-get ins :target-idx)))
             (unless (egaf-ncm-api--mock-p)
               (egaf-ncm-api--run-node
                client (list "player-add" (format "%s" (plist-get song :id))
                             "--insert" (format "%d" tidx))
                (lambda (_out err)
                  (when (egaf-live-p app)
                    (setq egaf-ncm-api--queue-cache nil)
                    (when err
                      (let ((cur-q (egaf-untracked (egaf-get app :queue))))
                        (egaf-set app :queue
                                  (cl-remove (plist-get song :id) cur-q
                                             :key (lambda (s) (plist-get s :id))
                                             :test #'egaf-ncm-api--id-equal :count 1)))
                      (egaf-ncm-api-notify
                       app (format "加入队列失败：%s" (plist-get song :name)) 'warning 2.2))))))))
          (:text
           (let ((ph-id (plist-get ins :placeholder-id))
                 (tidx (plist-get ins :target-idx))
                 (qtxt (plist-get ins :query)))
             (egaf-ncm-api-resolve-song-query
              client app qtxt
              (lambda (hit err)
                (when (egaf-live-p app)
                  (let ((cur-q (egaf-untracked (egaf-get app :queue))))
                    (if (or err (null hit))
                        (progn
                          (egaf-set app :queue
                                    (cl-remove ph-id cur-q
                                               :key (lambda (s) (plist-get s :id))
                                               :test #'equal))
                          (egaf-ncm-api-notify
                           app (format "未找到「%s」，已跳过" qtxt) 'warning 2.2))
                      (let ((replaced
                             (mapcar (lambda (s)
                                       (if (equal (plist-get s :id) ph-id)
                                           (plist-put (copy-sequence hit) :idx tidx)
                                         s))
                                     cur-q)))
                        (egaf-set app :queue replaced)
                        (unless (egaf-ncm-api--mock-p)
                          (egaf-ncm-api--run-node
                           client (list "player-add" (format "%s" (plist-get hit :id))
                                        "--insert" (format "%d" tidx))
                           (lambda (_o e2)
                             (when (egaf-live-p app)
                               (setq egaf-ncm-api--queue-cache nil)
                               (when e2
                                 (let ((q2 (egaf-untracked (egaf-get app :queue))))
                                   (egaf-set app :queue
                                             (cl-remove (plist-get hit :id) q2
                                                        :key (lambda (s) (plist-get s :id))
                                                        :test #'egaf-ncm-api--id-equal :count 1)))
                                 (egaf-ncm-api-notify
                                  app (format "无法播放「%s」，已跳过" (plist-get hit :name))
                                  'warning 2.2))))))))))))))))
      (egaf-ncm-api-notify
       app (format "已同步播放队列（共 %d 首）" (length next-queue)) 'success 1.8))))

(defun egaf-ncm-api-queue-move (client app from-idx to-idx)
  "Move queue item from 0-based FROM-IDX to TO-IDX and sync `mpv' & `queue.json'."
  (let* ((q (egaf-untracked (egaf-get app :queue)))
         (n (length q)))
    (when (and (>= from-idx 0) (< from-idx n)
               (>= to-idx 0) (< to-idx n)
               (/= from-idx to-idx))
      (egaf-ncm-api--begin-control client 1.5)
      (egaf-set app :queue (egaf-ncm-api--reorder-list q from-idx to-idx))
      (unless (egaf-ncm-api--mock-p)
        (let ((mpv-tgt (if (> to-idx from-idx) (1+ to-idx) to-idx)))
          (if (egaf-ncm-api--mpv-send (vector "playlist-move" from-idx mpv-tgt))
              (egaf-ncm-api--sync-local-queue-file from-idx to-idx)
            (egaf-ncm-api--run-node
             client (list "player-move" (format "%d" from-idx) (format "%d" to-idx))
             (lambda (_o _e) (setq egaf-ncm-api--queue-cache nil)))))))))

(defun egaf-ncm-api-queue-play-next (client app song)
  "Insert SONG right after the currently playing track (\"插播下一首\")."
  (when song
    (let* ((q (egaf-untracked (egaf-get app :queue)))
           (cur (egaf-untracked (egaf-get app :current-song)))
           (cur-idx (or (and cur q
                             (cl-position (plist-get cur :id) q
                                          :key (lambda (s) (plist-get s :id))
                                          :test #'egaf-ncm-api--id-equal))
                        -1))
           (existing-idx (and q (cl-position (plist-get song :id) q
                                             :key (lambda (s) (plist-get s :id))
                                             :test #'egaf-ncm-api--id-equal))))
      (cond
       ((null q)
        (egaf-ncm-api-play-songs client app (list song) 0))
       (existing-idx
        (let ((tgt (if (< existing-idx cur-idx) cur-idx (min (1- (length q)) (1+ cur-idx)))))
          (when (/= existing-idx tgt)
            (egaf-ncm-api-queue-move client app existing-idx tgt))
          (egaf-ncm-api-notify app (format "已移至下一首播放：%s" (plist-get song :name))
                                   'success 1.8)))
       (t
        (egaf-ncm-api--begin-control client 2.5)
        (let* ((ins (min (length q) (1+ cur-idx)))
               (next-q (append (cl-subseq q 0 ins) (list song) (cl-subseq q ins))))
          (egaf-set app :queue next-q)
          (egaf-ncm-api-notify app (format "下一首将播放：%s" (plist-get song :name))
                                   'success 1.8)
          (unless (egaf-ncm-api--mock-p)
            (egaf-ncm-api--run-node
             client (list "player-add" (format "%s" (plist-get song :id))
                          "--insert" (format "%d" ins))
             (lambda (_out err)
               (when (egaf-live-p app)
                 (setq egaf-ncm-api--queue-cache nil)
                 (setf (egaf-ncm-client-poll-hold-until client) 0.0)
                 (when err
                   (let ((cur-q (egaf-untracked (egaf-get app :queue))))
                     (egaf-set app :queue
                               (cl-remove (plist-get song :id) cur-q
                                          :key (lambda (s) (plist-get s :id))
                                          :test #'egaf-ncm-api--id-equal :count 1)))
                   (egaf-ncm-api-notify
                    app (format "插播失败：%s" (egaf-ncm-api--humanize-skill-error err))
                    'warning 2.4))))))))))))

(defconst egaf-ncm-api--eq-presets
  '((flat    . ("平直"   . ""))
    (pop     . ("流行"   . "lavfi=[equalizer=f=120:t=o:w=1.5:g=2,equalizer=f=1000:t=o:w=1.5:g=2,equalizer=f=4000:t=o:w=1.5:g=3,equalizer=f=10000:t=o:w=1.5:g=2]"))
    (rock    . ("摇滚"   . "lavfi=[equalizer=f=80:t=o:w=1.5:g=5,equalizer=f=500:t=o:w=1.5:g=-2,equalizer=f=3000:t=o:w=1.5:g=4,equalizer=f=10000:t=o:w=1.5:g=4]"))
    (vocal   . ("人声"   . "lavfi=[equalizer=f=200:t=o:w=1.5:g=-2,equalizer=f=1200:t=o:w=1.5:g=4,equalizer=f=3200:t=o:w=1.5:g=4,equalizer=f=8000:t=o:w=1.5:g=1]"))
    (bass    . ("重低音" . "lavfi=[equalizer=f=60:t=o:w=1.5:g=6,equalizer=f=150:t=o:w=1.5:g=5,equalizer=f=300:t=o:w=1.5:g=2]"))
    (classic . ("古典"   . "lavfi=[equalizer=f=100:t=o:w=1.5:g=3,equalizer=f=1000:t=o:w=1.5:g=-1,equalizer=f=6000:t=o:w=1.5:g=3,equalizer=f=12000:t=o:w=1.5:g=4]")))
  "Equalizer presets mapped to `(LABEL . MPV-AF-FILTER)'.")

(defun egaf-ncm-api-eq-label (preset)
  "Return Chinese display label for EQ PRESET symbol."
  (or (car (alist-get preset egaf-ncm-api--eq-presets)) "平直"))

(defun egaf-ncm-api-set-eq (client app preset)
  "Apply audio equalizer PRESET (`flat'/`pop'/`rock'/`vocal'/`bass'/`classic')."
  (let* ((entry (or (alist-get preset egaf-ncm-api--eq-presets)
                    (alist-get 'flat egaf-ncm-api--eq-presets)))
         (label (car entry))
         (af (cdr entry)))
    (egaf-set app :eq-preset (if (alist-get preset egaf-ncm-api--eq-presets) preset 'flat))
    (egaf-ncm-api-notify app (format "音效均衡器：%s" label) 'info 1.8)
    (unless (egaf-ncm-api--mock-p)
      (unless (egaf-ncm-api--mpv-send (vector "set_property" "af" af))
        (egaf-ncm-api--run-node client (list "player-ctl" "af" af) #'ignore)))))

(defun egaf-ncm-api-set-speed (client app speed)
  "Set playback speed multiplier SPEED (0.5..2.0) via instant `mpv.sock' IPC."
  (let ((sp (max 0.5 (min 2.0 (float (or speed 1.0))))))
    (egaf-ncm-api--begin-control client 1.2)
    (egaf-set app :playback-speed sp)
    (egaf-ncm-api--anchor-clock
     client app (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))
    (egaf-ncm-api-notify app (format "播放倍速：%.3gx" sp) 'info 1.6)
    (unless (egaf-ncm-api--mock-p)
      (unless (egaf-ncm-api--mpv-send (vector "set_property" "speed" sp))
        (egaf-ncm-api--run-node
         client (list "player-ctl" "speed" (format "%.2f" sp)) #'ignore)))))

(defun egaf-ncm-api-set-sleep (client app mode)
  "Configure sleep timer MODE: nil (off), `after-track', or minutes integer."
  (when (timerp (egaf-ncm-client-sleep-timer client))
    (ignore-errors (cancel-timer (egaf-ncm-client-sleep-timer client)))
    (setf (egaf-ncm-client-sleep-timer client) nil))
  (setf (egaf-ncm-client-sleep-track-id client) nil)
  (cond
   ((null mode)
    (egaf-set app :sleep-mode nil)
    (egaf-ncm-api-notify app "已取消定时关闭" 'info 1.6))
   ((eq mode 'after-track)
    (let ((cur (egaf-untracked (egaf-get app :current-song))))
      (if (and (not (egaf-ncm-api--mock-p)) (null (and cur (plist-get cur :id))))
          (progn
            (egaf-set app :sleep-mode nil)
            (egaf-ncm-api-notify app "当前没有正在播放的曲目" 'warning 1.8))
        (setf (egaf-ncm-client-sleep-track-id client) (and cur (plist-get cur :id)))
        (egaf-set app :sleep-mode 'after-track)
        (egaf-ncm-api-notify app "将在当前曲目播完后自动暂停" 'info 2.2))))
   ((and (numberp mode) (> mode 0))
    (let ((mins (round mode))
          (secs (* 60.0 (float mode))))
      (egaf-set app :sleep-mode (list :mins mins :until (+ (float-time) secs)))
      (egaf-ncm-api-notify app (format "已设定定时关闭：%d 分钟后暂停" mins) 'info 2.2)
      (unless (egaf-ncm-api--mock-p)
        (setf (egaf-ncm-client-sleep-timer client)
              (run-at-time
               secs nil
               (lambda ()
                 (setf (egaf-ncm-client-sleep-timer client) nil)
                 (when (egaf-live-p app)
                   (egaf-set app :sleep-mode nil)
                   (when (eq (egaf-untracked (egaf-get app :play-state)) 'playing)
                     (egaf-ncm-api-toggle-play client app))
                   (egaf-ncm-api-notify app "定时关闭时间到，已暂停播放" 'info 2.6))))))))))

(defun egaf-ncm-api-download-batch (client app songs)
  "Download SONGS sequentially in lossless FLAC with live progress pill."
  (when (consp songs)
    (if (and (not (egaf-ncm-api--mock-p)) (egaf-ncm-client-download-busy client))
        (egaf-ncm-api-notify app "已有批量下载任务正在进行中" 'info 1.8)
      (let* ((items (cl-subseq songs 0 (min 50 (length songs))))
             (total (length items)))
        (if (egaf-ncm-api--mock-p)
            (progn
              (egaf-set app :download-progress (list :done total :total total :name (plist-get (car items) :name)))
              (egaf-ncm-api-notify app (format "已批量下载 %d 首无损曲目" total) 'success 2.4)
              (egaf-set app :download-progress nil))
          (setf (egaf-ncm-client-download-busy client) t)
          (cl-labels
              ((step (idx rest ok-count)
                 (if (or (null rest) (not (egaf-live-p app)))
                     (progn
                       (setf (egaf-ncm-client-download-busy client) nil)
                       (when (egaf-live-p app)
                         (egaf-set app :download-progress nil)
                         (egaf-ncm-api-notify
                          app (format "批量下载完成：%d / %d 首成功" ok-count total)
                          'success 2.8)
                         (egaf-ncm-api-load-home client app)))
                   (let ((s (car rest)))
                     (egaf-set app :download-progress
                               (list :done idx :total total :name (or (plist-get s :name) "")))
                     (egaf-ncm-api--run-node
                      client (list "download-song" (format "%s" (plist-get s :id)))
                      (lambda (_out err)
                        (step (1+ idx) (cdr rest) (if err ok-count (1+ ok-count))))
                      180.0)))))
            (egaf-ncm-api-notify app (format "开始批量下载 %d 首无损歌曲…" total) 'info 2.0)
            (step 0 items 0)))))))

(defun egaf-ncm-api-delete-download (client app song)
  "Delete local downloaded audio file for SONG and update `:downloads'."
  (ignore client)
  (when song
    (let* ((sid (plist-get song :id))
           (path (or (plist-get song :file) (plist-get song :path)))
           (sname (or (plist-get song :name) "曲目"))
           (cur (egaf-untracked (egaf-get app :downloads))))
      (unless (egaf-ncm-api--mock-p)
        (when (and (stringp path) (file-exists-p path))
          (ignore-errors (delete-file path))))
      (egaf-set app :downloads
                (cl-remove-if (lambda (d)
                                (let ((dp (or (plist-get d :file) (plist-get d :path))))
                                  (or (and sid (egaf-ncm-api--id-equal (plist-get d :id) sid))
                                      (and path dp (equal dp path)))))
                              cur))
      (egaf-ncm-api-notify app (format "已删除本地文件：%s" sname) 'success 2.0))))

(defun egaf-ncm-api-download (client app song)
  "Download SONG in lossless FLAC quality to `egaf-ncm-download-dir'."
  (when song
    (egaf-ncm-api-notify app (format "开始下载无损：%s…" (plist-get song :name))
                             'info 2.2)
    (unless (egaf-ncm-api--mock-p)
      (egaf-ncm-api--run-node
       client (list "download-song" (format "%s" (plist-get song :id)))
       (lambda (_out err)
         (when (egaf-live-p app)
           (if err
               (egaf-ncm-api-notify app (format "下载失败：%s" (string-trim err))
                                        'danger 3.0)
             (egaf-ncm-api-notify app (format "下载完成：%s" (plist-get song :name))
                                      'success 2.4)
             (egaf-ncm-api-load-home client app))))
       180.0))))

(defun egaf-ncm-api--start-sms-cooldown (client app)
  "Start 60-second resend cooldown countdown on APP."
  (when (timerp (egaf-ncm-client-sms-timer client))
    (ignore-errors (cancel-timer (egaf-ncm-client-sms-timer client))))
  (egaf-set app :sms-cooldown 60)
  (setf (egaf-ncm-client-sms-timer client)
        (run-at-time
         1.0 1.0
         (lambda ()
           (if (not (egaf-live-p app))
               (when (timerp (egaf-ncm-client-sms-timer client))
                 (ignore-errors (cancel-timer (egaf-ncm-client-sms-timer client)))
                 (setf (egaf-ncm-client-sms-timer client) nil))
             (let ((rem (1- (or (egaf-untracked (egaf-get app :sms-cooldown)) 0))))
               (if (<= rem 0)
                   (progn
                     (egaf-set app :sms-cooldown 0)
                     (when (timerp (egaf-ncm-client-sms-timer client))
                       (ignore-errors (cancel-timer (egaf-ncm-client-sms-timer client)))
                       (setf (egaf-ncm-client-sms-timer client) nil)))
                 (egaf-set app :sms-cooldown rem))))))))

(defun egaf-ncm-api-sms-send (client app phone)
  "Send SMS verification code to PHONE."
  (let ((p (string-trim (or phone ""))))
    (if (not (string-match-p "\\`[0-9]\\{11\\}\\'" p))
        (progn
          (egaf-set app :login-status "请输入有效的 11 位手机号码")
          (egaf-ncm-api-notify app "请输入有效的 11 位手机号" 'warning 2.0))
      (egaf-set app :login-status "正在发送短信验证码…")
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node
         client (list "sms-send" p)
         (lambda (_out err)
           (when (egaf-live-p app)
             (if err
                 (let ((msg (format "发送失败：%s" (string-trim err))))
                   (egaf-set app :login-status msg)
                   (egaf-ncm-api-notify app msg 'danger 3.0))
               (egaf-set app :login-status "验证码已发送，请查看手机短信并输入 4–6 位验证码")
               (egaf-ncm-api--start-sms-cooldown client app)
               (egaf-focus app 'ncm-code-ed)
               (egaf-ncm-api-notify app "验证码已发送" 'success 2.2))))
         15.0)))))

(defun egaf-ncm-api-sms-login (client app phone code)
  "Complete SMS login with PHONE and CODE, then reload personal data."
  (let ((p (string-trim (or phone "")))
        (c (string-trim (or code ""))))
    (if (or (string-empty-p p) (string-empty-p c))
        (progn
          (egaf-set app :login-status "请先完整填写手机号与短信验证码")
          (egaf-ncm-api-notify app "请输入手机号和验证码" 'warning 2.0))
      (egaf-set app :login-status "正在验证登录…")
      (unless (egaf-ncm-api--mock-p)
        (egaf-ncm-api--run-node
         client (list "sms-login" p c)
         (lambda (_out err)
           (when (egaf-live-p app)
             (if err
                 (let ((msg (format "登录失败：%s" (string-trim err))))
                   (egaf-set app :login-status msg)
                   (egaf-ncm-api-notify app msg 'danger 3.0))
               (setq egaf-ncm-api--cookie-cache nil)
               (egaf-batch
                 (egaf-set app :login-open nil)
                 (egaf-set app :login-code "")
                 (egaf-set app :login-status nil))
               (egaf-ncm-api-notify app "登录成功，正在同步个人歌单" 'success 2.4)
               (egaf-ncm-api-load-home client app))))
         20.0)))))

(defun egaf-ncm-api-cookie-login (client app raw-cookie)
  "Verify and persist pasted NetEase Cookie / `MUSIC_U' token RAW-COOKIE."
  (let ((raw (string-trim (or raw-cookie ""))))
    (if (string-empty-p raw)
        (progn
          (egaf-set app :login-status "请先粘贴包含 MUSIC_U 的 Cookie 内容")
          (egaf-ncm-api-notify app "请先粘贴 MUSIC_U Cookie" 'warning 2.0))
      (egaf-set app :login-status "正在验证 Cookie 登录态…")
      (if (egaf-ncm-api--mock-p)
          (progn
            (egaf-batch
              (egaf-set app :login-open nil)
              (egaf-set app :login-cookie "")
              (egaf-set app :login-status nil)
              (egaf-set app :account (list :uid 10001 :nickname "测试乐迷")))
            (egaf-ncm-api-notify app "Cookie 登录成功" 'success 2.0))
        (egaf-ncm-api--run-node
         client (list "cookie-login" raw)
         (lambda (data err)
           (when (egaf-live-p app)
             (if err
                 (let ((msg (format "登录失败：%s" (string-trim err))))
                   (egaf-set app :login-status msg)
                   (egaf-ncm-api-notify app msg 'danger 3.0))
               (setq egaf-ncm-api--cookie-cache nil)
               (let ((nick (and (listp data) (plist-get data :nickname))))
                 (egaf-batch
                   (egaf-set app :login-open nil)
                   (egaf-set app :login-cookie "")
                   (egaf-set app :login-status nil))
                 (egaf-ncm-api-notify
                  app (if (and (stringp nick) (not (string-empty-p nick)))
                          (format "欢迎回来，%s！正在同步个人歌单" nick)
                        "Cookie 登录成功，正在同步个人歌单")
                  'success 2.4)
                 (egaf-ncm-api-load-home client app)))))
         15.0)))))

(defun egaf-ncm-api--qr-schedule-next (client app key deadline delay qr-gen)
  "Schedule next single-shot `qr-check' poll for KEY after DELAY seconds."
  (when (and (egaf-live-p app)
             (= qr-gen (egaf-ncm-client-qr-gen client))
             (egaf-untracked (egaf-get app :login-open))
             (eq (egaf-untracked (egaf-get app :login-tab)) 'qr)
             (equal key (egaf-untracked (egaf-get app :login-qr-key))))
    (when (timerp (egaf-ncm-client-qr-timer client))
      (ignore-errors (cancel-timer (egaf-ncm-client-qr-timer client)))
      (setf (egaf-ncm-client-qr-timer client) nil))
    (if (>= (float-time) deadline)
        (progn
          (egaf-ncm-api-qr-cancel client)
          (egaf-set app :login-status "二维码已超时，请点击「刷新二维码」或改用短信 / Cookie 登录"))
      (setf (egaf-ncm-client-qr-timer client)
            (run-at-time
             delay nil
             (lambda ()
               (setf (egaf-ncm-client-qr-timer client) nil)
               (egaf-ncm-api--qr-poll-once client app key deadline qr-gen)))))))

(defun egaf-ncm-api--qr-poll-once (client app key deadline qr-gen)
  "Run one non-blocking `qr-check' poll for KEY over the Keep-Alive worker."
  (when (and (egaf-live-p app)
             (= qr-gen (egaf-ncm-client-qr-gen client))
             (egaf-untracked (egaf-get app :login-open))
             (eq (egaf-untracked (egaf-get app :login-tab)) 'qr)
             (equal key (egaf-untracked (egaf-get app :login-qr-key))))
    (egaf-ncm-api--run-node
     client (list "qr-check" key)
     (lambda (out err)
       (when (and (egaf-live-p app)
                  (= qr-gen (egaf-ncm-client-qr-gen client))
                  (egaf-untracked (egaf-get app :login-open))
                  (eq (egaf-untracked (egaf-get app :login-tab)) 'qr)
                  (equal key (egaf-untracked (egaf-get app :login-qr-key))))
         (let ((st (and (null err) (listp out) (plist-get out :state)))
               (code (and (listp out) (plist-get out :code)))
               (msg (and (listp out) (plist-get out :message)))
               (nick (and (listp out) (plist-get out :nickname))))
           (pcase st
             ("waiting"
              (egaf-ncm-api--qr-schedule-next client app key deadline 1.5 qr-gen))
             ("scanned"
              (egaf-set app :login-status
                        (if (and (stringp nick) (not (string-empty-p nick)))
                            (format "已扫码（%s），请在手机上点击「确认登录」…" nick)
                          "已扫到二维码，请在手机上点击「确认登录」…"))
              (egaf-ncm-api--qr-schedule-next client app key deadline 1.2 qr-gen))
             ("ok"
              (egaf-ncm-api-qr-cancel client)
              (egaf-ncm-api-clear-cache client)
              (setq egaf-ncm-api--cookie-cache nil)
              (egaf-batch
                (egaf-set app :login-open nil)
                (egaf-set app :login-qr-key nil)
                (egaf-set app :login-status nil))
              (egaf-ncm-api-notify app "扫码登录成功，正在同步个人歌单" 'success 2.4)
              (egaf-ncm-api-load-home client app))
             ("risk"
              (egaf-ncm-api-qr-cancel client)
              (let ((txt (format "网易云风控拦截扫码登录（code=%s）：%s。请切换到「短信验证码」或「Cookie 直连」"
                                 (or code "风控")
                                 (or msg "请切换其他登录方式"))))
                (egaf-set app :login-status txt)
                (egaf-ncm-api-notify app "网易云风控拦截扫码，建议改用短信或 Cookie 直连" 'warning 3.5)))
             ("expired"
              (egaf-ncm-api-qr-cancel client)
              (egaf-set app :login-status "二维码已过期，请点击「刷新二维码」或改用短信登录"))
             ("error"
              (egaf-ncm-api-qr-cancel client)
              (egaf-set app :login-status
                        (format "扫码失败（code=%s）：%s"
                                (or code "?") (or msg err "接口异常"))))
             (_
              (egaf-ncm-api--qr-schedule-next client app key deadline 2.0 qr-gen))))))
     10.0)))

(defun egaf-ncm-api-qr-start (client app)
  "Generate a NetEase QR login PNG via built-in encoder and poll status."
  (egaf-ncm-api-qr-cancel client)
  (when-let* ((old-png (egaf-ncm-client-qr-last-png client)))
    (when (file-exists-p old-png) (ignore-errors (delete-file old-png)))
    (setf (egaf-ncm-client-qr-last-png client) nil))
  (let ((qr-gen (egaf-ncm-client-qr-gen client)))
    (egaf-batch
      (egaf-set app :login-qr-path nil)
      (egaf-set app :login-qr-key nil)
      (egaf-set app :login-status "正在生成登录二维码…"))
    (unless (egaf-ncm-api--mock-p)
      (let* ((dir (expand-file-name "qr" (or egaf-image-cache-dir temporary-file-directory)))
             (png (expand-file-name
                   (format "ncm-qr-%d.png" (floor (* 1000.0 (float-time))))
                   dir)))
        (make-directory dir t)
        (setf (egaf-ncm-client-qr-last-png client) png)
        (egaf-ncm-api--run-node
         client (list "qr-start" png)
         (lambda (data err)
           (when (and (egaf-live-p app)
                      (= qr-gen (egaf-ncm-client-qr-gen client))
                      (egaf-untracked (egaf-get app :login-open))
                      (eq (egaf-untracked (egaf-get app :login-tab)) 'qr))
             (let ((key (and (listp data) (plist-get data :key))))
               (if (or err (null key) (not (file-readable-p png)))
                   (egaf-set app :login-status
                             (format "二维码生成失败：%s" (or err "无法写入二维码图片")))
                 (egaf-batch
                   (egaf-set app :login-qr-key key)
                   (egaf-set app :login-qr-path png)
                   (egaf-set app :login-status "请打开手机网易云音乐 App 扫码登录"))
                 (egaf-ncm-api--qr-schedule-next
                  client app key (+ (float-time) 120.0) 1.5 qr-gen)))))
         15.0)))))

(provide 'egaf-ncm-api)
;;; egaf-ncm-api.el ends here
