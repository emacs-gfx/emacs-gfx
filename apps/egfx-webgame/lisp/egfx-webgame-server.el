;;; egfx-webgame-server.el --- Zero-dep local HTTP server for HTML5/WASM games -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure-Elisp localhost-only static HTTP server for local HTML5, Godot 4 Web,
;; Unity WebGL, PICO-8, and WASM-4 game bundles.  Emits Cross-Origin-Opener-Policy
;; and Cross-Origin-Embedder-Policy headers so SharedArrayBuffer / threaded WASM
;; runs smoothly inside native WebViews with zero external server binaries.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)

(defconst egfx-webgame--mime-types
  '(("html" . "text/html; charset=utf-8")
    ("htm"  . "text/html; charset=utf-8")
    ("js"   . "application/javascript; charset=utf-8")
    ("mjs"  . "application/javascript; charset=utf-8")
    ("css"  . "text/css; charset=utf-8")
    ("json" . "application/json; charset=utf-8")
    ("wasm" . "application/wasm")
    ("pck"  . "application/octet-stream")
    ("data" . "application/octet-stream")
    ("png"  . "image/png")
    ("jpg"  . "image/jpeg")
    ("jpeg" . "image/jpeg")
    ("webp" . "image/webp")
    ("gif"  . "image/gif")
    ("svg"  . "image/svg+xml")
    ("ico"  . "image/x-icon")
    ("ogg"  . "audio/ogg")
    ("mp3"  . "audio/mpeg")
    ("wav"  . "audio/wav")
    ("m4a"  . "audio/mp4")
    ("woff" . "font/woff")
    ("woff2" . "font/woff2")
    ("ttf"  . "font/ttf")
    ("txt"  . "text/plain; charset=utf-8"))
  "File extension to HTTP Content-Type mapping for local Web/WASM bundles.")

