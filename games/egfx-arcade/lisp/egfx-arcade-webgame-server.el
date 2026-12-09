;;; egfx-arcade-webgame-server.el --- Shared fixed-port local HTTP server for HTML5/WASM games -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure-Elisp shared localhost static HTTP/1.1 server for local HTML5, Godot 4
;; Web, Unity WebGL, PICO-8, and WASM game bundles.  Routes each registered game
;; directory under a deterministic `/games/<slug>/...' prefix on a fixed port
;; (default 47890, with automatic fallback up to 47905) so offline games keep a
;; permanent stable HTTP origin across Emacs restarts (`localStorage' and
;; `IndexedDB' saves persist).  Supports COOP/COEP/CORP headers for
;; SharedArrayBuffer, HTTP byte Range requests (206 / 416), precompressed
;; `.gz' / `.br' assets with accurate inner MIME types, 256 KiB chunked file
;; streaming, and strict path-traversal rejection.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)

(defcustom egfx-arcade-webgame-server-port 47890
  "Preferred localhost TCP port for the shared offline Web/WASM game server.
Using a fixed port preserves a stable HTTP origin across Emacs restarts so
HTML5 `localStorage' and `IndexedDB' saves persist.  When the preferred port
is occupied, the server automatically falls back across the next 15 ports."
  :type 'integer
  :group 'egfx-arcade)

(defconst egfx-arcade--webgame-port-fallback-span 15
  "Number of consecutive fallback ports probed after preferred port.")

(defconst egfx-arcade--webgame-stream-chunk-bytes (* 256 1024)
  "Chunk size in bytes (256 KiB) for streaming local game assets.")

(defconst egfx-arcade--webgame-max-header-bytes (* 64 1024)
  "Maximum HTTP request header size accepted per client connection.")

(defconst egfx-arcade--webgame-mime-types
  '(("html" . "text/html; charset=utf-8")
    ("htm"  . "text/html; charset=utf-8")
    ("js"   . "application/javascript; charset=utf-8")
    ("mjs"  . "application/javascript; charset=utf-8")
    ("css"  . "text/css; charset=utf-8")
    ("json" . "application/json; charset=utf-8")
    ("wasm" . "application/wasm")
    ("pck"  . "application/octet-stream")
    ("data" . "application/octet-stream")
    ("bin"  . "application/octet-stream")
    ("png"  . "image/png")
    ("jpg"  . "image/jpeg")
    ("jpeg" . "image/jpeg")
    ("webp" . "image/webp")
    ("gif"  . "image/gif")
    ("svg"  . "image/svg+xml")
    ("ico"  . "image/x-icon")
    ("ogg" . "audio/ogg")
    ("mp3" . "audio/mpeg")
    ("wav" . "audio/wav")
    ("m4a" . "audio/mp4")
    ("flac" . "audio/flac")
    ("mp4" . "video/mp4")
    ("webm" . "video/webm")
    ("webmanifest" . "application/manifest+json")
    ("woff" . "font/woff")
    ("woff2" . "font/woff2")
    ("ttf"  . "font/ttf")
    ("txt"  . "text/plain; charset=utf-8"))
  "File extension to HTTP Content-Type mapping for local Web/WASM bundles.")

(defvar egfx-arcade--webgame-server-proc nil
  "Shared localhost TCP listener process for local Web/WASM game bundles.")

(defvar egfx-arcade--webgame-server-port-active nil
  "Currently bound TCP port of `egfx-arcade--webgame-server-proc', or nil.")

