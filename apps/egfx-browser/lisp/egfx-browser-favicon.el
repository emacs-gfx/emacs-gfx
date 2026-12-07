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
(require 'subr-x)
(require 'egfx)

(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--tabs-schedule-refresh "egfx-browser-tabs" ())
(declare-function egfx-browser--svg-available-p "egfx-browser-tabs" ())

(defcustom egfx-browser-show-favicons t
  "When non-nil, display 16x16 website favicons in `egfx-browser' tabs.
Falls back to a deterministic 16x16 domain-initial vector badge while loading,
offline, or in private tabs (which never touch disk or issue icon fetches)."
  :type 'boolean
  :group 'egfx-browser)

(defvar egfx-browser--favicon-cache (make-hash-table :test #'equal)
  "In-memory map of HOST -> Emacs image descriptor or symbol `none'.")

(defvar egfx-browser--favicon-inflight (make-hash-table :test #'equal)
  "Set of HOST strings currently being fetched asynchronously.")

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

(defun egfx-browser--favicon-detect-type (file)
  "Inspect magic bytes of FILE and return `(TYPE . EXT)' or nil if unsupported."
  (when (and (file-exists-p file)
             (> (or (file-attribute-size (file-attributes file)) 0) 8))
    (condition-case nil
        (let ((head (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally file nil 0 256)
                      (buffer-string))))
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
           ((string-match-p "\\`[\xef\xbb\xbf[:space:]]*\\(<\\?xml\\|<svg\\)" head)
            '(svg . "svg"))
           ((string-prefix-p "\x00\x00\x01\x00" head) '(ico . "ico"))
           (t nil)))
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

(defun egfx-browser--favicon-request (host &optional icon-url private-p)
  "Asynchronously download and cache favicon for HOST from ICON-URL.
Safe no-op when disabled, noninteractive, in private mode, or already cached."
  (when (and egfx-browser-show-favicons
             (not noninteractive)
             (not private-p)
             (display-graphic-p)
             (stringp host)
             (not (string-empty-p host))
             (not (string-match-p "\\`\\(localhost\\|127\\.0\\.0\\.1\\|::1\\|about\\)\\'" (downcase host)))
             (executable-find "curl"))
    (let* ((clean (downcase (string-trim host)))
           (cached (gethash clean egfx-browser--favicon-cache))
           (url (cond
                 ((and (stringp icon-url)
                       (string-match-p "\\`https?://" icon-url))
                  icon-url)
                 (t (format "https://%s/favicon.ico" clean)))))
      (unless (or (gethash clean egfx-browser--favicon-inflight)
                  (and cached (not (eq cached 'none)))
                  (and (not icon-url) (eq cached 'none)))
        (let ((disk (egfx-browser--favicon-disk-path clean)))
          (if (and disk (not icon-url))
              (when-let* ((img (egfx-browser--favicon-make-image (car disk) (cdr disk))))
                (puthash clean img egfx-browser--favicon-cache))
            (let* ((dir (egfx-browser--favicon-cache-dir))
                   (stem (egfx-browser--favicon-host-key clean))
                   (tmp (expand-file-name (format "%s.part" stem) dir)))
              (ignore-errors (make-directory dir t))
              (puthash clean t egfx-browser--favicon-inflight)
              (condition-case nil
                  (make-process
                   :name (format "egfx-favicon-%s" clean)
                   :buffer nil
                   :noquery t
                   :connection-type 'pipe
                   :command (list (executable-find "curl")
                                  "-fsSL" "--connect-timeout" "4" "--max-time" "8"
                                  "--max-filesize" "262144"
                                  "-A" "Mozilla/5.0"
                                  "-o" tmp url)
                   :sentinel
                   (lambda (proc _event)
                     (when (memq (process-status proc) '(exit signal))
                       (remhash clean egfx-browser--favicon-inflight)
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
                           (unless (gethash clean egfx-browser--favicon-cache)
                             (puthash clean 'none egfx-browser--favicon-cache)))))))
                (error
                 (remhash clean egfx-browser--favicon-inflight)
                 (when (file-exists-p tmp)
                   (ignore-errors (delete-file tmp))))))))))))

(provide 'egfx-browser-favicon)
;;; egfx-browser-favicon.el ends here
