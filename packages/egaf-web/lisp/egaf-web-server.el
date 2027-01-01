;;; egaf-web-server.el --- Gateway lifecycle, multi-tab sessions & URL router -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Core HTTP + binary WebSocket gateway controller, per-tab isolated session
;; pool (with warm F5 reload / reconnect retention), multi-surface `egaf-popup'
;; compositor, schema-typed URL `#key=val' deep-link router, and two-tier
;; device `localStorage' synchronization for `egaf-web'.
;; Uses exclusively public `egaf' and `egaf-remote-*' APIs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-util)
(require 'browse-url)
(require 'egfx)
(require 'egaf)
(require 'egaf-web-config)
(require 'egaf-web-protocol)
(require 'egaf-web-bridge)

(defcustom egaf-web-default-port 8765
  "Default TCP port used by `egaf-web-serve' when `:port' is omitted."
  :type 'integer
  :group 'egaf-web)

(defcustom egaf-web-default-host "127.0.0.1"
  "Default bind address used by `egaf-web-serve' when `:host' is omitted.
Binding to `127.0.0.1' allows local passwordless preview.  Binding to a
non-loopback address (such as `0.0.0.0') automatically enforces token
authentication."
  :type 'string
  :group 'egaf-web)

(defcustom egaf-web-session-isolation t
  "When non-nil, each browser tab owns an isolated session `egaf-app' view."
  :type 'boolean
  :group 'egaf-web)

(defcustom egaf-web-session-ttl 60.0
  "Seconds to keep an isolated tab session warm across F5 reloads/reconnects."
  :type 'number
  :group 'egaf-web)

(defconst egaf-web--package-root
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
  "Load-time `egaf-web' package root directory.")

(defvar egaf-web--process nil
  "Active Node.js gateway child process managed by `egaf-web-serve'.")

(defvar egaf-web--ipc-sock nil
  "Non-blocking binary loopback TCP socket connected to `egaf-web--process'.")

(defvar egaf-web--ipc-port nil
  "Local loopback TCP port exposed by `egaf-web--process' IPC server.")

(defvar egaf-web--ipc-secret nil
  "One-time random secret authenticating `egaf-web--ipc-sock'.")

(defvar egaf-web--node-bin nil
  "Resolved Node.js 18+ executable path running `egaf-web--process'.")

(defvar egaf-web--stdout-acc ""
  "Bootstrap stdout line accumulator for `egaf-web--process'.")

(defvar egaf-web--ipc-acc ""
  "Unibyte TCP packet accumulator for `egaf-web--ipc-sock'.")

(defvar egaf-web--rx-queue nil
  "FIFO queue of decoded JSON control strings awaiting sequential dispatch.")

(defvar egaf-web--rx-draining nil
  "Non-nil while draining `egaf-web--rx-queue'.")

(defvar egaf-web--state nil
  "Active server state plist tracking host, port, auth token, and apps.")

(defvar egaf-web--clients (make-hash-table :test #'eql)
  "Map client CID integer to active session state, surfaces, and frame queue.")

(defvar egaf-web--tab-sessions (make-hash-table :test #'equal)
  "Map `SESSION-ID' string to warm tab session `(:app :cid :timer :isolated)'.")

(defvar egaf-web--path-to-token (make-hash-table :test #'equal)
  "Map expanded local asset file path -> opaque gateway asset token.")

(defvar egaf-web--download-seq 0
  "Monotonic counter generating one-time browser file download tokens.")

(defvar egaf-web--asset-seq 0
  "Monotonic counter generating compact asset whitelist tokens.")

(defvar egaf-web--in-client-input nil
  "Non-nil while draining a browser input batch (defers flush to batch end).")

;;;; Helpers & Loopback Binary IPC Transport

(defun egaf-web--decode-mods (mask)
  "Decode browser modifier bitmask MASK into an `egfx' modifier symbol list."
  (when (and (integerp mask) (> mask 0))
    (let ((mods nil))
      (when (/= (logand mask 1) 0) (push 'shift mods))
      (when (/= (logand mask 2) 0) (push 'control mods))
      (when (/= (logand mask 4) 0) (push 'meta mods))
      (when (/= (logand mask 8) 0) (push 'super mods))
      (nreverse mods))))

(defun egaf-web--loopback-host-p (host)
  "Return non-nil when HOST is a local loopback address."
  (member (downcase (string-trim (or host "127.0.0.1")))
          '("127.0.0.1" "localhost" "::1" "[::1]")))

(defun egaf-web--generate-token (&optional len)
  "Generate a random alphanumeric token of length LEN (default 24)."
  (let* ((n (or len 24))
         (alphabet "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
         (out (make-string n ?a)))
    (dotimes (i n)
      (aset out i (aref alphabet (random (length alphabet)))))
    out))

(defun egaf-web--sha256 (str)
  "Return lowercase hex SHA-256 digest of UTF-8 STR."
  (secure-hash 'sha256 (encode-coding-string str 'utf-8-unix)))

(defun egaf-web--locate-script (rel-path)
  "Locate bundled REL-PATH inside `packages/egaf-web'."
  (or (egaf-nodejs-locate-script 'egaf-web rel-path egaf-web--package-root)
      (and egaf-web--package-root
           (let ((cand (expand-file-name rel-path egaf-web--package-root)))
             (and (file-exists-p cand) cand)))))

(defun egaf-web--server-script ()
  "Locate bundled `scripts/egaf-web-server.mjs' gateway script."
  (or (egaf-web--locate-script "scripts/egaf-web-server.mjs")
      (user-error "Cannot locate EGAF web gateway scripts/egaf-web-server.mjs")))

(defun egaf-web--mpv-script ()
  "Locate bundled `scripts/egaf-web-mpv' virtual MPV wrapper."
  (egaf-web--locate-script "scripts/egaf-web-mpv"))

(defun egaf-web--resolve-session-client (sess-id)
  "Resolve SESS-ID (integer CID or tab session string) to live client plist."
  (cond
   ((integerp sess-id)
    (gethash sess-id egaf-web--clients))
   ((stringp sess-id)
    (when-let* ((ts (gethash sess-id egaf-web--tab-sessions))
                (cid (plist-get ts :cid)))
      (gethash cid egaf-web--clients)))))

(defun egaf-web--ipc-live-p ()
  "Return non-nil when binary loopback IPC socket to Node is open."
  (and (processp egaf-web--ipc-sock)
       (eq (process-status egaf-web--ipc-sock) 'open)))

(defun egaf-web--send-json (alist)
  "Send control ALIST as a `[type=1][len:u32-le][utf8Json]' packet over IPC."
  (when (egaf-web--ipc-live-p)
    (let* ((jstr (encode-coding-string
                  (json-serialize alist :null-object nil :false-object :false)
                  'utf-8-unix t))
           (len (length jstr))
           (hdr (make-string 5 0)))
      (aset hdr 0 1)
      (egaf-web--put-i32 hdr 1 len)
      (process-send-string egaf-web--ipc-sock (concat hdr jstr)))))

(defun egaf-web--send-host (cid msg-alist &optional app-slug)
  "Send host-capability control MSG-ALIST to CID (`0' = broadcast APP-SLUG)."
  (when (and (integerp cid) (>= cid 0) (egaf-web--ipc-live-p))
    (egaf-web--send-json
     (if (and (= cid 0) (stringp app-slug) (not (string-empty-p app-slug)))
         `((op . "host") (cid . 0) (app . ,app-slug) (msg . ,msg-alist))
       `((op . "host") (cid . ,cid) (msg . ,msg-alist))))))

(defun egaf-web--register-asset (file-path)
  "Whitelist local FILE-PATH in Node gateway and return its asset URL."
  (when (and (stringp file-path) (not (string-empty-p file-path)))
    (let* ((abs (expand-file-name file-path))
           (tok (or (gethash abs egaf-web--path-to-token)
                    (let ((fresh (format "a%d_%s"
                                         (cl-incf egaf-web--asset-seq)
                                         (substring (egaf-web--sha256 abs)
                                                    0 12))))
                      (puthash abs fresh egaf-web--path-to-token)
                      (egaf-web--send-json
                       `((op . "assets")
                         (map . ((,(intern fresh) . ,abs)))))
                      fresh))))
      (concat "/_egaf/asset/" tok))))

(defun egaf-web--trigger-client-download (cid file-path &optional filename)
  "Register local FILE-PATH and trigger a browser download on client CID."
  (when (and (integerp cid)
             (gethash cid egaf-web--clients)
             (stringp file-path)
             (file-readable-p file-path))
    (let* ((abs (expand-file-name file-path))
           (fname (or (and (stringp filename) (not (string-empty-p filename))
                           (file-name-nondirectory filename))
                      (file-name-nondirectory abs)))
           (tok (format "dl%d_%s"
                        (cl-incf egaf-web--download-seq)
                        (egaf-web--generate-token 14))))
      (egaf-web--send-json
       `((op . "downloads")
         (map . ((,(intern tok) . ((path . ,abs) (filename . ,fname)))))))
      (egaf-web--send-host
       cid
       `((op . "download")
         (url . ,(concat "/_egaf/download/" tok))
         (filename . ,fname))))))

;;;; Schema-Typed URL Deep-Link Router (`#key=val&...')

(defun egaf-web--encode-route-alist (alist)
  "Encode bookmark ALIST into a clean `#key=val' URL hash string."
  (let ((parts nil))
    (dolist (pair alist)
      (when (and (consp pair) (symbolp (car pair)))
        (let ((k (symbol-name (car pair)))
              (v (cdr pair)))
          (cond
           ((null v) nil)
           ((eq v t)
            (push (concat (url-hexify-string k) "=true") parts))
           ((symbolp v)
            (push (concat (url-hexify-string k) "="
                          (url-hexify-string (symbol-name v)))
                  parts))
           ((numberp v)
            (push (concat (url-hexify-string k) "=" (format "%s" v)) parts))
           ((and (stringp v) (not (string-empty-p v)))
            (push (concat (url-hexify-string k) "=" (url-hexify-string v))
                  parts))))))
    (if parts
        (concat "#" (string-join (nreverse parts) "&"))
      "")))

(defun egaf-web--decode-route-hash (app hash-str)
  "Parse URL HASH-STR into a typed `:bookmark-jump' alist for APP."
  (let ((clean (string-trim (string-remove-prefix "#" (or hash-str "")))))
    (when (not (string-empty-p clean))
      (let* ((base-route (egaf-remote-app-route app))
             (schema (cdr-safe base-route))
             (out nil))
        (dolist (seg (split-string clean "&" t))
          (let ((eq-pos (string-match "=" seg)))
            (when eq-pos
              (let* ((raw-k (url-unhex-string (substring seg 0 eq-pos)))
                     (raw-v (url-unhex-string (substring seg (1+ eq-pos))))
                     (ksym (intern raw-k))
                     (has-base (assq ksym schema))
                     (sample (cdr has-base))
                     (typed
                      (cond
                       ((and (booleanp sample)
                             (member raw-v '("true" "false")))
                        (string= raw-v "true"))
                       ((or (and (symbolp sample) (not (booleanp sample)))
                            (memq ksym '(tab nav kind view proc-view mode)))
                        (intern raw-v))
                       ((or (numberp sample) (memq ksym '(pos song-id pid)))
                        (if (string-match-p "\\`[-+]?[0-9]+\\(?:\\.[0-9]+\\)?\\'"
                                            raw-v)
                            (string-to-number raw-v)
                          raw-v))
                       (t raw-v))))
                (push (cons ksym typed) out)))))
        (nreverse out)))))

(defun egaf-web--route-replace-only-p (prev-alist next-alist)
  "Return non-nil when PREV-ALIST and NEXT-ALIST differ only by playback `pos'."
  (and prev-alist next-alist
       (let ((strip (lambda (al)
                      (cl-remove 'pos al :key #'car-safe :test #'eq))))
         (equal (funcall strip prev-alist) (funcall strip next-alist)))))

(defun egaf-web--sync-client-route-and-prefs (client &optional initial-p)
  "Push any changed URL route or per-device appearance prefs for CLIENT."
  (let* ((cid (plist-get client :cid))
         (app (plist-get client :app))
         (slug (symbol-name (plist-get client :app-sym))))
    (when (egaf-live-p app)
      ;; 1. Per-device appearance -> browser `localStorage'
      (let ((cur-app-pr (egaf-remote-app-appearance app))
            (prev-pr (plist-get client :last-appearance)))
        (unless (equal cur-app-pr prev-pr)
          (plist-put client :last-appearance cur-app-pr)
          (unless initial-p
            (let ((th (plist-get cur-app-pr :theme))
                  (fp (plist-get cur-app-pr :font-preset))
                  (sc (plist-get cur-app-pr :scale)))
              (egaf-web--send-host
               cid
               `((op . "device_prefs")
                 (prefs . ((theme . ,(symbol-name (or th 'emacs)))
                           (fontPreset . ,(symbol-name (or fp 'system)))
                           (uiScale . ,(if (numberp sc) sc "auto"))))))))))
      ;; 2. Bookmark route -> browser URL `#hash' & History API
      (when-let* ((route (egaf-remote-app-route app)))
        (let* ((title-prefix (car-safe route))
               (alist (cdr-safe route))
               (hash (egaf-web--encode-route-alist alist))
               (prev-hash (plist-get client :last-route-hash))
               (prev-alist (plist-get client :last-route-alist)))
          (unless (equal hash prev-hash)
            (let ((rep (or initial-p
                           (egaf-web--route-replace-only-p prev-alist alist)))
                  (full-title (if (and (stringp title-prefix)
                                       (not (string-empty-p title-prefix)))
                                  (format "%s · EGAF" title-prefix)
                                (format "%s · EGAF" slug))))
              (plist-put client :last-route-hash hash)
              (plist-put client :last-route-alist (copy-tree alist))
              (egaf-web--send-host
               cid
               `((op . "route_sync")
                 (hash . ,hash)
                 (title . ,full-title)
                 (replace . ,(if rep t :false)))))))))))

;;;; Multi-Surface Frame Flush & Popup Virtual Window Compositor

(defun egaf-web--effective-ime-rect (client)
  "Compute CSS viewport `(X Y W H)' IME caret rect across CLIENT's surfaces."
  (let ((top-modal (cl-find-if
                    (lambda (s)
                      (and (plist-get s :visible)
                           (plist-get s :modal)
                           (egaf-popup-live-p (plist-get s :popup))))
                    (plist-get client :popups))))
    (if top-modal
        (let ((r (plist-get top-modal :ime-rect)))
          (and (consp r) (>= (length r) 4)
               (list (+ (float (or (plist-get top-modal :x) 0.0))
                        (float (nth 0 r)))
                     (+ (float (or (plist-get top-modal :y) 0.0))
                        (float (nth 1 r)))
                     (float (nth 2 r))
                     (float (nth 3 r)))))
      (let* ((r (plist-get client :base-ime-rect))
             (app (plist-get client :app))
             (sc (float (or (and (egaf-live-p app)
                                 (plist-get (egaf-remote-app-appearance app)
                                            :effective-scale))
                            1.0))))
        (and (consp r) (>= (length r) 4)
             (list (* (float (nth 0 r)) sc)
                   (* (float (nth 1 r)) sc)
                   (* (float (nth 2 r)) sc)
                   (* (float (nth 3 r)) sc)))))))

(defun egaf-web--flush-client-frame (client)
  "Flush queued base + popup surface deltas and metadata for CLIENT over TCP."
  (when (plist-get client :timer)
    (ignore-errors (cancel-timer (plist-get client :timer)))
    (plist-put client :timer nil))
  (when (egaf-web--ipc-live-p)
    (let ((cid (plist-get client :cid))
          (base-ops (nreverse (plist-get client :pending-ops)))
          (destroyed-sids (nreverse (plist-get client :destroyed-sids)))
          (meta (plist-get client :pending-meta))
          (popups (plist-get client :popups))
          (pos 17)
          (cur-sid 0)
          (soff 0)
          (str-chunks nil))
      (plist-put client :pending-ops nil)
      (plist-put client :destroyed-sids nil)
      (plist-put client :pending-meta nil)
      (cl-labels
          ((push-str (s)
             (let* ((ub (if (and (stringp s) (> (length s) 0))
                            (encode-coding-string s 'utf-8-unix t)
                          ""))
                    (blen (min 65535 (length ub)))
                    (cur-off soff))
               (when (> blen 0)
                 (when (< blen (length ub))
                   (setq ub (substring ub 0 blen)))
                 (push ub str-chunks)
                 (setq soff (+ soff blen)))
               (cons cur-off blen)))
           (select-sid (sid)
             (unless (= cur-sid sid)
               (let ((b (egaf-web--ensure-pack-cap (+ pos 8))))
                 (egaf-web--put-u8 b pos 20)
                 (egaf-web--put-u8 b (+ pos 1) sid)
                 (setq pos (+ pos 2)
                       cur-sid sid)))))
        (dolist (dsid destroyed-sids)
          (let ((b (egaf-web--ensure-pack-cap (+ pos 8))))
            (egaf-web--put-u8 b pos 22)
            (egaf-web--put-u8 b (+ pos 1) dsid)
            (setq pos (+ pos 2))))

        (when base-ops
          (select-sid 0)
          (setq pos (egaf-web--pack-ops-into base-ops pos #'push-str))
          (setq pos (egaf-web--pack-scroll-zones
                     (egaf-remote-view-scroll-zones (plist-get client :peer))
                     pos)))

        (dolist (surf (reverse popups))
          (let ((sid (plist-get surf :sid))
                (cfg-dirty (plist-get surf :config-dirty))
                (s-ops (nreverse (plist-get surf :pending-ops))))
            (plist-put surf :config-dirty nil)
            (plist-put surf :pending-ops nil)
            (when cfg-dirty
              (let* ((b (egaf-web--ensure-pack-cap (+ pos 48)))
                     (flags (logior (if (plist-get surf :visible) 1 0)
                                    (if (plist-get surf :modal) 2 0)
                                    (if (plist-get surf :shadow) 4 0)))
                     (scrim4 (if (plist-get surf :modal)
                                 (egaf-web--color-rgba4
                                  (plist-get surf :scrim)
                                  egaf-web--default-scrim-rgba4)
                               egaf-web--transparent-rgba4))
                     (bg4 (egaf-web--color-rgba4
                           (plist-get surf :bg)
                           egaf-web--fallback-rgba4)))
                (egaf-web--put-u8   b pos 21)
                (egaf-web--put-u8   b (+ pos 1) sid)
                (egaf-web--put-u8   b (+ pos 2) flags)
                (egaf-web--put-i32  b (+ pos 3) (or (plist-get surf :z) 1))
                (egaf-web--put-q6   b (+ pos 7) (or (plist-get surf :x) 0.0))
                (egaf-web--put-q6   b (+ pos 11) (or (plist-get surf :y) 0.0))
                (egaf-web--put-q6   b (+ pos 15) (or (plist-get surf :w) 320.0))
                (egaf-web--put-q6   b (+ pos 19) (or (plist-get surf :h) 240.0))
                (egaf-web--put-q6   b (+ pos 23) (or (plist-get surf :rad) 8.0))
                (egaf-web--put-rgba b (+ pos 27) scrim4)
                (egaf-web--put-rgba b (+ pos 31) bg4)
                (setq pos (+ pos 35))))
            (when s-ops
              (select-sid sid)
              (setq pos (egaf-web--pack-ops-into s-ops pos #'push-str))
              (setq pos (egaf-web--pack-scroll-zones
                         (egaf-remote-view-scroll-zones (plist-get surf :peer))
                         pos)))))

        (when meta
          (let ((b (egaf-web--ensure-pack-cap (+ pos 64))))
            (when (plist-member meta :cursor)
              (let* ((cur (plist-get meta :cursor))
                     (cstr (cond ((symbolp cur) (symbol-name cur))
                                 ((stringp cur) cur)
                                 (t "default")))
                     (cslice (push-str cstr)))
                (egaf-web--put-u8  b pos 16)
                (egaf-web--put-i32 b (+ pos 1) (car cslice))
                (egaf-web--put-u16 b (+ pos 5) (cdr cslice))
                (setq pos (+ pos 7))))
            (when (plist-member meta :ime-sync)
              (let ((r (egaf-web--effective-ime-rect client)))
                (egaf-web--put-u8 b pos 17)
                (if (and (consp r) (>= (length r) 4))
                    (progn
                      (egaf-web--put-u8 b (+ pos 1) 1)
                      (egaf-web--put-clip b (+ pos 2) r)
                      (setq pos (+ pos 18)))
                  (egaf-web--put-u8 b (+ pos 1) 0)
                  (setq pos (+ pos 2)))))
            (when (plist-member meta :title)
              (let ((tslice (push-str (or (plist-get meta :title) ""))))
                (egaf-web--put-u8  b pos 18)
                (egaf-web--put-i32 b (+ pos 1) (car tslice))
                (egaf-web--put-u16 b (+ pos 5) (cdr tslice))
                (setq pos (+ pos 7)))))))

      (when (> pos 17)
        (let* ((buf egaf-web--pack-buf)
               (sbin (cond ((null str-chunks) "")
                           ((null (cdr str-chunks)) (car str-chunks))
                           (t (apply #'concat (nreverse str-chunks)))))
               (slen (length sbin))
               (ops-end-rel (- pos 9))
               (pkt-len (+ (- pos 5) slen)))
          (egaf-web--put-u8  buf 0 2)
          (egaf-web--put-i32 buf 1 pkt-len)
          (egaf-web--put-i32 buf 5 cid)
          (egaf-web--put-u8  buf 9  ?E)
          (egaf-web--put-u8  buf 10 ?G)
          (egaf-web--put-u8  buf 11 ?F)
          (egaf-web--put-u8  buf 12 ?1)
          (egaf-web--put-i32 buf 13 ops-end-rel)
          (process-send-string
           egaf-web--ipc-sock
           (if (= slen 0)
               (substring buf 0 pos)
             (concat (substring buf 0 pos) sbin)))
          t)))))

(defun egaf-web--schedule-client-flush (client)
  "Schedule or immediately execute a binary frame flush for CLIENT."
  (cond
   (egaf-web--in-client-input nil)
   ((or noninteractive (not (display-graphic-p)))
    (egaf-web--flush-client-frame client))
   ((not (timerp (plist-get client :timer)))
    (plist-put client :timer
               (run-at-time 0 nil #'egaf-web--flush-client-frame client)))))

(defun egaf-web--enqueue-surface-out (cid sid kind data)
  "Queue outgoing `:scene', `:cursor', or `:ime-rect' DATA for CID surface SID."
  (when-let* ((client (gethash cid egaf-web--clients)))
    (if (= sid 0)
        (pcase kind
          (:scene
           (let ((acc (plist-get client :pending-ops)))
             (dolist (op data) (setq acc (cons op acc)))
             (plist-put client :pending-ops acc)))
          (:cursor
           (when (eql (or (plist-get client :hover-sid) 0) 0)
             (plist-put client :pending-meta
                        (plist-put (plist-get client :pending-meta)
                                   :cursor data))))
          (:ime-rect
           (plist-put client :base-ime-rect data)
           (plist-put client :pending-meta
                      (plist-put (plist-get client :pending-meta)
                                 :ime-sync t))))
      (when-let* ((surf (cl-find sid (plist-get client :popups)
                                 :key (lambda (s) (plist-get s :sid))
                                 :test #'eql)))
        (pcase kind
          (:scene
           (let ((acc (plist-get surf :pending-ops)))
             (dolist (op data) (setq acc (cons op acc)))
             (plist-put surf :pending-ops acc)))
          (:cursor
           (when (eql (plist-get client :hover-sid) sid)
             (plist-put client :pending-meta
                        (plist-put (plist-get client :pending-meta)
                                   :cursor data))))
          (:ime-rect
           (plist-put surf :ime-rect data)
           (plist-put client :pending-meta
                      (plist-put (plist-get client :pending-meta)
                                 :ime-sync t))))))
    (egaf-web--schedule-client-flush client)))

(defun egaf-web--alloc-surface-id (client)
  "Allocate an unused floating surface ID (`1..254') on CLIENT."
  (let ((used (mapcar (lambda (s) (plist-get s :sid))
                      (plist-get client :popups)))
        (cand 1)
        (found nil))
    (while (and (<= cand 254) (null found))
      (if (memql cand used)
          (setq cand (1+ cand))
        (setq found cand)))
    (or found 254)))

(defun egaf-web--popup-session-info (sess)
  "Return `(SESS VW VH)' for active Web session SESS."
  (when-let* ((client (and (consp sess)
                           (eq (car sess) 'web)
                           (egaf-web--resolve-session-client (cdr sess)))))
    (list (plist-get client :session-token)
          (plist-get client :vw)
          (plist-get client :vh))))

(defun egaf-web--popup-session-live-p (_popup sess)
  "Return non-nil while POPUP's owning Web session SESS remains live."
  (and (consp sess)
       (eq (car sess) 'web)
       (not (null (egaf-web--resolve-session-client (cdr sess))))))

(defun egaf-web--popup-lifecycle (action popup &rest args)
  "Sync remote-hosted `egaf-popup' POPUP lifecycle ACTION with Web client."
  (let* ((sess (or (and (eq action :open) (car args))
                   (egaf-remote-popup-op :session popup)
                   (egaf-remote-active-session)))
         (client (and (consp sess)
                      (eq (car sess) 'web)
                      (egaf-web--resolve-session-client (cdr sess))))
         (cid (and client (plist-get client :cid)))
         (sess-tok (and client (plist-get client :session-token))))
    (when client
      (pcase action
        (:open
         (let* ((rx (nth 1 args))
                (ry (nth 2 args))
                (rw (nth 3 args))
                (rh (nth 4 args))
                (st (nth 5 args))
                (papp (egaf-popup-app popup))
                (modal-p (not (egaf-popup-modeless popup)))
                (scrim (and modal-p (egaf-remote-popup-op :scrim popup st)))
                (bg (or (plist-get st :surface) (plist-get st :surface-chrome)
                        (plist-get st :bg) "#1a1f2b"))
                (rad (float (or (plist-get st :radius-card) 8.0)))
                (z (let ((nz (1+ (or (plist-get client :z-seq) 0))))
                     (plist-put client :z-seq nz)
                     nz))
                (existing (cl-find popup (plist-get client :popups)
                                   :key (lambda (s) (plist-get s :popup))
                                   :test #'eq))
                (surf (or existing
                          (list :sid (egaf-web--alloc-surface-id client)
                                :popup popup
                                :app papp
                                :peer nil
                                :canvas nil
                                :pending-ops nil
                                :ime-rect nil))))
           (plist-put surf :visible t)
           (plist-put surf :modal modal-p)
           (plist-put surf :shadow t)
           (plist-put surf :z z)
           (plist-put surf :x (float rx))
           (plist-put surf :y (float ry))
           (plist-put surf :w (float rw))
           (plist-put surf :h (float rh))
           (plist-put surf :rad rad)
           (plist-put surf :scrim scrim)
           (plist-put surf :bg bg)
           (plist-put surf :config-dirty t)
           (plist-put client :popups
                      (cons surf (delq surf (plist-get client :popups))))
           (let ((sid (plist-get surf :sid))
                 (cv (plist-get surf :canvas)))
             (if (and cv (egfx-live-p cv))
                 (progn
                   (egfx-dispatch-event
                    cv (list :type 'resize :width (float rw) :height (float rh)))
                   (egaf-refresh papp))
               (let ((pair (let ((egaf-web--in-client-input t))
                             (egaf-remote-attach-view
                              papp
                              :id sess-tok
                              :width (float rw)
                              :height (float rh)
                              :scale 1.0
                              :on-scene
                              (lambda (kind data)
                                (egaf-web--enqueue-surface-out
                                 cid sid kind data))))))
                 (plist-put surf :peer (car pair))
                 (plist-put surf :canvas (cdr pair)))))
           (plist-put client :pending-meta
                      (plist-put (plist-get client :pending-meta) :ime-sync t))
           (egaf-web--schedule-client-flush client)))

        (:move
         (when-let* ((surf (cl-find popup (plist-get client :popups)
                                    :key (lambda (s) (plist-get s :popup))
                                    :test #'eq)))
           (plist-put surf :x (float (nth 0 args)))
           (plist-put surf :y (float (nth 1 args)))
           (plist-put surf :config-dirty t)
           (when (plist-get surf :ime-rect)
             (plist-put client :pending-meta
                        (plist-put (plist-get client :pending-meta)
                                   :ime-sync t)))
           (egaf-web--schedule-client-flush client)))

        (:resize
         (when-let* ((surf (cl-find popup (plist-get client :popups)
                                    :key (lambda (s) (plist-get s :popup))
                                    :test #'eq)))
           (let ((rx (float (nth 0 args)))
                 (ry (float (nth 1 args)))
                 (rw (float (nth 2 args)))
                 (rh (float (nth 3 args)))
                 (cv (plist-get surf :canvas)))
             (plist-put surf :x rx)
             (plist-put surf :y ry)
             (plist-put surf :w rw)
             (plist-put surf :h rh)
             (plist-put surf :config-dirty t)
             (when (and cv (egfx-live-p cv))
               (egfx-dispatch-event
                cv (list :type 'resize :width rw :height rh)))
             (egaf-web--schedule-client-flush client))))

        ((or :close :destroy)
         (when-let* ((surf (cl-find popup (plist-get client :popups)
                                    :key (lambda (s) (plist-get s :popup))
                                    :test #'eq)))
           (let ((sid (plist-get surf :sid))
                 (peer (plist-get surf :peer))
                 (papp (plist-get surf :app)))
             (plist-put client :popups (delq surf (plist-get client :popups)))
             (when (eql (plist-get client :press-sid) sid)
               (plist-put client :press-sid nil))
             (when (eql (plist-get client :hover-sid) sid)
               (plist-put client :hover-sid 0))
             (when (and peer (egaf-app-p papp))
               (ignore-errors (egaf-remote-detach-view papp peer)))
             (plist-put surf :peer nil)
             (plist-put surf :canvas nil)
             (plist-put client :destroyed-sids
                        (cons sid (plist-get client :destroyed-sids)))
             (plist-put client :pending-meta
                        (plist-put (plist-get client :pending-meta)
                                   :ime-sync t))
             (egaf-web--schedule-client-flush client))))))))

(defun egaf-web--ordered-client-popups (client)
  "Return visible floating surfaces on CLIENT ordered topmost-first."
  (let ((vis (cl-remove-if-not
              (lambda (s)
                (and (plist-get s :visible)
                     (egaf-popup-live-p (plist-get s :popup))))
              (copy-sequence (plist-get client :popups)))))
    (sort vis (lambda (a b)
                (> (+ (if (plist-get a :modal) 100000 0) (or (plist-get a :z) 0))
                   (+ (if (plist-get b :modal) 100000 0) (or (plist-get b :z) 0)))))))

(defun egaf-web--hit-client-surface (client x y)
  "Hit-test viewport `(X, Y)' across CLIENT's window stack."
  (let ((ordered (egaf-web--ordered-client-popups client))
        (hit nil)
        (blocked-modal nil))
    (while (and ordered (null hit) (null blocked-modal))
      (let* ((s (pop ordered))
             (sx (float (or (plist-get s :x) 0.0)))
             (sy (float (or (plist-get s :y) 0.0)))
             (sw (float (or (plist-get s :w) 0.0)))
             (sh (float (or (plist-get s :h) 0.0))))
        (cond
         ((and (>= x sx) (<= x (+ sx sw)) (>= y sy) (<= y (+ sy sh)))
          (setq hit (list s (- x sx) (- y sy) nil)))
         ((plist-get s :modal)
          (setq blocked-modal s)))))
    (cond
     (hit hit)
     (blocked-modal (list 'blocked x y blocked-modal))
     (t (list nil x y nil)))))

(defun egaf-web--surface-by-sid (client sid)
  "Return popup surface plist for SID on CLIENT, or nil for base (`0')."
  (and (integerp sid) (> sid 0)
       (cl-find sid (plist-get client :popups)
                :key (lambda (s) (plist-get s :sid)) :test #'eql)))

(defun egaf-web--surface-canvas (client sid)
  "Return live `egfx-canvas' for SID (`0' = base, `>0' = popup) on CLIENT."
  (if (or (null sid) (eql sid 0))
      (plist-get client :canvas)
    (when-let* ((s (egaf-web--surface-by-sid client sid)))
      (plist-get s :canvas))))

(defun egaf-web--sync-hover-transition (client next-sid x y mods)
  "Send `pointer-leave' to prior surface when hover moves to NEXT-SID."
  (let ((prev-sid (or (plist-get client :hover-sid) 0)))
    (unless (eql prev-sid next-sid)
      (plist-put client :hover-sid next-sid)
      (when (integerp prev-sid)
        (when-let* ((old-cv (egaf-web--surface-canvas client prev-sid))
                    ((egfx-live-p old-cv)))
          (egfx-dispatch-event
           old-cv (list :type 'pointer-leave :x x :y y :modifiers mods)))))))

(defun egaf-web--reposition-client-popups (client vw vh)
  "Recompute geometry of open popups on CLIENT after resize `VW x VH'."
  (dolist (surf (plist-get client :popups))
    (let ((pop (plist-get surf :popup)))
      (when-let* ((geom (egaf-remote-popup-op :reposition pop vw vh)))
        (let ((rx (float (nth 0 geom)))
              (ry (float (nth 1 geom)))
              (rw (float (nth 2 geom)))
              (rh (float (nth 3 geom))))
          (plist-put surf :x rx)
          (plist-put surf :y ry)
          (plist-put surf :config-dirty t)
          (unless (and (= (round (or (plist-get surf :w) 0)) (round rw))
                       (= (round (or (plist-get surf :h) 0)) (round rh)))
            (plist-put surf :w rw)
            (plist-put surf :h rh)
            (when-let* ((cv (plist-get surf :canvas))
                        ((egfx-live-p cv)))
              (egfx-dispatch-event
               cv (list :type 'resize :width rw :height rh)))))))))

(defun egaf-web--top-modal-surface (client)
  "Return topmost open modal popup surface plist on CLIENT, or nil."
  (cl-find-if (lambda (s)
                (and (plist-get s :visible)
                     (plist-get s :modal)
                     (egaf-popup-live-p (plist-get s :popup))))
              (egaf-web--ordered-client-popups client)))

;;;; Catalog, Warm Per-Tab Session Lifecycle & Multi-Surface Input Router

(defun egaf-web--app-catalog-vector ()
  "Build registered EGAF application catalog vector for the Node gateway."
  (let* ((allowed (plist-get egaf-web--state :apps))
         (items (egaf-remote-app-catalog allowed))
         (out nil))
    (dolist (it items)
      (let ((slug (plist-get it :slug)))
        (push `((slug . ,slug)
                (title . ,slug)
                (doc . ,(or (plist-get it :doc) ""))
                (live . ,(if (plist-get it :live) t :false)))
              out)))
    (vconcat (nreverse out))))

(defun egaf-web--push-config ()
  "Push latest gateway config, catalog, and open-source WebFonts to Node."
  (when (and egaf-web--state (egaf-web--ipc-live-p))
    (egaf-web--send-json
     `((op . "fonts")
       (fonts . ,(egaf-web--discover-open-source-fonts))))
    (egaf-web--send-json
     `((op . "config")
       (host . ,(plist-get egaf-web--state :host))
       (port . ,(plist-get egaf-web--state :port))
       (tokenHash . ,(or (plist-get egaf-web--state :token-hash) ""))
       (defaultApp . ,(or (plist-get egaf-web--state :default-app) ""))
       (apps . ,(egaf-web--app-catalog-vector))))))

(defun egaf-web--dispose-tab-session (sess-key)
  "Unmount and clean up expired isolated tab session SESS-KEY."
  (when-let* ((ts (gethash sess-key egaf-web--tab-sessions)))
    (when (timerp (plist-get ts :timer))
      (ignore-errors (cancel-timer (plist-get ts :timer))))
    (remhash sess-key egaf-web--tab-sessions)
    (egaf-remote-popup-op :destroy-session nil (cons 'web sess-key))
    (when (plist-get ts :isolated)
      (let ((app (plist-get ts :app)))
        (when (and (egaf-app-p app) (egaf-live-p app))
          (let ((buf (egaf-app-buffer app)))
            (ignore-errors (egaf-unmount app))
            (when (buffer-live-p buf)
              (ignore-errors (kill-buffer buf)))))))))

(defun egaf-web--handle-client-open (msg)
  "Mount or resume a warm isolated multi-surface Web session for MSG."
  (let* ((cid (plist-get msg :cid))
         (slug (or (plist-get msg :app) ""))
         (raw-tab (or (plist-get msg :tab) ""))
         (vw (float (or (plist-get msg :vw) 1280.0)))
         (vh (float (or (plist-get msg :vh) 800.0)))
         (scheme-str (plist-get msg :scheme))
         (scheme-sym (if (equal scheme-str "light") 'light 'dark))
         (route-hash (plist-get msg :route))
         (pref-theme (let ((s (plist-get msg :prefTheme)))
                       (and (stringp s)
                            (not (string-empty-p s))
                            (string-match-p "\\`[a-z0-9-]+\\'" s)
                            (intern s))))
         (pref-font (let ((s (plist-get msg :prefFont)))
                      (and (stringp s) (not (string-empty-p s)) (intern s))))
         (pref-scale (let ((n (plist-get msg :prefScale)))
                       (and (numberp n) (>= n 0.5) (<= n 3.0) (float n))))
         (allowed (plist-get egaf-web--state :apps))
         (sym (and (not (string-empty-p slug)) (intern slug))))
    (cond
     ((or (null sym)
          (and allowed (not (memq sym allowed)))
          (not (condition-case nil
                   (progn
                     (when (locate-library slug) (require sym nil t))
                     (cl-some (lambda (it) (eq (plist-get it :name) sym))
                              (egaf-remote-app-catalog (list sym))))
                 (error nil))))
      (egaf-web--send-json `((op . "kick") (cid . ,cid))))
     (t
      (egaf-web--refresh-defcustom-watchers)
      (let* ((isolate-p (not (null (plist-get egaf-web--state :isolate))))
             (sess-key (if (and isolate-p (not (string-empty-p raw-tab)))
                           (concat raw-tab ":" slug)
                         (format "cid-%d:%s" cid slug)))
             (sess-tok (cons 'web sess-key))
             (existing-ts (gethash sess-key egaf-web--tab-sessions))
             (resumed-p (and existing-ts
                             (egaf-live-p (plist-get existing-ts :app)))))
        (when existing-ts
          (when (timerp (plist-get existing-ts :timer))
            (ignore-errors (cancel-timer (plist-get existing-ts :timer)))
            (plist-put existing-ts :timer nil))
          (when-let* ((old-cid (plist-get existing-ts :cid))
                      ((not (eql old-cid cid)))
                      ((gethash old-cid egaf-web--clients)))
            (egaf-web--detach-client-only old-cid)))
        (let* ((egaf-web--in-client-turn-p t)
               (app (if resumed-p
                        (plist-get existing-ts :app)
                      (egaf-remote-open-session
                       sym sess-tok
                       :isolate isolate-p
                       :headless-theme scheme-sym)))
               (client (list :cid cid
                             :session-key sess-key
                             :session-token sess-tok
                             :isolated isolate-p
                             :app-sym sym
                             :app app
                             :vw vw :vh vh
                             :scheme scheme-sym
                             :peer nil :canvas nil
                             :popups nil
                             :destroyed-sids nil
                             :z-seq 0
                             :press-sid nil
                             :hover-sid 0
                             :base-ime-rect nil
                             :clipboard ""
                             :last-appearance nil
                             :last-route-hash nil
                             :last-route-alist nil
                             :pending-ops nil
                             :pending-meta (list :title (format "%s · EGAF" slug))
                             :timer nil)))
          (puthash sess-key
                   (list :app app :cid cid :timer nil :isolated isolate-p)
                   egaf-web--tab-sessions)
          (puthash cid client egaf-web--clients)
          ;; Apply per-device `localStorage' appearance overrides & URL deep link
          (egaf-remote-with-session
           sess-tok
           (lambda ()
             (egaf-remote-apply-appearance
              app
              :theme pref-theme
              :font-preset pref-font
              :scale pref-scale
              :headless-theme scheme-sym)
             (when (and (stringp route-hash)
                        (not (string-empty-p (string-remove-prefix "#" route-hash))))
               (when-let* ((rec (egaf-web--decode-route-hash app route-hash)))
                 (egaf-remote-jump-route app rec))))
           :headless-theme scheme-sym)
          (egaf-web--restore-device-baseline-vars)
          (let ((pair (let ((egaf-web--in-client-input t))
                        (egaf-remote-attach-view
                         app
                         :id sess-tok
                         :width vw
                         :height vh
                         :on-scene
                         (lambda (kind data)
                           (egaf-web--enqueue-surface-out cid 0 kind data))))))
            (plist-put client :peer (car pair))
            (plist-put client :canvas (cdr pair))
            (egaf-web--flush-client-frame client)
            (egaf-web--sync-client-route-and-prefs client t))))))))

(defun egaf-web--handle-client-input (msg)
  "Dispatch coalesced browser input batch MSG across CLIENT's window stack."
  (let* ((cid (plist-get msg :cid))
         (batch (plist-get msg :batch))
         (client (gethash cid egaf-web--clients))
         (base-cv (and client (plist-get client :canvas))))
    (if (not (and client base-cv (egfx-live-p base-cv) (listp batch)))
        (when (integerp cid)
          (egaf-web--send-json `((op . "ack") (cid . ,cid))))
      (let ((egaf-web--in-client-input t)
            (egaf-web--in-client-turn-p t)
            (sess-tok (plist-get client :session-token))
            (scheme-sym (plist-get client :scheme)))
        (unwind-protect
            (egaf-remote-with-session
             sess-tok
             (lambda ()
               (dolist (ev batch)
                 (let ((ty (plist-get ev :t))
                       (mods (egaf-web--decode-mods (plist-get ev :mods))))
                   (pcase ty
                     ("down"
                      (let* ((x (float (or (plist-get ev :x) 0.0)))
                             (y (float (or (plist-get ev :y) 0.0)))
                             (btn (intern (or (plist-get ev :btn) "left")))
                             (clicks (or (plist-get ev :clicks) 1))
                             (hit (egaf-web--hit-client-surface client x y))
                             (tag (nth 0 hit))
                             (lx (nth 1 hit))
                             (ly (nth 2 hit))
                             (modal-s (nth 3 hit)))
                        (cond
                         ((eq tag 'blocked)
                          (plist-put client :press-sid 'blocked)
                          (egaf-web--sync-hover-transition
                           client 'blocked x y mods)
                          (when-let* ((mpop (and modal-s
                                                 (plist-get modal-s :popup)))
                                      ((egaf-popup-live-p mpop))
                                      ((egaf-popup-close-on-outside-click mpop)))
                            (let ((cb (egaf-popup-on-outside-click mpop)))
                              (if (functionp cb)
                                  (funcall cb mpop
                                           (list :type 'pointer-down :x x :y y))
                                (egaf-popup-abort mpop)))))
                         ((consp tag)
                          (let ((sid (plist-get tag :sid))
                                (pcv (plist-get tag :canvas))
                                (z (let ((nz (1+ (or (plist-get client :z-seq) 0))))
                                     (plist-put client :z-seq nz)
                                     nz)))
                            (unless (eql (plist-get tag :z) z)
                              (plist-put tag :z z)
                              (plist-put tag :config-dirty t))
                            (plist-put client :press-sid sid)
                            (egaf-web--sync-hover-transition client sid lx ly mods)
                            (when (and pcv (egfx-live-p pcv))
                              (egfx-dispatch-event
                               pcv (list :type 'pointer-down :x lx :y ly
                                         :button btn :clicks clicks
                                         :modifiers mods)))))
                         (t
                          (plist-put client :press-sid 0)
                          (egaf-web--sync-hover-transition client 0 lx ly mods)
                          (egfx-dispatch-event
                           base-cv (list :type 'pointer-down :x lx :y ly
                                         :button btn :clicks clicks
                                         :modifiers mods))))))

                     ("move"
                      (let* ((x (float (or (plist-get ev :x) 0.0)))
                             (y (float (or (plist-get ev :y) 0.0)))
                             (btn-raw (plist-get ev :btn))
                             (btn (and (stringp btn-raw) (intern btn-raw)))
                             (psid (plist-get client :press-sid)))
                        (cond
                         ((eq psid 'blocked) nil)
                         ((and (integerp psid) btn)
                          (let* ((psurf (egaf-web--surface-by-sid client psid))
                                 (cv (if (eql psid 0)
                                         base-cv
                                       (plist-get psurf :canvas)))
                                 (lx (if psurf
                                         (- x (float (or (plist-get psurf :x) 0.0)))
                                       x))
                                 (ly (if psurf
                                         (- y (float (or (plist-get psurf :y) 0.0)))
                                       y)))
                            (when (and cv (egfx-live-p cv))
                              (egfx-dispatch-event
                               cv (list :type 'pointer-move :x lx :y ly
                                        :button btn :modifiers mods)))))
                         (t
                          (let* ((hit (egaf-web--hit-client-surface client x y))
                                 (tag (nth 0 hit))
                                 (lx (nth 1 hit))
                                 (ly (nth 2 hit)))
                            (cond
                             ((eq tag 'blocked)
                              (egaf-web--sync-hover-transition
                               client 'blocked x y mods)
                              (plist-put client :pending-meta
                                         (plist-put (plist-get client :pending-meta)
                                                    :cursor 'default)))
                             ((consp tag)
                              (let ((sid (plist-get tag :sid))
                                    (pcv (plist-get tag :canvas)))
                                (egaf-web--sync-hover-transition
                                 client sid lx ly mods)
                                (when (and pcv (egfx-live-p pcv))
                                  (egfx-dispatch-event
                                   pcv (list :type 'pointer-move :x lx :y ly
                                             :button btn :modifiers mods)))))
                             (t
                              (egaf-web--sync-hover-transition
                               client 0 lx ly mods)
                              (egfx-dispatch-event
                               base-cv (list :type 'pointer-move :x lx :y ly
                                             :button btn :modifiers mods)))))))))

                     ("up"
                      (let* ((x (float (or (plist-get ev :x) 0.0)))
                             (y (float (or (plist-get ev :y) 0.0)))
                             (btn (intern (or (plist-get ev :btn) "left")))
                             (clicks (or (plist-get ev :clicks) 1))
                             (psid (plist-get client :press-sid)))
                        (plist-put client :press-sid nil)
                        (cond
                         ((eq psid 'blocked) nil)
                         ((integerp psid)
                          (let* ((psurf (egaf-web--surface-by-sid client psid))
                                 (cv (if (eql psid 0)
                                         base-cv
                                       (plist-get psurf :canvas)))
                                 (lx (if psurf
                                         (- x (float (or (plist-get psurf :x) 0.0)))
                                       x))
                                 (ly (if psurf
                                         (- y (float (or (plist-get psurf :y) 0.0)))
                                       y)))
                            (when (and cv (egfx-live-p cv))
                              (egfx-dispatch-event
                               cv (list :type 'pointer-up :x lx :y ly
                                        :button btn :clicks clicks
                                        :modifiers mods)))))
                         (t
                          (let* ((hit (egaf-web--hit-client-surface client x y))
                                 (tag (nth 0 hit))
                                 (lx (nth 1 hit))
                                 (ly (nth 2 hit)))
                            (cond
                             ((eq tag 'blocked) nil)
                             ((consp tag)
                              (when-let* ((pcv (plist-get tag :canvas))
                                          ((egfx-live-p pcv)))
                                (egfx-dispatch-event
                                 pcv (list :type 'pointer-up :x lx :y ly
                                           :button btn :clicks clicks
                                           :modifiers mods))))
                             (t
                              (egfx-dispatch-event
                               base-cv (list :type 'pointer-up :x lx :y ly
                                             :button btn :clicks clicks
                                             :modifiers mods)))))))))

                     ("leave"
                      (let ((x (float (or (plist-get ev :x) 0.0)))
                            (y (float (or (plist-get ev :y) 0.0))))
                        (egaf-web--sync-hover-transition client nil x y mods)))

                     ("wheel"
                      (let* ((x (float (or (plist-get ev :x) 0.0)))
                             (y (float (or (plist-get ev :y) 0.0)))
                             (code (or (plist-get ev :code) 1))
                             (ph-raw (plist-get ev :phase))
                             (phase (and (stringp ph-raw)
                                         (member ph-raw '("begin" "changed" "end"))
                                         (intern ph-raw)))
                             (hit (egaf-web--hit-client-surface client x y))
                             (tag (nth 0 hit))
                             (lx (nth 1 hit))
                             (ly (nth 2 hit)))
                        (cond
                         ((eq tag 'blocked) nil)
                         ((consp tag)
                          (when-let* ((pcv (plist-get tag :canvas))
                                      ((egfx-live-p pcv)))
                            (egfx-dispatch-event
                             pcv (list :type 'wheel :x lx :y ly
                                       :dx (float (or (plist-get ev :dx) 0.0))
                                       :dy (float (or (plist-get ev :dy) 0.0))
                                       :code code :precise (eq code 1)
                                       :phase phase
                                       :momentum (and (plist-get ev :mom) t)
                                       :modifiers mods))))
                         (t
                          (egfx-dispatch-event
                           base-cv (list :type 'wheel :x lx :y ly
                                         :dx (float (or (plist-get ev :dx) 0.0))
                                         :dy (float (or (plist-get ev :dy) 0.0))
                                         :code code :precise (eq code 1)
                                         :phase phase
                                         :momentum (and (plist-get ev :mom) t)
                                         :modifiers mods))))))

                     ("resize"
                      (let ((nw (float (or (plist-get ev :w) 1280.0)))
                            (nh (float (or (plist-get ev :h) 800.0))))
                        (plist-put client :vw nw)
                        (plist-put client :vh nh)
                        (egfx-dispatch-event
                         base-cv (list :type 'resize :width nw :height nh))
                        (egaf-web--reposition-client-popups client nw nh)))

                     ("key"
                      (when-let* ((k (plist-get ev :key)))
                        (if-let* ((msurf (egaf-web--top-modal-surface client))
                                  (mpop (plist-get msurf :popup))
                                  (mcv (plist-get msurf :canvas))
                                  (mpeer (plist-get msurf :peer)))
                            (when (egfx-live-p mcv)
                              (egaf-remote-popup-op :dispatch-key mpop mpeer k))
                          (egfx-dispatch-event
                           base-cv (list :type 'key-down
                                         :key k
                                         :repeat (and (plist-get ev :repeat) t))))))

                     ("text"
                      (when-let* ((txt (plist-get ev :text)))
                        (if-let* ((msurf (egaf-web--top-modal-surface client))
                                  (mpop (plist-get msurf :popup))
                                  (mcv (plist-get msurf :canvas))
                                  ((egfx-live-p mcv)))
                            (progn
                              (egaf-remote-popup-op :focus-input mpop)
                              (egfx-dispatch-event
                               mcv (list :type 'text-input :text txt)))
                          (egfx-dispatch-event
                           base-cv (list :type 'text-input :text txt)))))

                     ("ime"
                      (let ((ime-ev (list :type 'ime-preedit
                                          :code (or (plist-get ev :code) 0)
                                          :text (or (plist-get ev :text) "")
                                          :clicks (or (plist-get ev :caret) 0))))
                        (if-let* ((msurf (egaf-web--top-modal-surface client))
                                  (mpop (plist-get msurf :popup))
                                  (mcv (plist-get msurf :canvas))
                                  ((egfx-live-p mcv)))
                            (progn
                              (egaf-remote-popup-op :focus-input mpop)
                              (egfx-dispatch-event mcv ime-ev))
                          (egfx-dispatch-event base-cv ime-ev))))

                     ("clipboard"
                      (let ((txt (plist-get ev :text)))
                        (when (stringp txt)
                          (plist-put client :clipboard txt)
                          (when (and (plist-get ev :paste)
                                     (not (string-empty-p txt)))
                            (if-let* ((msurf (egaf-web--top-modal-surface client))
                                      (mpop (plist-get msurf :popup))
                                      (mcv (plist-get msurf :canvas))
                                      ((egfx-live-p mcv)))
                                (progn
                                  (egaf-remote-popup-op :focus-input mpop)
                                  (egfx-dispatch-event
                                   mcv (list :type 'text-input :text txt)))
                              (egfx-dispatch-event
                               base-cv (list :type 'text-input :text txt)))))))

                     ("route"
                      (let ((app (plist-get client :app))
                            (h (or (plist-get ev :hash) "")))
                        (plist-put client :last-route-hash h)
                        (when-let* ((rec (egaf-web--decode-route-hash app h)))
                          (plist-put client :last-route-alist (copy-tree rec))
                          (egaf-remote-jump-route app rec))))

                     ("scheme"
                      (let* ((app (plist-get client :app))
                             (sc-sym (if (equal (plist-get ev :scheme) "light")
                                         'light
                                       'dark)))
                        (plist-put client :scheme sc-sym)
                        (egaf-remote-apply-appearance
                         app :headless-theme sc-sym)))))))
             :sync-input t
             :headless-theme scheme-sym)
          (egaf-web--restore-device-baseline-vars)
          (egaf-web--sync-client-route-and-prefs client nil)
          (unless (egaf-web--flush-client-frame client)
            (egaf-web--send-json `((op . "ack") (cid . ,cid)))))))))

(defun egaf-web--detach-client-only (cid)
  "Detach WebSocket surfaces for CID without unmounting its warm tab session."
  (maphash (lambda (_rid rec)
             (when (and (eql (plist-get rec :cid) cid)
                        (eq (plist-get rec :status) 'pending))
               (plist-put rec :status 'cancel)))
           egaf-web--file-waiters)
  (when-let* ((client (gethash cid egaf-web--clients)))
    (dolist (surf (copy-sequence (plist-get client :popups)))
      (when-let* ((peer (plist-get surf :peer))
                  (papp (plist-get surf :app)))
        (ignore-errors (egaf-remote-detach-view papp peer))))
    (plist-put client :popups nil)
    (remhash cid egaf-web--clients)
    (when (timerp (plist-get client :timer))
      (ignore-errors (cancel-timer (plist-get client :timer))))
    (egaf-remote-detach-view (plist-get client :app) (plist-get client :peer))
    client))

(defun egaf-web--handle-client-close (cid &optional immediate-unmount)
  "Detach browser client CID and schedule TTL cleanup of its tab session."
  (when-let* ((client (egaf-web--detach-client-only cid)))
    (let* ((sess-key (plist-get client :session-key))
           (ts (and sess-key (gethash sess-key egaf-web--tab-sessions))))
      (when (and ts (eql (plist-get ts :cid) cid))
        (plist-put ts :cid nil)
        (if (or immediate-unmount
                (not (plist-get ts :isolated))
                (<= (float (or egaf-web-session-ttl 0.0)) 0.0))
            (egaf-web--dispose-tab-session sess-key)
          (plist-put ts :timer
                     (run-at-time
                      (float egaf-web-session-ttl) nil
                      #'egaf-web--dispose-tab-session sess-key)))))))

;;;; Gateway Control Packets, Binary Socket & Public Commands

(defun egaf-web--handle-gateway-json (line)
  "Parse and handle one JSON control packet LINE from the Node gateway."
  (let ((msg (condition-case nil
                 (json-parse-string line
                                    :object-type 'plist
                                    :array-type 'list
                                    :null-object nil
                                    :false-object nil)
               (error nil))))
    (pcase (plist-get msg :ev)
      ("ready"
       (when egaf-web--state
         (plist-put egaf-web--state :port (plist-get msg :port))
         (plist-put egaf-web--state :ready t)
         (when-let* ((ip (plist-get msg :ipcPort)))
           (setq egaf-web--ipc-port ip)
           (egaf-web--activate-mpv-bridge
            (egaf-web--mpv-script) ip egaf-web--ipc-secret egaf-web--node-bin))
         (when-let* ((open-url-fn (plist-get egaf-web--state :on-ready)))
           (plist-put egaf-web--state :on-ready nil)
           (funcall open-url-fn (egaf-web--build-url)))))
      ("open"  (egaf-web--handle-client-open msg))
      ("input" (egaf-web--handle-client-input msg))
      ("close" (egaf-web--handle-client-close (plist-get msg :cid)))
      ("file_picked"
       (when-let* ((rec (gethash (plist-get msg :reqId) egaf-web--file-waiters)))
         (plist-put rec :path (plist-get msg :path))
         (plist-put rec :status 'ok)))
      ("file_cancel"
       (when-let* ((rec (gethash (plist-get msg :reqId) egaf-web--file-waiters)))
         (plist-put rec :status 'cancel)))
      ("error"
       (message "[egaf-web] Gateway error: %s"
                (or (plist-get msg :message) "unknown"))))))

(defun egaf-web--drain-rx-queue ()
  "Drain queued gateway JSON packets sequentially without reentrancy."
  (unless egaf-web--rx-draining
    (let ((egaf-web--rx-draining t))
      (while egaf-web--rx-queue
        (let ((line (pop egaf-web--rx-queue)))
          (condition-case err
              (egaf-web--handle-gateway-json line)
            (error
             (message "[egaf-web] Handler error: %s"
                      (error-message-string err)))))))))

(defun egaf-web--ipc-filter (_proc chunk)
  "Accumulate unibyte TCP CHUNK and decode `[type:u8][len:u32-le]' packets."
  (let ((ub (if (multibyte-string-p chunk)
                (encode-coding-string chunk 'raw-text-unix t)
              chunk)))
    (setq egaf-web--ipc-acc
          (if (> (length egaf-web--ipc-acc) 0)
              (concat egaf-web--ipc-acc ub)
            ub)))
  (let ((done nil))
    (while (and (not done) (>= (length egaf-web--ipc-acc) 5))
      (let* ((acc egaf-web--ipc-acc)
             (ptype (aref acc 0))
             (plen (+ (aref acc 1)
                      (ash (aref acc 2) 8)
                      (ash (aref acc 3) 16)
                      (ash (aref acc 4) 24)))
             (need (+ 5 plen)))
        (if (< (length acc) need)
            (setq done t)
          (let ((payload (substring acc 5 need)))
            (setq egaf-web--ipc-acc (substring acc need))
            (when (= ptype 1)
              (let ((jstr (decode-coding-string payload 'utf-8-unix)))
                (setq egaf-web--rx-queue
                      (nconc egaf-web--rx-queue (list jstr))))))))))
  (egaf-web--drain-rx-queue))

(defun egaf-web--connect-ipc (ipc-port)
  "Open non-blocking binary loopback socket to Node gateway on IPC-PORT."
  (when (and (integerp ipc-port) (> ipc-port 0) egaf-web--state)
    (setq egaf-web--ipc-port ipc-port)
    (when (processp egaf-web--ipc-sock)
      (ignore-errors (delete-process egaf-web--ipc-sock)))
    (setq egaf-web--ipc-acc "")
    (let ((sock (make-network-process
                 :name "egaf-web-ipc"
                 :buffer nil
                 :family 'ipv4
                 :host "127.0.0.1"
                 :service ipc-port
                 :coding 'binary
                 :noquery t
                 :filter #'egaf-web--ipc-filter)))
      (set-process-coding-system sock 'binary 'binary)
      (setq egaf-web--ipc-sock sock)
      (egaf-web--send-json
       `((op . "auth") (secret . ,(or egaf-web--ipc-secret ""))))
      (when (> (hash-table-count egaf-web--path-to-token) 0)
        (let ((pairs nil))
          (maphash (lambda (abs tok)
                     (push (cons (intern tok) abs) pairs))
                   egaf-web--path-to-token)
          (egaf-web--send-json `((op . "assets") (map . ,pairs)))))
      (egaf-web--activate-mpv-bridge
       (egaf-web--mpv-script) ipc-port egaf-web--ipc-secret egaf-web--node-bin)
      (egaf-web--push-config))))

(defun egaf-web--stdout-filter (_proc chunk)
  "Read bootstrap `ipc' port announcement from Node gateway stdout CHUNK."
  (setq egaf-web--stdout-acc (concat egaf-web--stdout-acc chunk))
  (let ((nl nil))
    (while (setq nl (string-match "\n" egaf-web--stdout-acc))
      (let ((line (string-trim (substring egaf-web--stdout-acc 0 nl))))
        (setq egaf-web--stdout-acc (substring egaf-web--stdout-acc (1+ nl)))
        (unless (string-empty-p line)
          (let ((msg (condition-case nil
                         (json-parse-string line
                                            :object-type 'plist
                                            :null-object nil
                                            :false-object nil)
                       (error nil))))
            (when (equal (plist-get msg :ev) "ipc")
              (egaf-web--connect-ipc (plist-get msg :port)))))))))

(defun egaf-web--build-url (&optional target-app)
  "Build accessible HTTP URL for active `egaf-web-serve' gateway."
  (when egaf-web--state
    (let* ((raw-host (or (plist-get egaf-web--state :host) "127.0.0.1"))
           (disp-host (if (member raw-host '("0.0.0.0" "::"))
                          "127.0.0.1"
                        raw-host))
           (port (plist-get egaf-web--state :port))
           (slug (cond ((and target-app (symbolp target-app))
                        (symbol-name target-app))
                       ((and (stringp target-app)
                             (not (string-empty-p target-app)))
                        target-app)
                       (t (plist-get egaf-web--state :default-app))))
           (path (if (and (stringp slug) (not (string-empty-p slug)))
                     (concat "/app/" slug)
                   "/"))
           (tok (plist-get egaf-web--state :token)))
      (format "http://%s:%d%s%s"
              disp-host port path
              (if (and (stringp tok) (not (string-empty-p tok)))
                  (concat "?token=" (url-hexify-string tok))
                "")))))

(defun egaf-web-status ()
  "Return status plist describing active `egaf-web-serve' Web gateway."
  (let ((running (and (processp egaf-web--process)
                      (process-live-p egaf-web--process)
                      (not (null egaf-web--state)))))
    (if (not running)
        (list :running nil :clients 0 :sessions 0 :url nil)
      (list :running t
            :ready (and (plist-get egaf-web--state :ready) t)
            :host (plist-get egaf-web--state :host)
            :port (plist-get egaf-web--state :port)
            :url (egaf-web--build-url)
            :config-dir egaf-web-config-dir
            :shared-session (not (plist-get egaf-web--state :isolate))
            :auth-required (not (null (plist-get egaf-web--state :token-hash)))
            :auth-token (plist-get egaf-web--state :token)
            :clients (hash-table-count egaf-web--clients)
            :sessions (hash-table-count egaf-web--tab-sessions)
            :apps (or (plist-get egaf-web--state :apps)
                      (egaf-registered-apps))))))

(defun egaf-web-stop ()
  "Stop active `egaf-web-serve' gateway, flush settings, and remove advices."
  (interactive)
  (egaf-web-save-custom-now)
  (let ((cids nil)
        (skeys nil))
    (maphash (lambda (cid _c) (push cid cids)) egaf-web--clients)
    (dolist (cid cids)
      (egaf-web--handle-client-close cid t))
    (maphash (lambda (sk _ts) (push sk skeys)) egaf-web--tab-sessions)
    (dolist (sk skeys)
      (egaf-web--dispose-tab-session sk)))
  (clrhash egaf-web--clients)
  (clrhash egaf-web--tab-sessions)
  (clrhash egaf-web--path-to-token)
  (egaf-web--uninstall-runtime-bridges)
  (when (egaf-web--ipc-live-p)
    (ignore-errors (egaf-web--send-json '((op . "stop")))))
  (when (processp egaf-web--ipc-sock)
    (ignore-errors (delete-process egaf-web--ipc-sock)))
  (when (and (processp egaf-web--process) (process-live-p egaf-web--process))
    (ignore-errors (delete-process egaf-web--process)))
  (setq egaf-web--ipc-sock nil
        egaf-web--ipc-port nil
        egaf-web--ipc-secret nil
        egaf-web--process nil
        egaf-web--stdout-acc ""
        egaf-web--ipc-acc ""
        egaf-web--rx-queue nil
        egaf-web--rx-draining nil
        egaf-web--state nil)
  (when (called-interactively-p 'interactive)
    (message "[egaf-web] Web server stopped"))
  t)

(cl-defun egaf-web-serve (&key app apps port host auth-token config-dir
                               (shared-session 'default) open)
  "Start or update the standalone `egaf-web' application server.
When invoked interactively (`M-x egaf-web-serve'), serves registered EGAF
applications on `egaf-web-default-host':`egaf-web-default-port' and opens the
current buffer's EGAF app (or root launcher `/') in a browser.

Keyword options:
- `:app': single EGAF app symbol (opens directly at `/'), or list of symbols.
- `:apps': explicit list of allowed EGAF app symbols (nil = all registered).
- `:port': TCP port (default `egaf-web-default-port', `0' = ephemeral).
- `:host': bind address (default `egaf-web-default-host').
- `:auth-token': access verification token (auto-generated off-loopback).
- `:config-dir': directory storing `init.el' and Web-persisted `custom.el'.
- `:shared-session': non-nil shares one session across all browser tabs.
- `:open': when non-nil, open served URL in a browser once ready."
  (interactive)
  (when config-dir
    (egaf-web-load-config config-dir))
  (egaf-web--snapshot-device-baseline)
  (egaf-web--refresh-defcustom-watchers)
  (setq egaf-web--register-asset-fn #'egaf-web--register-asset
        egaf-web--send-host-fn #'egaf-web--send-host
        egaf-web--flush-client-fn #'egaf-web--flush-client-frame
        egaf-web--download-client-fn #'egaf-web--trigger-client-download
        egaf-web--resolve-session-client-fn #'egaf-web--resolve-session-client)
  (egaf-web--install-runtime-bridges
   #'egaf-web--popup-session-info
   #'egaf-web--popup-lifecycle
   #'egaf-web--popup-session-live-p)
  (let* ((interactive-p (called-interactively-p 'interactive))
         (cur-buf-app (and interactive-p (egaf-buffer-app)))
         (single-app (cond
                      ((and app (symbolp app)) app)
                      ((and (listp app) (= (length app) 1)) (car app))
                      (t nil)))
         (multi-apps (cond
                      (apps apps)
                      ((and (listp app) (> (length app) 1)) app)
                      (t nil)))
         (open-target (or single-app
                          (and cur-buf-app (egaf-app-name cur-buf-app))))
         (should-open (if (or interactive-p open) (not noninteractive) nil))
         (eff-isolate (if (eq shared-session 'default)
                          egaf-web-session-isolation
                        (not shared-session)))
         (eff-host (or host
                       (and egaf-web--state (plist-get egaf-web--state :host))
                       egaf-web-default-host
                       "127.0.0.1"))
         (eff-port (or port
                       (and egaf-web--state (plist-get egaf-web--state :port))
                       egaf-web-default-port
                       8765))
         (raw-tok (cond
                   ((stringp auth-token)
                    (and (not (string-empty-p auth-token)) auth-token))
                   ((let ((env (getenv "EGAF_AUTH_TOKEN")))
                      (and (stringp env) (not (string-empty-p env)) env)))
                   ((and egaf-web--state (plist-get egaf-web--state :token)))
                   ((not (egaf-web--loopback-host-p eff-host))
                    (egaf-web--generate-token))
                   (t nil)))
         (tok-hash (and raw-tok (egaf-web--sha256 raw-tok)))
         (app-list (cond (multi-apps multi-apps)
                         (single-app (list single-app))
                         (t nil)))
         (node-bin (or (egaf-nodejs-executable nil 18)
                       (user-error "Node.js 18+ required for `egaf-web-serve'")))
         (script (egaf-web--server-script)))
    (setq egaf-web--node-bin node-bin)
    (dolist (sym (or app-list (and open-target (list open-target))))
      (when (symbolp sym)
        (when (locate-library (symbol-name sym))
          (require sym nil t))))
    (egaf-web--refresh-defcustom-watchers)
    (setq egaf-web--state
          (list :host eff-host
                :port eff-port
                :isolate eff-isolate
                :ready (and egaf-web--state
                            (egaf-web--ipc-live-p)
                            (equal eff-host (plist-get egaf-web--state :host))
                            (eql eff-port (plist-get egaf-web--state :port))
                            (plist-get egaf-web--state :ready))
                :token raw-tok
                :token-hash tok-hash
                :default-app (and single-app (symbol-name single-app))
                :apps app-list
                :on-ready
                (when should-open
                  (lambda (_unused)
                    (let ((u (egaf-web--build-url open-target)))
                      (message "[egaf-web] Serving at %s" u)
                      (ignore-errors (browse-url u)))))))
    (if (and (processp egaf-web--process)
             (process-live-p egaf-web--process)
             (egaf-web--ipc-live-p))
        (egaf-web--push-config)
      (clrhash egaf-web--path-to-token)
      (setq egaf-web--stdout-acc ""
            egaf-web--ipc-acc ""
            egaf-web--ipc-secret (egaf-web--generate-token 32))
      (let ((process-connection-type nil)
            (process-environment
             (cons (concat "EGAF_IPC_SECRET=" egaf-web--ipc-secret)
                   process-environment)))
        (setq egaf-web--process
              (make-process
               :name "egaf-web-gateway"
               :buffer nil
               :command (list node-bin script)
               :coding 'utf-8-unix
               :noquery t
               :filter #'egaf-web--stdout-filter
               :sentinel
               (lambda (proc _ev)
                 (when (and (eq proc egaf-web--process)
                            (not (process-live-p proc)))
                   (egaf-web-stop)))))))
    (let ((deadline (+ (float-time) 2.5)))
      (while (and (processp egaf-web--process)
                  (process-live-p egaf-web--process)
                  (not (plist-get egaf-web--state :ready))
                  (< (float-time) deadline))
        (accept-process-output nil 0.02)))
    (let ((st (egaf-web-status)))
      (when (and interactive-p (not should-open) (plist-get st :url))
        (message "[egaf-web] Listening on %s" (plist-get st :url)))
      st)))

(cl-defun egaf-serve (&key app apps port host auth-token config-dir
                           (shared-session 'default) open)
  "Convenience alias for `egaf-web-serve'."
  (interactive)
  (if (called-interactively-p 'interactive)
      (call-interactively #'egaf-web-serve)
    (egaf-web-serve :app app :apps apps :port port :host host
                    :auth-token auth-token :config-dir config-dir
                    :shared-session shared-session :open open)))

(defun egaf-serve-stop ()
  "Convenience alias for `egaf-web-stop'."
  (interactive)
  (egaf-web-stop))

(defun egaf-serve-status ()
  "Convenience alias for `egaf-web-status'."
  (egaf-web-status))

(add-hook 'kill-emacs-hook #'egaf-web-stop)

(provide 'egaf-web-server)
;;; egaf-web-server.el ends here