(defvar egfx-arcade--webgame-routes (make-hash-table :test #'equal)
  "Map from route slug string to plist `(:root DIR :refs N)'.")

(defvar egfx-arcade--webgame-root-to-slug (make-hash-table :test #'equal)
  "Map from canonical game root directory to assigned route slug.")

(defun egfx-arcade--webgame-content-meta (path)
  "Return `(CONTENT-TYPE . CONTENT-ENCODING)' for local file PATH.
Detects precompressed `.gz' and `.br' assets (e.g. `.wasm.gz', `.js.br',
`.pck.gz', `.data.gz') and derives the accurate inner MIME type."
  (let* ((lower (downcase (or path "")))
         (enc-and-inner
          (cond
           ((string-suffix-p ".gz" lower) (cons "gzip" (substring path 0 -3)))
           ((string-suffix-p ".br" lower) (cons "br" (substring path 0 -3)))
           (t (cons nil path))))
         (encoding (car enc-and-inner))
         (inner-path (cdr enc-and-inner))
         (ext (downcase (or (file-name-extension inner-path) "")))
         (mime (or (cdr (assoc ext egfx-arcade--webgame-mime-types))
                   "application/octet-stream")))
    (cons mime encoding)))

(defun egfx-arcade--webgame-mime (path)
  "Return MIME Content-Type string for PATH."
  (car (egfx-arcade--webgame-content-meta path)))

(defun egfx-arcade--webgame-sanitize-slug (raw)
  "Sanitize directory name or game id RAW into a deterministic URL slug."
  (let* ((s (downcase (string-trim (or raw ""))))
         (s (replace-regexp-in-string "\\`local/" "" s))
         (s (replace-regexp-in-string "[^a-z0-9._-]+" "-" s))
         (s (replace-regexp-in-string "-+" "-" s))
         (s (replace-regexp-in-string "\\`[.-]+\\|[.-]+\\'" "" s)))
    (if (string-empty-p s) "game" s)))

(defun egfx-arcade--webgame-unsafe-path-p (raw decoded)
  "Return non-nil when RAW or DECODED URL path contains traversal sequences."
  (let ((case-fold-search t))
    (or (string-match-p "\0\\|%00" raw)
        (string-match-p "\0" decoded)
        (string-match-p "\\\\" raw)
        (string-match-p "\\\\" decoded)
        (string-match-p "%5c" raw)
        (member ".." (split-string raw "/"))
        (member ".." (split-string decoded "/")))))

(defun egfx-arcade--webgame-safe-resolve (root rel-path)
  "Resolve REL-PATH safely inside canonical ROOT.
Returns an absolute file path string, `forbidden' on traversal/symlink escape,
or nil when the target file does not exist."
  (let ((clean (replace-regexp-in-string "\\`/+" "" (or rel-path ""))))
    (when (string-empty-p clean)
      (setq clean "index.html"))
    (if (egfx-arcade--webgame-unsafe-path-p clean clean)
        'forbidden
      (let ((file-name-handler-alist nil))
        (let* ((root-true (file-name-as-directory (file-truename root)))
               ;; Prefix "./" so `~' or drive-like prefixes never escape ROOT.
               (cand (expand-file-name (concat "./" clean) root-true)))
          (when (file-directory-p cand)
            (setq cand (expand-file-name "index.html" cand)))
          (if (and (file-exists-p cand)
                   (not (file-directory-p cand))
                   (file-readable-p cand))
              (let ((cand-true (file-truename cand)))
                (if (file-in-directory-p cand-true root-true)
                    cand-true
                  'forbidden))
            nil))))))

(defun egfx-arcade--webgame-resolve-request (req-path)
  "Resolve HTTP REQ-PATH against registered `/games/<slug>/...' routes.
Returns a plist with `:status' in `(ok redirect forbidden not-found)'."
  (let* ((clean-url (car (split-string (or req-path "") "[?#]")))
         (decoded (url-unhex-string clean-url)))
    (cond
     ((egfx-arcade--webgame-unsafe-path-p clean-url decoded)
      '(:status forbidden))
     ((string-match "\\`/games/\\([^/]+\\)\\(?:/\\(.*\\)\\)?\\'" decoded)
      (let* ((slug (match-string 1 decoded))
             (has-slash (match-beginning 2))
             (rel (match-string 2 decoded))
             (route (gethash slug egfx-arcade--webgame-routes)))
        (cond
         ((null route) '(:status not-found))
         ((null has-slash)
          (list :status 'redirect :location (format "/games/%s/" slug)))
         (t
          (let ((resolved (egfx-arcade--webgame-safe-resolve
                           (plist-get route :root) rel)))
            (cond
             ((eq resolved 'forbidden) '(:status forbidden))
             ((stringp resolved) (list :status 'ok :file resolved))
             (t '(:status not-found))))))))
     (t
      '(:status not-found)))))

(defun egfx-arcade--webgame-parse-range (header-block total-size)
  "Parse HTTP `Range' header in HEADER-BLOCK for a file of TOTAL-SIZE bytes.
Returns nil if no `Range' header is present, `(START . END)' (inclusive) when
satisfiable, or symbol `invalid' when unsatisfiable or malformed."
  (let ((case-fold-search t))
    (when (string-match "^Range:[ \t]*\\([^\r\n]+\\)" header-block)
      (let ((spec (string-trim (match-string 1 header-block))))
        (if (and (> total-size 0)
                 (string-match "\\`bytes=\\([0-9]*\\)-\\([0-9]*\\)\\'" spec))
            (let ((s1 (match-string 1 spec))
                  (s2 (match-string 2 spec)))
              (cond
               ((and (string-empty-p s1) (string-empty-p s2))
                'invalid)
               ((string-empty-p s1)
                (let ((suffix (string-to-number s2)))
                  (if (<= suffix 0)
                      'invalid
                    (cons (max 0 (- total-size suffix)) (1- total-size)))))
               ((string-empty-p s2)
                (let ((start (string-to-number s1)))
                  (if (or (< start 0) (>= start total-size))
                      'invalid
                    (cons start (1- total-size)))))
               (t
                (let ((start (string-to-number s1))
                      (end (string-to-number s2)))
                  (if (or (< start 0) (>= start total-size) (> start end))
                      'invalid
                    (cons start (min end (1- total-size))))))))
          'invalid)))))

(defun egfx-arcade--webgame-finish-client (proc)
  "Send EOF on client PROC and schedule graceful cleanup."
  (ignore-errors (process-send-eof proc))
  (run-at-time 1.0 nil
               (lambda (p)
                 (when (process-live-p p)
                   (ignore-errors (delete-process p))))
               proc))

(defun egfx-arcade--webgame-send-http (proc status content-type body
                                            &optional head-only extra-headers)
  "Write HTTP/1.1 STATUS with CONTENT-TYPE, BODY, and COOP/COEP headers to PROC.
When HEAD-ONLY is non-nil, omit BODY.  Optional EXTRA-HEADERS is a raw string
of additional `Name: Value\\r\\n' header lines."
  (when (process-live-p proc)
    (let* ((raw-body (if (multibyte-string-p body)
                         (encode-coding-string body 'utf-8)
                       (or body "")))
           (len (length raw-body))
           (headers
            (concat
             (format "HTTP/1.1 %s\r\n" status)
             (format "Content-Type: %s\r\n" content-type)
             (or extra-headers "")
             (format "Content-Length: %d\r\n" len)
             "Cross-Origin-Opener-Policy: same-origin\r\n"
             "Cross-Origin-Embedder-Policy: require-corp\r\n"
             "Cross-Origin-Resource-Policy: same-origin\r\n"
             "Cache-Control: no-cache\r\n"
             "Connection: close\r\n\r\n")))
      (ignore-errors
        (process-send-string proc headers)
        (unless head-only
          (when (> len 0)
            (process-send-string proc raw-body)))
        (egfx-arcade--webgame-finish-client proc)))))

(defun egfx-arcade--webgame-stream-next (proc file pos limit chunk-size)
  "Send one CHUNK-SIZE slice of FILE from POS up to LIMIT to PROC.
Schedules the next slice asynchronously via a zero-delay timer so large
assets never stall the Emacs event loop or overflow single-threaded loopback
socket buffers on Windows."
  (if (not (process-live-p proc))
      nil
    (if (>= pos limit)
        (egfx-arcade--webgame-finish-client proc)
      (let ((next (min limit (+ pos chunk-size)))
            (file-name-handler-alist nil)
            (sent nil))
        (condition-case nil
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally file nil pos next)
              (process-send-string proc (buffer-string))
              (setq sent t))
          (error nil))
        (cond
         ((not sent)
          (egfx-arcade--webgame-finish-client proc))
         ((>= next limit)
          (egfx-arcade--webgame-finish-client proc))
         (t
          (run-at-time 0 nil #'egfx-arcade--webgame-stream-next
                       proc file next limit chunk-size)))))))

(defun egfx-arcade--webgame-send-file (proc file status content-type content-encoding
                                            start end total-size &optional head-only)
  "Stream bytes [START, END] (inclusive) of FILE to PROC in non-blocking chunks."
  (when (process-live-p proc)
    (let* ((is-partial (string-prefix-p "206 " status))
           (len (if (and (> total-size 0) (<= start end))
                    (1+ (- end start))
                  0))
           (headers
            (concat
             (format "HTTP/1.1 %s\r\n" status)
             (format "Content-Type: %s\r\n" content-type)
             (if content-encoding
                 (format "Content-Encoding: %s\r\n" content-encoding)
               "")
             "Accept-Ranges: bytes\r\n"
             (if is-partial
                 (format "Content-Range: bytes %d-%d/%d\r\n" start end total-size)
               "")
             (format "Content-Length: %d\r\n" len)
             "Cross-Origin-Opener-Policy: same-origin\r\n"
             "Cross-Origin-Embedder-Policy: require-corp\r\n"
             "Cross-Origin-Resource-Policy: same-origin\r\n"
             "Cache-Control: no-cache\r\n"
             "Connection: close\r\n\r\n")))
      (condition-case nil
          (progn
            (process-send-string proc headers)
            (if (or head-only (<= len 0))
                (egfx-arcade--webgame-finish-client proc)
              (let ((chunk-size (if (eq system-type 'windows-nt)
                                    (min 32768 egfx-arcade--webgame-stream-chunk-bytes)
                                  egfx-arcade--webgame-stream-chunk-bytes)))
                (egfx-arcade--webgame-stream-next
                 proc file start (1+ end) chunk-size))))
        (error
         (egfx-arcade--webgame-finish-client proc))))))

(defun egfx-arcade--webgame-client-filter (proc chunk)
  "Handle incoming HTTP request CHUNK on client PROC."
  (unless (process-get proc 'egfx-wg-done)
    (let ((acc (concat (or (process-get proc 'egfx-wg-buf) "") chunk)))
      (process-put proc 'egfx-wg-buf acc)
      (cond
       ((> (length acc) egfx-arcade--webgame-max-header-bytes)
        (process-put proc 'egfx-wg-done t)
        (egfx-arcade--webgame-send-http
         proc "400 Bad Request" "text/plain; charset=utf-8" "Request Header Too Large\n"))
       ((string-match "\r\n\r\n\\|\n\n" acc)
        (process-put proc 'egfx-wg-done t)
        (let ((header-block (substring acc 0 (match-beginning 0))))
          (if (string-match "\\`\\(GET\\|HEAD\\) \\([^ \r\n]+\\) HTTP/" header-block)
              (let* ((method (match-string 1 header-block))
                     (req-path (match-string 2 header-block))
                     (head-only (string= method "HEAD"))
                     (res (egfx-arcade--webgame-resolve-request req-path)))
                (pcase (plist-get res :status)
                  ('redirect
                   (egfx-arcade--webgame-send-http
                    proc "301 Moved Permanently" "text/plain; charset=utf-8" ""
                    head-only (format "Location: %s\r\n" (plist-get res :location))))
                  ('forbidden
                   (egfx-arcade--webgame-send-http
                    proc "403 Forbidden" "text/plain; charset=utf-8" "Forbidden\n" head-only))
                  ('ok
                   (let* ((file (plist-get res :file))
                          (total (let ((file-name-handler-alist nil))
                                   (or (file-attribute-size (file-attributes file)) 0)))
                          (meta (egfx-arcade--webgame-content-meta file))
                          (mime (car meta))
                          (enc (cdr meta))
                          (rng (egfx-arcade--webgame-parse-range header-block total)))
                     (cond
                      ((eq rng 'invalid)
                       (egfx-arcade--webgame-send-http
                        proc "416 Range Not Satisfiable" "text/plain; charset=utf-8"
                        "Range Not Satisfiable\n" head-only
                        (format "Accept-Ranges: bytes\r\nContent-Range: bytes */%d\r\n" total)))
                      ((consp rng)
                       (egfx-arcade--webgame-send-file
                        proc file "206 Partial Content" mime enc
                        (car rng) (cdr rng) total head-only))
                      (t
                       (egfx-arcade--webgame-send-file
                        proc file "200 OK" mime enc
                        0 (1- total) total head-only)))))
                  (_
                   (egfx-arcade--webgame-send-http
                    proc "404 Not Found" "text/plain; charset=utf-8" "Not Found\n" head-only))))
            (egfx-arcade--webgame-send-http
             proc "405 Method Not Allowed" "text/plain; charset=utf-8"
             "Method Not Allowed\n"))))))))

(defun egfx-arcade--webgame-client-sentinel (proc event)
  "Clean up closed client connections for the shared WebGame HTTP server."
  (when (and (not (eq (process-status proc) 'listen))
             (string-match-p "broken\\|deleted\\|finished\\|closed" event))
    (ignore-errors (delete-process proc))))

(defun egfx-arcade--webgame-ensure-server ()
  "Ensure the shared localhost HTTP server is listening and return its port."
  (if (and egfx-arcade--webgame-server-proc
           (process-live-p egfx-arcade--webgame-server-proc)
           (integerp egfx-arcade--webgame-server-port-active))
      egfx-arcade--webgame-server-port-active
    (let* ((base (if (and (integerp egfx-arcade-webgame-server-port)
                          (> egfx-arcade-webgame-server-port 0)
                          (<= egfx-arcade-webgame-server-port 65535))
                     egfx-arcade-webgame-server-port
                   47890))
           (max-port (min 65535 (+ base egfx-arcade--webgame-port-fallback-span)))
           (bound-proc nil)
           (bound-port nil)
           (last-err nil))
      (cl-loop for port from base to max-port
               until bound-proc do
               (condition-case err
                   (let ((srv (make-network-process
                               :name (format "egfx-webgame-http-%d" port)
                               :server t
                               :host "127.0.0.1"
                               :service port
                               :family 'ipv4
                               :reuseaddr (not (eq system-type 'windows-nt))
                               :noquery t
                               :coding 'binary
                               :filter #'egfx-arcade--webgame-client-filter
                               :sentinel #'egfx-arcade--webgame-client-sentinel)))
                     (setq bound-proc srv
                           bound-port (cadr (process-contact srv))))
                 (error
                  (setq last-err err))))
      (unless bound-proc
        (error "Failed to bind local WebGame HTTP server on ports %d..%d: %s"
               base max-port (if last-err (error-message-string last-err) "unknown error")))
      (setq egfx-arcade--webgame-server-proc bound-proc
            egfx-arcade--webgame-server-port-active bound-port)
      bound-port)))

(defun egfx-arcade--webgame-assign-slug (root slug-hint)
  "Return deterministic route slug for canonical ROOT and optional SLUG-HINT."
  (or (gethash root egfx-arcade--webgame-root-to-slug)
      (let* ((base (egfx-arcade--webgame-sanitize-slug
                    (if (and (stringp slug-hint) (not (string-empty-p slug-hint)))
                        slug-hint
                      (file-name-nondirectory (directory-file-name root)))))
             (existing (gethash base egfx-arcade--webgame-routes))
             (slug (if (and existing (not (equal (plist-get existing :root) root)))
                       (format "%s-%s" base (substring (md5 root) 0 8))
                     base)))
        slug)))

(defun egfx-arcade--webgame-server-acquire (directory &optional entry-file slug-hint)
  "Mount DIRECTORY on the shared fixed-port localhost HTTP server.
Returns `(ROOT . URL)' where URL has deterministic prefix `/games/<slug>/...'.
Optional ENTRY-FILE defaults to `index.html'; optional SLUG-HINT names the
route slug (defaults to DIRECTORY basename)."
  (let* ((expanded (expand-file-name directory))
         (root (file-name-as-directory (file-truename expanded)))
         (entry (replace-regexp-in-string "\\`/+" "" (or entry-file "index.html")))
         (hint (or (and (stringp slug-hint) (not (string-empty-p slug-hint)) slug-hint)
                   (file-name-nondirectory (directory-file-name expanded))))
         (port (egfx-arcade--webgame-ensure-server))
         (slug (egfx-arcade--webgame-assign-slug root hint))
         (route (gethash slug egfx-arcade--webgame-routes)))
    (unless route
      (setq route (list :root root :refs 0))
      (puthash slug route egfx-arcade--webgame-routes)
      (puthash root slug egfx-arcade--webgame-root-to-slug))
    (plist-put route :refs (1+ (or (plist-get route :refs) 0)))
    (cons root (format "http://127.0.0.1:%d/games/%s/%s" port slug entry))))

(defun egfx-arcade--webgame-server-release (root)
  "Decrement reference count for mounted game ROOT and stop server when idle."
  (when (stringp root)
    (let* ((canon (or (and (gethash root egfx-arcade--webgame-root-to-slug) root)
                      (ignore-errors
                        (file-name-as-directory (file-truename (expand-file-name root))))))
           (slug (and canon (gethash canon egfx-arcade--webgame-root-to-slug)))
           (route (and slug (gethash slug egfx-arcade--webgame-routes))))
      (when route
        (let ((left (max 0 (1- (or (plist-get route :refs) 1)))))
          (if (> left 0)
              (plist-put route :refs left)
            (remhash slug egfx-arcade--webgame-routes)
            (remhash canon egfx-arcade--webgame-root-to-slug))))))
  (when (= (hash-table-count egfx-arcade--webgame-routes) 0)
    (when (and egfx-arcade--webgame-server-proc
               (process-live-p egfx-arcade--webgame-server-proc))
      (ignore-errors (delete-process egfx-arcade--webgame-server-proc)))
    (setq egfx-arcade--webgame-server-proc nil
          egfx-arcade--webgame-server-port-active nil)))

(provide 'egfx-arcade-webgame-server)
;;; egfx-arcade-webgame-server.el ends here
