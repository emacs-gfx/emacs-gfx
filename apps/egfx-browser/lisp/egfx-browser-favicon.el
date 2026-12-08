;;; egfx-browser-favicon.el --- Async non-blocking website favicon cache -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Asynchronous website favicon fetcher, disk cache, and deterministic vector
;; letter-badge fallback for `egfx-browser' tabs and address pills.
;; Fetches icons out-of-process with `curl' (strict timeout and size cap),
;; detects image format from magic bytes (extracting embedded PNG frames from
;; `.ico' containers when native ICO support is absent), caches images under
;; `${XDG_CACHE_HOME:-~/.cache}/emacs-gfx/favicons/', and renders every icon at
;; a fixed 16x16 logical pixel footprint so tabs never shift horizontally.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-util)
(require 'egfx)

(defvar egfx-browser-proxy)

(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--tabs-schedule-refresh "egfx-browser-tabs" ())
(declare-function egfx-browser--svg-available-p "egfx-browser-tabs" ())
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))

(defcustom egfx-browser-show-favicons t
  "When non-nil, display 16x16 website favicons in `egfx-browser' tabs.
Falls back to a deterministic 16x16 domain-initial vector badge while loading,
offline, or in private tabs (which never touch disk or issue icon fetches)."
  :type 'boolean
  :group 'egfx-browser)

(defvar egfx-browser--favicon-cache (make-hash-table :test #'equal)
  "In-memory map of HOST -> Emacs image descriptor or symbol `none'.")

(defvar egfx-browser--favicon-inflight (make-hash-table :test #'equal)
  "Map of HOST -> `(URL . PROCESS)' currently being fetched asynchronously.")

(defvar egfx-browser--favicon-seq 0
  "Monotonic sequence counter giving each favicon download a unique `.part' file.")

(defvar egfx-browser--favicon-webview-tried (make-hash-table :test #'equal)
  "Map of `(HOST . URL)' -> t for icons already attempted via WebView fallback.")

(defvar egfx-browser--favicon-badge-cache (make-hash-table :test #'equal)
  "Cache of `(LETTER DARK-P COLOR)' -> 16x16 SVG fallback badge image.")

(defconst egfx-browser--favicon-badge-colors
  '("#3b82f6" "#10b981" "#f59e0b" "#ef4444"
    "#8b5cf6" "#06b6d4" "#ec4899" "#6366f1")
  "Balanced palette for deterministic domain-initial fallback favicon badges.")

(defun egfx-browser--favicon-cache-dir ()
  "Return the persistent on-disk favicon cache directory."
  (let* ((nat-dir (directory-file-name (egfx-native-cache-dir)))
         (root (file-name-directory nat-dir)))
    (expand-file-name "favicons" root)))

(defun egfx-browser--favicon-host-key (host)
  "Return deterministic filesystem-safe cache stem for HOST."
  (substring (secure-hash 'sha256 (downcase host)) 0 24))

(defun egfx-browser--favicon-disk-path (host)
  "Return existing cached favicon path for HOST on disk, or nil."
  (let* ((dir (egfx-browser--favicon-cache-dir))
         (stem (egfx-browser--favicon-host-key host)))
    (cl-loop for ext in '("png" "svg" "ico" "jpg" "gif" "webp")
             for p = (expand-file-name (format "%s.%s" stem ext) dir)
             when (and (file-exists-p p)
                       (> (or (file-attribute-size (file-attributes p)) 0) 0))
             return (cons p (pcase ext
                              ("png" 'png)
                              ("svg" 'svg)
                              ("ico" 'ico)
                              ("jpg" 'jpeg)
                              ("gif" 'gif)
                              ("webp" 'webp))))))

(defun egfx-browser--favicon-extract-ico-png (file)
  "Extract an embedded PNG image from ICO FILE, returning binary string or nil."
  (condition-case nil
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (goto-char (point-min))
        (when (search-forward "\x89PNG\r\n\x1a\n" nil t)
          (let ((start (match-beginning 0)))
            (if (search-forward "IEND\xaeB`\x82" nil t)
                (buffer-substring-no-properties start (point))
              (buffer-substring-no-properties start (point-max))))))
    (error nil)))

(defun egfx-browser--favicon-detect-bytes (head)
  "Inspect leading binary bytes HEAD and return `(TYPE . EXT)' or nil."
  (when (and (stringp head) (> (length head) 8))
    (cond
     ((string-prefix-p "\x89PNG\r\n\x1a\n" head) '(png . "png"))
     ((or (string-prefix-p "GIF87a" head)
          (string-prefix-p "GIF89a" head))
      '(gif . "gif"))
     ((string-prefix-p "\xff\xd8\xff" head) '(jpeg . "jpg"))
     ((and (>= (length head) 12)
           (string-prefix-p "RIFF" head)
           (string= (substring head 8 12) "WEBP"))
      '(webp . "webp"))
     ((string-prefix-p "\x00\x00\x01\x00" head) '(ico . "ico"))
     (t
      ;; Strip UTF-8 BOM, whitespace, XML prolog, HTML/XML comments
      ;; (e.g. ChatGPT's leading `<!-- ... -->'), and DOCTYPE before `<svg'.
      (let ((s head)
            (pos 0)
            (len (length head))
            (case-fold-search t))
        (when (string-prefix-p "\xef\xbb\xbf" s)
          (setq pos 3))
        (while (and (< pos len)
                    (cond
                     ((string-match "\\`[ \t\r\n]+" (substring s pos))
                      (setq pos (+ pos (match-end 0))) t)
                     ((string-match "\\`<!--\\(?:.\\|\n\\)*?-->" (substring s pos))
                      (setq pos (+ pos (match-end 0))) t)
                     ((string-match "\\`<\\?xml[^>]*\\?>" (substring s pos))
                      (setq pos (+ pos (match-end 0))) t)
                     ((string-match "\\`<!DOCTYPE[^>]*>" (substring s pos))
                      (setq pos (+ pos (match-end 0))) t)
                     (t nil))))
        (when (and (< pos len)
                   (string-match-p "\\`<svg\\(?:[ \t\r\n/>]\\|\\'\\)" (substring s pos)))
          '(svg . "svg")))))))

(defun egfx-browser--favicon-detect-type (file)
  "Inspect magic bytes of FILE and return `(TYPE . EXT)' or nil if unsupported."
  (when (and (file-exists-p file)
             (> (or (file-attribute-size (file-attributes file)) 0) 8))
    (condition-case nil
        (let ((head (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally file nil 0 1024)
                      (buffer-string))))
          (egfx-browser--favicon-detect-bytes head))
      (error nil))))

(defun egfx-browser--favicon-make-image (path type)
  "Create a fixed 16x16 Emacs image descriptor for PATH of TYPE, or nil."
  (when (and (display-graphic-p)
             (file-exists-p path)
             (fboundp 'image-type-available-p)
             (image-type-available-p type))
    (ignore-errors
      (create-image path type nil :width 16 :height 16 :ascent 'center))))

(defun egfx-browser--favicon-letter-badge (host pal)
  "Return a cached 16x16 SVG domain-initial badge for HOST under palette PAL."
  (when (egfx-browser--svg-available-p)
    (let* ((clean (if (stringp host)
                      (replace-regexp-in-string "\\`www\\." "" (downcase (string-trim host)))
                    ""))
           (ch (if (string-match "[a-z0-9]" clean)
                   (upcase (match-string 0 clean))
                 "W"))
           (dark-p (and (plist-get pal :dark) t))
           (idx (mod (abs (sxhash-equal (if (string-empty-p clean) "web" clean)))
                     (length egfx-browser--favicon-badge-colors)))
           (bg (nth idx egfx-browser--favicon-badge-colors))
           (key (list ch dark-p bg)))
      (or (gethash key egfx-browser--favicon-badge-cache)
          (let* ((svg (format
                       "<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16' viewBox='0 0 16 16'><rect x='1' y='1' width='14' height='14' rx='3.5' fill='%s' opacity='0.88'/><text x='8' y='11.6' text-anchor='middle' font-family='sans-serif' font-size='9.5' font-weight='700' fill='#ffffff'>%s</text></svg>"
                       bg ch))
                 (img (create-image svg 'svg t :ascent 'center)))
            (when img
              (puthash key img egfx-browser--favicon-badge-cache))
            img)))))

(defun egfx-browser--favicon-image (host pal &optional private-p)
  "Return a 16x16 image descriptor for HOST (real favicon or letter badge).
Returns nil when favicons are disabled or on non-graphical frames."
  (when (and egfx-browser-show-favicons (display-graphic-p))
    (let ((clean (and (stringp host) (downcase (string-trim host)))))
      (cond
       ((or private-p (null clean) (string-empty-p clean))
        (egfx-browser--favicon-letter-badge clean pal))
       (t
        (let ((cached (gethash clean egfx-browser--favicon-cache)))
          (cond
           ((and cached (not (eq cached 'none))) cached)
           ((eq cached 'none)
            (egfx-browser--favicon-letter-badge clean pal))
           (t
            (let ((disk (egfx-browser--favicon-disk-path clean)))
              (if-let* ((path (car disk))
                        (type (cdr disk))
                        (img (egfx-browser--favicon-make-image path type)))
                  (progn
                    (puthash clean img egfx-browser--favicon-cache)
                    img)
                (egfx-browser--favicon-letter-badge clean pal)))))))))))

(defun egfx-browser--favicon-str (host pal &optional private-p fallback)
  "Return a propertized 16x16 favicon string for HOST under palette PAL."
  (let ((img (egfx-browser--favicon-image host pal private-p)))
    (if img
        (propertize (or fallback " ") 'display img)
      "")))

(defun egfx-browser--favicon-store-bytes (host raw-bytes)
  "Persist RAW-BYTES as the cached favicon for HOST and refresh chrome."
  (when (and (stringp host) (not (string-empty-p host))
             (stringp raw-bytes) (> (length raw-bytes) 8)
             (<= (length raw-bytes) 262144))
    (let* ((clean (downcase (string-trim host)))
           (head (substring raw-bytes 0 (min 1024 (length raw-bytes))))
           (det (egfx-browser--favicon-detect-bytes head)))
      (when det
        (let* ((type (car det))
               (ext (cdr det))
               (dir (egfx-browser--favicon-cache-dir))
               (stem (egfx-browser--favicon-host-key clean))
               (img nil))
          (ignore-errors (make-directory dir t))
          (cond
           ((and (eq type 'ico) (not (image-type-available-p 'ico)))
            (let ((tmp (expand-file-name (format "%s.ico.part" stem) dir))
                  (coding-system-for-write 'binary))
              (unwind-protect
                  (progn
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert raw-bytes)
                      (write-region (point-min) (point-max) tmp nil 'silent))
                    (when-let* ((png-bytes (egfx-browser--favicon-extract-ico-png tmp)))
                      (let ((dest (expand-file-name (format "%s.png" stem) dir)))
                        (with-temp-buffer
                          (set-buffer-multibyte nil)
                          (insert png-bytes)
                          (write-region (point-min) (point-max) dest nil 'silent))
                        (setq img (egfx-browser--favicon-make-image dest 'png)))))
                (when (file-exists-p tmp)
                  (ignore-errors (delete-file tmp))))))
           ((image-type-available-p type)
            (let ((dest (expand-file-name (format "%s.%s" stem ext) dir))
                  (coding-system-for-write 'binary))
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert raw-bytes)
                (write-region (point-min) (point-max) dest nil 'silent))
              (setq img (egfx-browser--favicon-make-image dest type)))))
          (when img
            (puthash clean img egfx-browser--favicon-cache)
            (egfx-browser--refresh-all-chrome)
            (egfx-browser--tabs-schedule-refresh)
            img))))))

(defun egfx-browser--favicon-store-data-uri (host data-uri)
  "Decode an image DATA-URI (`data:image/...') and cache it for HOST."
  (when (and (stringp host) (stringp data-uri)
             (let ((case-fold-search t))
               (string-match "\\`data:image/[^;,]+\\(;[^,]*\\)?,\\(.*\\)\\'" data-uri)))
    (let* ((params (or (match-string 1 data-uri) ""))
           (payload (match-string 2 data-uri))
           (raw (condition-case nil
                    (if (let ((case-fold-search t))
                          (string-match-p ";base64\\b" params))
                        (base64-decode-string payload)
                      (url-unhex-string payload))
                  (error nil))))
      (when (and (stringp raw) (> (length raw) 8))
        (egfx-browser--favicon-store-bytes host raw)))))

(defun egfx-browser--favicon-webview-fallback (host url source-buffer)
  "Ask live SOURCE-BUFFER's WebView to fetch/rasterize URL for HOST.
Uses the WebView's own cookies, TLS stack, and proxy when out-of-process
`curl' fails or receives a BMP-only `.ico' without native ICO support."
  (let ((key (cons host url)))
    (when (and (buffer-live-p source-buffer)
               (stringp url)
               (not (gethash key egfx-browser--favicon-webview-tried)))
      (puthash key t egfx-browser--favicon-webview-tried)
      (with-current-buffer source-buffer
        (when (fboundp 'egfx-browser-eval-js)
          (ignore-errors
            (egfx-browser-eval-js
             (format "window.__egfxBridge&&window.__egfxBridge.fetchFavicon(%s,%s);"
                     (json-encode host) (json-encode url)))))))))

(defun egfx-browser--favicon-valid-host-p (host)
  "Return non-nil when HOST is a valid public HTTP(S) hostname for favicons."
  (and (stringp host)
       (let ((h (downcase (string-trim host))))
         (and (not (string-empty-p h))
              (string-match-p "\\`[a-z0-9-]+\\(\\.[a-z0-9-]+\\)+\\'" h)
              (not (string-match-p "\\`\\(localhost\\|127\\.0\\.0\\.1\\)\\'" h))
              (not (string-suffix-p ".local" h))))))

(defun egfx-browser--favicon-request (host &optional icon-url private-p source-buffer)
  "Asynchronously download and cache favicon for HOST from ICON-URL.
Safe no-op when disabled, noninteractive, in private mode, or already cached.
Explicit ICON-URLs supersede speculative `/favicon.ico' requests, support
`data:image/...' URIs, forward `egfx-browser-proxy' to `curl', and fall back
to SOURCE-BUFFER's live WebView when `curl' fails."
  (when (and egfx-browser-show-favicons
             (not noninteractive)
             (not private-p)
             (display-graphic-p)
             (egfx-browser--favicon-valid-host-p host))
    (let* ((clean (downcase (string-trim host)))
           (cached (gethash clean egfx-browser--favicon-cache))
           (is-data (and (stringp icon-url)
                         (let ((case-fold-search t))
                           (string-prefix-p "data:image/" icon-url))))
           (explicit-http (and (stringp icon-url)
                               (string-match-p "\\`https?://" icon-url)))
           (url (cond
                 (is-data icon-url)
                 (explicit-http icon-url)
                 (t (format "https://%s/favicon.ico" clean)))))
      (cond
       (is-data
        (unless (and cached (not (eq cached 'none)))
          (egfx-browser--favicon-store-data-uri clean icon-url)))
       ((and cached (not (eq cached 'none))) nil)
       ((and (not explicit-http) (eq cached 'none)) nil)
       (t
        (let ((disk (egfx-browser--favicon-disk-path clean)))
          (if (and disk (not explicit-http))
              (when-let* ((img (egfx-browser--favicon-make-image (car disk) (cdr disk))))
                (puthash clean img egfx-browser--favicon-cache))
            (let* ((infl (gethash clean egfx-browser--favicon-inflight))
                   (infl-url (car-safe infl))
                   (infl-proc (cdr-safe infl)))
              (cond
               ;; Same URL already inflight: wait for it.
               ((and infl (equal infl-url url)) nil)
               ;; Speculative probe blocked by an explicit probe already inflight.
               ((and infl (not explicit-http)) nil)
               (t
                ;; Explicit <link rel="icon"> supersedes a speculative /favicon.ico fetch.
                (when (and (processp infl-proc) (process-live-p infl-proc))
                  (ignore-errors (delete-process infl-proc)))
                (if (not (executable-find "curl"))
                    (egfx-browser--favicon-webview-fallback clean url source-buffer)
                  (let* ((dir (egfx-browser--favicon-cache-dir))
                         (stem (egfx-browser--favicon-host-key clean))
                         (seq (cl-incf egfx-browser--favicon-seq))
                         (tmp (expand-file-name (format "%s.%d.part" stem seq) dir))
                         (proxy (and (boundp 'egfx-browser-proxy)
                                     (stringp egfx-browser-proxy)
                                     (not (string-empty-p (string-trim egfx-browser-proxy)))
                                     (not (string= (downcase (string-trim egfx-browser-proxy)) "direct"))
                                     (string-trim egfx-browser-proxy)))
                         (cmd (append (list (executable-find "curl")
                                            "-fsSL" "--connect-timeout" "4" "--max-time" "8"
                                            "--max-filesize" "262144"
                                            "-A" "Mozilla/5.0")
                                      (when proxy (list "--proxy" proxy))
                                      (list "-o" tmp url))))
                    (ignore-errors (make-directory dir t))
                    (condition-case nil
                        (let ((proc
                               (make-process
                                :name (format "egfx-favicon-%s" clean)
                                :buffer nil
                                :noquery t
                                :connection-type 'pipe
                                :command cmd
                                :sentinel
                                (lambda (proc _event)
                                  (when (memq (process-status proc) '(exit signal))
                                    (when (eq (cdr-safe (gethash clean egfx-browser--favicon-inflight)) proc)
                                      (remhash clean egfx-browser--favicon-inflight))
                                    (let* ((ok (= (process-exit-status proc) 0))
                                           (det (and ok (egfx-browser--favicon-detect-type tmp)))
                                           (img nil))
                                      (when det
                                        (let ((type (car det))
                                              (ext (cdr det)))
                                          (cond
                                           ((and (eq type 'ico)
                                                 (not (image-type-available-p 'ico)))
                                            (when-let* ((png-bytes (egfx-browser--favicon-extract-ico-png tmp)))
                                              (let ((dest (expand-file-name (format "%s.png" stem) dir))
                                                    (coding-system-for-write 'binary))
                                                (with-temp-buffer
                                                  (set-buffer-multibyte nil)
                                                  (insert png-bytes)
                                                  (write-region (point-min) (point-max) dest nil 'silent))
                                                (setq img (egfx-browser--favicon-make-image dest 'png)))))
                                           ((image-type-available-p type)
                                            (let ((dest (expand-file-name (format "%s.%s" stem ext) dir)))
                                              (ignore-errors (rename-file tmp dest t))
                                              (setq img (egfx-browser--favicon-make-image dest type)))))))
                                      (when (file-exists-p tmp)
                                        (ignore-errors (delete-file tmp)))
                                      (if img
                                          (progn
                                            (puthash clean img egfx-browser--favicon-cache)
                                            (egfx-browser--refresh-all-chrome)
                                            (egfx-browser--tabs-schedule-refresh))
                                        ;; Only run WebView fallback if no newer fetch superseded us.
                                        (unless (or (gethash clean egfx-browser--favicon-inflight)
                                                    (and (gethash clean egfx-browser--favicon-cache)
                                                         (not (eq (gethash clean egfx-browser--favicon-cache) 'none))))
                                          (egfx-browser--favicon-webview-fallback clean url source-buffer)
                                          (unless (gethash clean egfx-browser--favicon-cache)
                                            (puthash clean 'none egfx-browser--favicon-cache))))))))))
                          (puthash clean (cons url proc) egfx-browser--favicon-inflight))
                      (error
                       (remhash clean egfx-browser--favicon-inflight)
                       (when (file-exists-p tmp)
                         (ignore-errors (delete-file tmp)))
                       (egfx-browser--favicon-webview-fallback clean url source-buffer)))))))))))))))

(provide 'egfx-browser-favicon)
;;; egfx-browser-favicon.el ends here