(defvar egfx-webgame--servers (make-hash-table :test #'equal)
  "Map from canonical root directory to plist `(:proc P :port N :refs K)'.")

(defun egfx-webgame--mime-for-file (path)
  "Return MIME Content-Type string for PATH."
  (let ((ext (downcase (or (file-name-extension path) ""))))
    (or (cdr (assoc ext egfx-webgame--mime-types))
        "application/octet-stream")))

(defun egfx-webgame--safe-resolve (root req-path)
  "Resolve HTTP REQ-PATH safely within canonical ROOT, or return nil."
  (let* ((clean-url (car (split-string (or req-path "/") "[?#]")))
         (decoded (url-unhex-string clean-url))
         (trimmed (replace-regexp-in-string "\\`/+\\'" "" decoded))
         (rel (replace-regexp-in-string "\\`/+" "" trimmed)))
    (when (string-empty-p rel)
      (setq rel "index.html"))
    (unless (or (string-match-p "\\\\" rel)
                (member ".." (split-string rel "/")))
      (let* ((root-true (file-name-as-directory (file-truename root)))
             (cand (expand-file-name rel root-true)))
        (when (file-directory-p cand)
          (setq cand (expand-file-name "index.html" cand)))
        (when (and (file-exists-p cand)
                   (not (file-directory-p cand)))
          (let ((cand-true (file-truename cand)))
            (when (string-prefix-p root-true cand-true)
              cand-true)))))))

(defun egfx-webgame--send-http (proc status content-type body &optional head-only)
  "Write HTTP/1.1 STATUS with CONTENT-TYPE and BODY to PROC.
When HEAD-ONLY is non-nil, omit the response payload."
  (when (process-live-p proc)
    (let* ((raw-body (if (multibyte-string-p body)
                         (encode-coding-string body 'utf-8)
                       body))
           (len (length raw-body))
           (headers
            (concat
             (format "HTTP/1.1 %s\r\n" status)
             (format "Content-Type: %s\r\n" content-type)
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
        (process-send-eof proc)
        (run-at-time 1.0 nil
                     (lambda (p)
                       (when (process-live-p p)
                         (ignore-errors (delete-process p))))
                     proc)))))

(defun egfx-webgame--client-filter (root proc chunk)
  "Handle incoming HTTP request CHUNK on client PROC serving ROOT."
  (let ((acc (concat (or (process-get proc 'egfx-wg-buf) "") chunk)))
    (process-put proc 'egfx-wg-buf acc)
    (when (string-match-p "\r\n\r\n\\|\n\n" acc)
      (if (string-match "\\`\\(GET\\|HEAD\\) \\([^ \r\n]+\\) HTTP/" acc)
          (let* ((method (match-string 1 acc))
                 (req-path (match-string 2 acc))
                 (head-only (string= method "HEAD"))
                 (file (egfx-webgame--safe-resolve root req-path)))
            (if file
                (let ((data (with-temp-buffer
                              (set-buffer-multibyte nil)
                              (insert-file-contents-literally file)
                              (buffer-string))))
                  (egfx-webgame--send-http
                   proc "200 OK" (egfx-webgame--mime-for-file file) data head-only))
              (egfx-webgame--send-http
               proc "404 Not Found" "text/plain; charset=utf-8" "Not Found\n" head-only)))
        (egfx-webgame--send-http
         proc "405 Method Not Allowed" "text/plain; charset=utf-8" "Method Not Allowed\n")))))

(defun egfx-webgame--server-acquire (directory &optional entry-file)
  "Ensure a localhost HTTP server is serving DIRECTORY and return its URL.
Optional ENTRY-FILE defaults to `index.html'."
  (let* ((root (file-name-as-directory (file-truename (expand-file-name directory))))
         (entry (or entry-file "index.html"))
         (existing (gethash root egfx-webgame--servers)))
    (unless (and existing (process-live-p (plist-get existing :proc)))
      (let* ((srv (make-network-process
                   :name (format "egfx-webgame-http-%s" (file-name-nondirectory
                                                         (directory-file-name root)))
                   :server t
                   :host "127.0.0.1"
                   :service 0
                   :family 'ipv4
                   :noquery t
                   :coding 'binary
                   :filter (lambda (proc chunk)
                             (egfx-webgame--client-filter root proc chunk))
                   :sentinel (lambda (proc event)
                               (when (and (not (eq (process-status proc) 'listen))
                                          (string-match-p "broken\\|deleted\\|finished\\|closed"
                                                          event))
                                 (ignore-errors (delete-process proc))))))
             (port (cadr (process-contact srv))))
        (setq existing (list :proc srv :port port :refs 0))
        (puthash root existing egfx-webgame--servers)))
    (plist-put existing :refs (1+ (or (plist-get existing :refs) 0)))
    (cons root (format "http://127.0.0.1:%d/%s"
                       (plist-get existing :port)
                       (replace-regexp-in-string "\\`/+" "" entry)))))

(defun egfx-webgame--server-release (root)
  "Decrement reference count for localhost server ROOT and stop when unused."
  (when-let* ((entry (and (stringp root) (gethash root egfx-webgame--servers))))
    (let ((left (max 0 (1- (or (plist-get entry :refs) 1)))))
      (if (> left 0)
          (plist-put entry :refs left)
        (let ((proc (plist-get entry :proc)))
          (when (and proc (process-live-p proc))
            (ignore-errors (delete-process proc))))
        (remhash root egfx-webgame--servers)))))

(defun egfx-webgame--server-stop-all ()
  "Stop all active local `egfx-webgame' HTTP servers."
  (maphash (lambda (_root entry)
             (let ((proc (plist-get entry :proc)))
               (when (and proc (process-live-p proc))
                 (ignore-errors (delete-process proc)))))
           egfx-webgame--servers)
  (clrhash egfx-webgame--servers)
  t)

(provide 'egfx-webgame-server)
;;; egfx-webgame-server.el ends here
