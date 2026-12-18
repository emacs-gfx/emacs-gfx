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
(declare-function zlib-decompress-region "decompress.c" (start end &optional allow-partial))

(defcustom egfx-browser-show-favicons t
  "When non-nil, display 16x16 website favicons in `egfx-browser' tabs.
Falls back to a deterministic 16x16 domain-initial vector badge while loading,
offline, or in private tabs (which never touch disk or issue icon fetches)."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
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

(defvar egfx-browser--favicon-disk-index nil
  "In-memory O(1) map of `STEM -> (PATH . TYPE)' for `favicons/' cache dir.")

(defvar egfx-browser--favicon-disk-index-dir nil
  "Expanded directory path currently indexed in `egfx-browser--favicon-disk-index'.")

(defvar egfx-browser--favicon-miss-cache (make-hash-table :test #'equal)
  "Negative TTL cache `HOST -> TIMESTAMP' preventing repeated failed fetches.")

(defconst egfx-browser--favicon-miss-ttl 600.0
  "Seconds to suppress speculative re-fetches after a favicon download fails.")

(defconst egfx-browser--favicon-max-concurrent 3
  "Maximum concurrent background `curl' favicon processes.")

(defvar egfx-browser--favicon-queue nil
  "FIFO queue of `(HOST ICON-URL SOURCE-BUFFER)' awaiting background fetch.")

(defvar egfx-browser--favicon-queue-set (make-hash-table :test #'equal)
  "Set of `HOST' strings currently queued in `egfx-browser--favicon-queue'.")

(defvar egfx-browser--favicon-queue-timer nil
  "Debounced timer draining `egfx-browser--favicon-queue' off the render path.")

(defvar egfx-browser--favicon-refresh-timer nil
  "Coalesced timer refreshing browser chrome after async favicons arrive.")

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

(defun egfx-browser--favicon-ext-type (ext)
  "Map lowercase filename extension EXT to canonical favicon image symbol."
  (pcase ext
    ("png" 'png)
    ("svg" 'svg)
    ("ico" 'ico)
    ("jpg" 'jpeg)
    ("gif" 'gif)
    ("webp" 'webp)
    (_ nil)))

(defun egfx-browser--favicon-type-rank (type)
  "Return priority rank for favicon TYPE (`png' preferred over raw `svg')."
  (pcase type
    ('png 6)
    ('svg 5)
    ('ico 4)
    ('jpeg 3)
    ('gif 2)
    ('webp 1)
    (_ 0)))

(defun egfx-browser--favicon-ensure-disk-index ()
  "Return O(1) in-memory `STEM -> (PATH . TYPE)' table for `favicons/'."
  (let ((dir (file-name-as-directory
              (expand-file-name (egfx-browser--favicon-cache-dir)))))
    (if (and (hash-table-p egfx-browser--favicon-disk-index)
             (equal dir egfx-browser--favicon-disk-index-dir))
        egfx-browser--favicon-disk-index
      (let ((ht (make-hash-table :test #'equal)))
        (when (file-directory-p dir)
          (dolist (fname (ignore-errors
                           (directory-files
                            dir nil
                            "\\`[0-9a-f]\\{24\\}\\.\\(png\\|svg\\|ico\\|jpg\\|gif\\|webp\\)\\'"
                            t)))
            (let* ((ext (downcase (or (file-name-extension fname) "")))
                   (type (egfx-browser--favicon-ext-type ext))
                   (stem (file-name-sans-extension fname))
                   (full (expand-file-name fname dir))
                   (prev (gethash stem ht)))
              (when (and type
                         (or (null prev)
                             (> (egfx-browser--favicon-type-rank type)
                                (egfx-browser--favicon-type-rank (cdr prev)))))
                (puthash stem (cons full type) ht)))))
        (setq egfx-browser--favicon-disk-index ht
              egfx-browser--favicon-disk-index-dir dir)
        ht))))

(defun egfx-browser--favicon-index-put (stem path type)
  "Record newly written favicon PATH of TYPE for STEM in the O(1) disk index."
  (when (and (stringp stem) (stringp path) type)
    (let* ((idx (egfx-browser--favicon-ensure-disk-index))
           (exp (expand-file-name path))
           (prev (gethash stem idx)))
      (when (boundp 'egfx-browser--favicon-adapt-cache)
        (remhash (cons exp t) egfx-browser--favicon-adapt-cache)
        (remhash (cons exp nil) egfx-browser--favicon-adapt-cache))
      (when (or (null prev)
                (>= (egfx-browser--favicon-type-rank type)
                    (egfx-browser--favicon-type-rank (cdr prev))))
        (puthash stem (cons exp type) idx)))))

(defun egfx-browser--favicon-miss-recent-p (clean-host)
  "Return non-nil when CLEAN-HOST failed a favicon fetch within TTL."
  (when-let* ((ts (gethash clean-host egfx-browser--favicon-miss-cache)))
    (if (< (- (float-time) ts) egfx-browser--favicon-miss-ttl)
        t
      (remhash clean-host egfx-browser--favicon-miss-cache)
      nil)))

(defun egfx-browser--favicon-schedule-chrome-refresh ()
  "Coalesce chrome & tab refreshes after background favicon writes complete."
  (if noninteractive
      (progn
        (egfx-browser--refresh-all-chrome)
        (egfx-browser--tabs-schedule-refresh))
    (unless (timerp egfx-browser--favicon-refresh-timer)
      (setq egfx-browser--favicon-refresh-timer
            (run-at-time
             0.10 nil
             (lambda ()
               (setq egfx-browser--favicon-refresh-timer nil)
               (egfx-browser--refresh-all-chrome)
               (egfx-browser--tabs-schedule-refresh)))))))

(defun egfx-browser--favicon-disk-path (host)
  "Return existing cached `(PATH . TYPE)' for HOST in O(1), or nil."
  (let* ((idx (egfx-browser--favicon-ensure-disk-index))
         (stem (egfx-browser--favicon-host-key host)))
    (gethash stem idx)))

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
                        (egfx-browser--favicon-index-put stem dest 'png)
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
              (egfx-browser--favicon-index-put stem dest type)
              (setq img (egfx-browser--favicon-make-image dest type)))))
          (when img
            (remhash clean egfx-browser--favicon-miss-cache)
            (puthash clean img egfx-browser--favicon-cache)
            (egfx-browser--favicon-schedule-chrome-refresh)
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

(defun egfx-browser--favicon-pump-queue ()
  "Start queued favicon downloads up to `egfx-browser--favicon-max-concurrent'."
  (while (and egfx-browser--favicon-queue
              (< (hash-table-count egfx-browser--favicon-inflight)
                 egfx-browser--favicon-max-concurrent))
    (let* ((item (pop egfx-browser--favicon-queue))
           (host (nth 0 item))
           (icon-url (nth 1 item))
           (src-buf (nth 2 item)))
      (remhash host egfx-browser--favicon-queue-set)
      (egfx-browser--favicon-request host icon-url nil src-buf))))

(defun egfx-browser--favicon-enqueue (host &optional icon-url private-p source-buffer)
  "Enqueue HOST for background favicon download without blocking UI `:render'."
  (when (and egfx-browser-show-favicons
             (not noninteractive)
             (not private-p)
             (display-graphic-p)
             (egfx-browser--favicon-valid-host-p host))
    (let* ((clean (downcase (string-trim host)))
           (cached (gethash clean egfx-browser--favicon-cache))
           (explicit-p (and (stringp icon-url) (not (string-empty-p icon-url)))))
      (unless (or (and cached (not (eq cached 'none)))
                  (and (not explicit-p)
                       (or (eq cached 'none)
                           (egfx-browser--favicon-miss-recent-p clean)
                           (gethash clean egfx-browser--favicon-inflight)
                           (gethash clean egfx-browser--favicon-queue-set))))
        (unless (gethash clean egfx-browser--favicon-queue-set)
          (puthash clean t egfx-browser--favicon-queue-set)
          (setq egfx-browser--favicon-queue
                (nconc egfx-browser--favicon-queue
                       (list (list clean icon-url source-buffer)))))
        (unless (timerp egfx-browser--favicon-queue-timer)
          (setq egfx-browser--favicon-queue-timer
                (run-at-time
                 0.04 nil
                 (lambda ()
                   (setq egfx-browser--favicon-queue-timer nil)
                   (egfx-browser--favicon-pump-queue)))))))))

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
       ((and (not explicit-http)
             (or (eq cached 'none)
                 (egfx-browser--favicon-miss-recent-p clean)))
        nil)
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
                                           (written nil)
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
                                                (egfx-browser--favicon-index-put stem dest 'png)
                                                (setq written t
                                                      img (egfx-browser--favicon-make-image dest 'png)))))
                                           ((or (eq type 'svg) (image-type-available-p type))
                                            (let ((dest (expand-file-name (format "%s.%s" stem ext) dir)))
                                              (when (ignore-errors (rename-file tmp dest t) t)
                                                (egfx-browser--favicon-index-put stem dest type)
                                                (setq written t
                                                      img (egfx-browser--favicon-make-image dest type))))))))
                                      (when (file-exists-p tmp)
                                        (ignore-errors (delete-file tmp)))
                                      (if (or img written)
                                          (progn
                                            (remhash clean egfx-browser--favicon-miss-cache)
                                            (when img
                                              (puthash clean img egfx-browser--favicon-cache))
                                            (egfx-browser--favicon-schedule-chrome-refresh))
                                        ;; Only run WebView fallback if no newer fetch superseded us.
                                        (unless (or (gethash clean egfx-browser--favicon-inflight)
                                                    (and (gethash clean egfx-browser--favicon-cache)
                                                         (not (eq (gethash clean egfx-browser--favicon-cache) 'none))))
                                          (puthash clean (float-time) egfx-browser--favicon-miss-cache)
                                          (egfx-browser--favicon-webview-fallback clean url source-buffer)
                                          (unless (gethash clean egfx-browser--favicon-cache)
                                            (puthash clean 'none egfx-browser--favicon-cache))))
                                      (egfx-browser--favicon-pump-queue)))))))
                          (puthash clean (cons url proc) egfx-browser--favicon-inflight))
                      (error
                       (remhash clean egfx-browser--favicon-inflight)
                       (puthash clean (float-time) egfx-browser--favicon-miss-cache)
                       (when (file-exists-p tmp)
                         (ignore-errors (delete-file tmp)))
                       (egfx-browser--favicon-webview-fallback clean url source-buffer)
                       (egfx-browser--favicon-pump-queue)))))))))))))))

(defvar egfx-browser--favicon-svg-inflight (make-hash-table :test #'equal)
  "Set of `.svg' favicon paths currently rasterizing to `.png' in background.")

(defun egfx-browser--favicon-rasterize-svg-async (svg-path png-path)
  "Rasterize SVG-PATH into 64x64 PNG-PATH asynchronously and refresh chrome."
  (unless (or noninteractive (gethash svg-path egfx-browser--favicon-svg-inflight))
    (when-let* ((bin (or (executable-find "rsvg-convert")
                         (and (file-executable-p "/opt/homebrew/bin/rsvg-convert")
                              "/opt/homebrew/bin/rsvg-convert")
                         (and (file-executable-p "/usr/local/bin/rsvg-convert")
                              "/usr/local/bin/rsvg-convert"))))
      (puthash svg-path t egfx-browser--favicon-svg-inflight)
      (let ((tmp (concat png-path ".part")))
        (condition-case nil
            (make-process
             :name "egfx-favicon-svg"
             :buffer nil
             :noquery t
             :connection-type 'pipe
             :command (list bin "-w" "64" "-h" "64" svg-path "-o" tmp)
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (remhash svg-path egfx-browser--favicon-svg-inflight)
                 (if (and (= (process-exit-status proc) 0)
                          (file-exists-p tmp)
                          (> (or (file-attribute-size (file-attributes tmp)) 0) 8))
                     (progn
                       (ignore-errors (rename-file tmp png-path t))
                       (egfx-browser--favicon-index-put
                        (file-name-base png-path) png-path 'png)
                       (egfx-browser--favicon-schedule-chrome-refresh))
                   (when (file-exists-p tmp)
                     (ignore-errors (delete-file tmp)))))))
          (error
           (remhash svg-path egfx-browser--favicon-svg-inflight)))))))

(defvar egfx-browser--favicon-adapt-cache (make-hash-table :test #'equal)
  "Memoized cache `(PATH . DARK-P)' -> `(:path STR :style SYM :mtime TIME)'.")

(defconst egfx-browser--png-magic
  (unibyte-string #x89 ?P ?N ?G ?\r ?\n #x1a ?\n)
  "8-byte PNG file signature (unibyte).")

(defvar egfx-browser--png-crc32-table nil
  "Lazily initialized 256-entry IEEE CRC-32 lookup table for PNG chunk writing.")

(defun egfx-browser--png-u32be (n)
  "Encode unsigned 32-bit integer N as a 4-byte big-endian unibyte string."
  (unibyte-string (logand (ash n -24) #xff)
                  (logand (ash n -16) #xff)
                  (logand (ash n -8) #xff)
                  (logand n #xff)))

(defun egfx-browser--png-read-u32be (str off)
  "Read big-endian unsigned 32-bit integer from unibyte STR at byte OFF."
  (logior (ash (aref str off) 24)
          (ash (aref str (+ off 1)) 16)
          (ash (aref str (+ off 2)) 8)
          (aref str (+ off 3))))

(defun egfx-browser--png-crc32 (bytes)
  "Compute IEEE CRC-32 over unibyte string BYTES."
  (unless egfx-browser--png-crc32-table
    (let ((tbl (make-vector 256 0)))
      (dotimes (i 256)
        (let ((c i))
          (dotimes (_ 8)
            (setq c (if (/= (logand c 1) 0)
                        (logxor #xedb88320 (ash c -1))
                      (ash c -1))))
          (aset tbl i c)))
      (setq egfx-browser--png-crc32-table tbl)))
  (let ((crc #xffffffff)
        (tbl egfx-browser--png-crc32-table)
        (len (length bytes))
        (i 0))
    (while (< i len)
      (setq crc (logxor (aref tbl (logand (logxor crc (aref bytes i)) #xff))
                        (ash crc -8))
            i (1+ i)))
    (logand (logxor crc #xffffffff) #xffffffff)))

(defun egfx-browser--png-chunk (type data)
  "Build one PNG chunk with 4-byte ASCII TYPE and unibyte DATA."
  (let ((body (concat type data)))
    (concat (egfx-browser--png-u32be (length data))
            body
            (egfx-browser--png-u32be (egfx-browser--png-crc32 body)))))

(defun egfx-browser--png-zlib-stored (raw)
  "Wrap unibyte RAW bytes in a valid uncompressed zlib stream (RFC 1950)."
  (let ((len (length raw))
        (pos 0)
        (s1 1)
        (s2 0)
        (parts (list (unibyte-string #x78 #x01))))
    (let ((i 0))
      (while (< i len)
        (setq s1 (mod (+ s1 (aref raw i)) 65521)
              s2 (mod (+ s2 s1) 65521)
              i (1+ i))))
    (while (or (< pos len) (= len 0))
      (let* ((chunk-len (min 65535 (- len pos)))
             (last-p (>= (+ pos chunk-len) len))
             (nlen (logxor chunk-len #xffff)))
        (push (unibyte-string (if last-p 1 0)
                              (logand chunk-len #xff)
                              (logand (ash chunk-len -8) #xff)
                              (logand nlen #xff)
                              (logand (ash nlen -8) #xff))
              parts)
        (when (> chunk-len 0)
          (push (substring raw pos (+ pos chunk-len)) parts))
        (setq pos (+ pos chunk-len))
        (when (= len 0) (setq pos 1 len 1))))
    (push (egfx-browser--png-u32be (logior (ash s2 16) s1)) parts)
    (apply #'concat (nreverse parts))))

(defun egfx-browser--png-paeth (a b c)
  "PNG Paeth predictor for bytes A (left), B (up), C (up-left)."
  (let* ((p (- (+ a b) c))
         (pa (abs (- p a)))
         (pb (abs (- p b)))
         (pc (abs (- p c))))
    (cond ((and (<= pa pb) (<= pa pc)) a)
          ((<= pb pc) b)
          (t c))))

(defun egfx-browser--favicon-decode-png-rgba (path)
  "Decode 8-bit non-interlaced PNG at PATH into `(:w W :h H :rgba VEC)' or nil.
Supports grayscale (0), RGB (2), indexed (3 + PLTE/tRNS), gray-alpha (4), and
RGBA (6) using Emacs's built-in C `zlib-decompress-region'."
  (when (and (fboundp 'zlib-available-p) (zlib-available-p)
             (fboundp 'zlib-decompress-region)
             (file-readable-p path)
             (<= (or (file-attribute-size (file-attributes path)) 0) 262144))
    (condition-case nil
        (let* ((bytes (with-temp-buffer
                        (set-buffer-multibyte nil)
                        (insert-file-contents-literally path)
                        (buffer-string)))
               (blen (length bytes)))
          (when (and (> blen 33) (string-prefix-p egfx-browser--png-magic bytes))
            (let ((pos 8)
                  (w 0) (h 0) (bd 0) (ct -1) (interlace 0)
                  (plte nil) (trns nil) (idats nil))
              (while (<= (+ pos 12) blen)
                (let* ((clen (egfx-browser--png-read-u32be bytes pos))
                       (ctype (substring bytes (+ pos 4) (+ pos 8)))
                       (dstart (+ pos 8))
                       (dend (+ dstart clen)))
                  (if (> (+ dend 4) blen)
                      (setq pos blen)
                    (cond
                     ((and (string= ctype "IHDR") (= clen 13))
                      (setq w (egfx-browser--png-read-u32be bytes dstart)
                            h (egfx-browser--png-read-u32be bytes (+ dstart 4))
                            bd (aref bytes (+ dstart 8))
                            ct (aref bytes (+ dstart 9))
                            interlace (aref bytes (+ dstart 12))))
                     ((string= ctype "PLTE")
                      (setq plte (substring bytes dstart dend)))
                     ((string= ctype "tRNS")
                      (setq trns (substring bytes dstart dend)))
                     ((string= ctype "IDAT")
                      (push (substring bytes dstart dend) idats))
                     ((string= ctype "IEND")
                      (setq pos blen)))
                    (setq pos (+ dend 4)))))
              (when (and (> w 0) (> h 0) (<= w 256) (<= h 256)
                         (= bd 8) (= interlace 0)
                         (memq ct '(0 2 3 4 6))
                         idats
                         (or (/= ct 3) (and plte (>= (length plte) 3))))
                (let* ((bpp (pcase ct (0 1) (2 3) (3 1) (4 2) (6 4)))
                       (stride (* w bpp))
                       (raw (with-temp-buffer
                              (set-buffer-multibyte nil)
                              (dolist (part (nreverse idats)) (insert part))
                              (when (zlib-decompress-region (point-min) (point-max))
                                (buffer-string)))))
                  (when (and raw (>= (length raw) (* h (1+ stride))))
                    (let ((prev (make-vector stride 0))
                          (cur (make-vector stride 0))
                          (rgba (make-vector (* w h 4) 0))
                          (src 0)
                          (dst 0))
                      (dotimes (_y h)
                        (let ((ftype (aref raw src)))
                          (setq src (1+ src))
                          (dotimes (x stride)
                            (let* ((v (aref raw (+ src x)))
                                   (a (if (>= x bpp) (aref cur (- x bpp)) 0))
                                   (b (aref prev x))
                                   (c (if (>= x bpp) (aref prev (- x bpp)) 0))
                                   (rec (pcase ftype
                                          (0 v)
                                          (1 (logand (+ v a) #xff))
                                          (2 (logand (+ v b) #xff))
                                          (3 (logand (+ v (ash (+ a b) -1)) #xff))
                                          (4 (logand (+ v (egfx-browser--png-paeth a b c)) #xff))
                                          (_ v))))
                              (aset cur x rec)))
                          (setq src (+ src stride))
                          (dotimes (px w)
                            (let ((r 0) (g 0) (bl 0) (al 255))
                              (pcase ct
                                (6 (let ((o (* px 4)))
                                     (setq r (aref cur o) g (aref cur (+ o 1))
                                           bl (aref cur (+ o 2)) al (aref cur (+ o 3)))))
                                (2 (let ((o (* px 3)))
                                     (setq r (aref cur o) g (aref cur (+ o 1))
                                           bl (aref cur (+ o 2)))))
                                (4 (let ((o (* px 2)))
                                     (setq r (aref cur o) g r bl r al (aref cur (+ o 1)))))
                                (0 (setq r (aref cur px) g r bl r))
                                (3 (let* ((idx (aref cur px))
                                          (po (* idx 3)))
                                     (when (< (+ po 2) (length plte))
                                       (setq r (aref plte po)
                                             g (aref plte (+ po 1))
                                             bl (aref plte (+ po 2))))
                                     (when (and trns (< idx (length trns)))
                                       (setq al (aref trns idx))))))
                              (aset rgba dst r)
                              (aset rgba (+ dst 1) g)
                              (aset rgba (+ dst 2) bl)
                              (aset rgba (+ dst 3) al)
                              (setq dst (+ dst 4))))
                          (let ((tmp prev)) (setq prev cur cur tmp))))
                      (list :w w :h h :rgba rgba))))))))
      (error nil))))

(defun egfx-browser--favicon-write-rgba-png (dest w h rgba)
  "Write W x H 8-bit RGBA vector RGBA atomically to PNG file DEST."
  (condition-case nil
      (let* ((stride (* w 4))
             (scanlines (make-string (* h (1+ stride)) 0))
             (src 0)
             (dst 0))
        (dotimes (_y h)
          (aset scanlines dst 0) ; filter type 0 (None)
          (setq dst (1+ dst))
          (dotimes (_x stride)
            (aset scanlines dst (aref rgba src))
            (setq src (1+ src) dst (1+ dst))))
        (let* ((ihdr (concat (egfx-browser--png-u32be w)
                             (egfx-browser--png-u32be h)
                             (unibyte-string 8 6 0 0 0)))
               (zdata (egfx-browser--png-zlib-stored scanlines))
               (png (concat egfx-browser--png-magic
                            (egfx-browser--png-chunk "IHDR" ihdr)
                            (egfx-browser--png-chunk "IDAT" zdata)
                            (egfx-browser--png-chunk "IEND" "")))
               (tmp (concat dest ".part"))
               (coding-system-for-write 'binary))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert png)
            (write-region (point-min) (point-max) tmp nil 'silent))
          (rename-file tmp dest t)
          dest))
    (error nil)))

(defun egfx-browser--favicon-adapt-png (path dark-p)
  "Analyze PNG PATH for contrast on DARK-P background; return `(:path P :style S)'.
Generates and caches an inverted monochrome silhouette PNG (`-dark.png' or
`-light.png') when a transparent monochrome icon would otherwise disappear
against the host theme background (e.g. black GitHub Octocat on dark themes).
Returns `:style' as `normal', `dark-opaque' (needs subtle light rim on dark
chrome), or `light-opaque' (needs subtle dark rim on light chrome)."
  (let* ((key (cons path (and dark-p t)))
         (cached (gethash key egfx-browser--favicon-adapt-cache))
         (indexed-p (and (stringp egfx-browser--favicon-disk-index-dir)
                         (string-prefix-p egfx-browser--favicon-disk-index-dir path))))
    (if (and cached indexed-p)
        cached
      (let ((mtime (and (file-exists-p path)
                        (file-attribute-modification-time (file-attributes path)))))
        (if (and cached
                 (equal (plist-get cached :mtime) mtime)
                 (file-readable-p (plist-get cached :path)))
            cached
          (let ((res (list :path path :style 'normal :mtime mtime)))
            (when (string-suffix-p ".png" (downcase path))
              (when-let* ((dec (egfx-browser--favicon-decode-png-rgba path)))
                (let* ((w (plist-get dec :w))
                       (h (plist-get dec :h))
                       (rgba (plist-get dec :rgba))
                       (total (* w h))
                       (opaque 0)
                       (bright 0)
                       (dark-px 0)
                       (sum-luma 0.0)
                       (sum-chroma 0.0)
                       (i 0)
                       (n (* total 4)))
                  (while (< i n)
                    (let ((a (aref rgba (+ i 3))))
                      (when (> a 40)
                        (let* ((r (/ (float (aref rgba i)) 255.0))
                               (g (/ (float (aref rgba (+ i 1))) 255.0))
                               (b (/ (float (aref rgba (+ i 2))) 255.0))
                               (luma (+ (* 0.2126 r) (* 0.7152 g) (* 0.0722 b)))
                               (chroma (- (max r g b) (min r g b))))
                          (setq opaque (1+ opaque)
                                sum-luma (+ sum-luma luma)
                                sum-chroma (+ sum-chroma chroma))
                          (when (> luma 0.65) (setq bright (1+ bright)))
                          (when (< luma 0.30) (setq dark-px (1+ dark-px))))))
                    (setq i (+ i 4)))
                  (when (> opaque 0)
                    (let* ((opaque-ratio (/ (float opaque) (float total)))
                           (avg-luma (/ sum-luma (float opaque)))
                           (avg-chroma (/ sum-chroma (float opaque)))
                           (bright-ratio (/ (float bright) (float opaque)))
                           (dark-ratio (/ (float dark-px) (float opaque)))
                           (stem (file-name-sans-extension path)))
                      (cond
                       ;; Dark monochrome transparent silhouette on dark theme -> invert to crisp off-white!
                       ((and dark-p
                             (< avg-luma 0.30)
                             (< avg-chroma 0.22)
                             (< bright-ratio 0.12)
                             (< opaque-ratio 0.92))
                        (let ((dest (concat stem "-dark.png")))
                          (unless (and (file-readable-p dest)
                                       (> (or (file-attribute-size (file-attributes dest)) 0) 32)
                                       (not (time-less-p
                                             (file-attribute-modification-time (file-attributes dest))
                                             mtime)))
                            (let ((inv (copy-sequence rgba))
                                  (j 0))
                              (while (< j n)
                                (when (> (aref inv (+ j 3)) 0)
                                  (aset inv j (min 246 (+ 16 (- 255 (aref inv j)))))
                                  (aset inv (+ j 1) (min 246 (+ 16 (- 255 (aref inv (+ j 1))))))
                                  (aset inv (+ j 2) (min 246 (+ 16 (- 255 (aref inv (+ j 2)))))))
                                (setq j (+ j 4)))
                              (egfx-browser--favicon-write-rgba-png dest w h inv)))
                          (when (file-readable-p dest)
                            (setq res (list :path dest :style 'normal :mtime mtime)))))
                       ;; Opaque dark icon box (e.g. dark square with white logo) on dark theme -> add subtle rim!
                       ((and dark-p (< avg-luma 0.26) (>= opaque-ratio 0.92))
                        (setq res (list :path path :style 'dark-opaque :mtime mtime)))
                       ;; White monochrome transparent silhouette on light theme -> invert to crisp charcoal!
                       ((and (not dark-p)
                             (> avg-luma 0.78)
                             (< avg-chroma 0.20)
                             (< dark-ratio 0.12)
                             (< opaque-ratio 0.92))
                        (let ((dest (concat stem "-light.png")))
                          (unless (and (file-readable-p dest)
                                       (> (or (file-attribute-size (file-attributes dest)) 0) 32)
                                       (not (time-less-p
                                             (file-attribute-modification-time (file-attributes dest))
                                             mtime)))
                            (let ((inv (copy-sequence rgba))
                                  (j 0))
                              (while (< j n)
                                (when (> (aref inv (+ j 3)) 0)
                                  (aset inv j (max 24 (- 255 (aref inv j))))
                                  (aset inv (+ j 1) (max 24 (- 255 (aref inv (+ j 1)))))
                                  (aset inv (+ j 2) (max 24 (- 255 (aref inv (+ j 2))))))
                                (setq j (+ j 4)))
                              (egfx-browser--favicon-write-rgba-png dest w h inv)))
                          (when (file-readable-p dest)
                            (setq res (list :path dest :style 'normal :mtime mtime)))))
                       ;; Opaque bright white icon box on light theme -> add subtle dark hairline rim!
                       ((and (not dark-p) (> avg-luma 0.86) (>= opaque-ratio 0.92))
                        (setq res (list :path path :style 'light-opaque :mtime mtime)))))))))
            (puthash key res egfx-browser--favicon-adapt-cache)
            res))))))

(defun egfx-browser--favicon-adapted-info (host dark-p &optional private-p source-buffer)
  "Return theme-adapted favicon plist `(:path PATH :style SYM)' for HOST, or nil."
  (when-let* ((raw (egfx-browser--favicon-raster-path host private-p source-buffer)))
    (egfx-browser--favicon-adapt-png raw dark-p)))

(defun egfx-browser--favicon-raster-path (host &optional private-p source-buffer)
  "Return cached raster favicon path for HOST in O(1), or nil while queued.
Performs zero disk `stat's or synchronous `CreateProcess' calls on the render
path; enqueues missing icons (or `.svg' -> `.png' rasterization) on a debounced
background timer so large Hub lists switch in `< 1 ms'."
  (when (and egfx-browser-show-favicons
             (not private-p)
             (stringp host)
             (not (string-empty-p (string-trim host))))
    (let* ((clean (downcase (string-trim host)))
           (disk (egfx-browser--favicon-disk-path clean)))
      (cond
       ((and disk (memq (cdr disk) '(png ico jpeg gif webp)))
        (car disk))
       ((and disk (eq (cdr disk) 'svg))
        (let ((svg (car disk))
              (png (concat (file-name-sans-extension (car disk)) ".png")))
          (unless (or noninteractive
                      (gethash svg egfx-browser--favicon-svg-inflight))
            (run-at-time 0.02 nil #'egfx-browser--favicon-rasterize-svg-async svg png))
          nil))
       (t
        (egfx-browser--favicon-enqueue clean nil private-p source-buffer)
        nil)))))

(provide 'egfx-browser-favicon)
;;; egfx-browser-favicon.el ends here
