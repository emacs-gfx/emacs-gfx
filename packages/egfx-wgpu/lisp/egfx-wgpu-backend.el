;;; egfx-wgpu-backend.el --- Native Rust wgpu module loader and ABI bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal native bridge for `egfx-wgpu'.  Discovers and loads
;; `egfx-wgpu-native', registers the `"egfx-wgpu"' direct-GPU provider with
;; `egfx' via `egfx-register-native-module', and parses adapter/stats payloads.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function egfx-wgpu--native-version "egfx-wgpu-native" ())
(declare-function egfx-wgpu--native-available-p "egfx-wgpu-native" ())
(declare-function egfx-wgpu--native-adapter-info "egfx-wgpu-native" ())
(declare-function egfx-wgpu--native-register-egfx "egfx-wgpu-native" (abi-handle))

(define-error 'egfx-wgpu-error "EGFX WGPU error")

(defconst egfx-wgpu--native-abi-version "1"
  "Cache ABI directory version for prebuilt `egfx-wgpu-native' binaries.")

(defvar egfx-wgpu--native-module-file nil
  "Explicit path to the compiled `egfx-wgpu-native' dynamic module, or nil.")

(defvar egfx-wgpu--loaded-module-file nil
  "Loaded path of the `egfx-wgpu-native' dynamic module, or nil.")

(defvar egfx-wgpu--module-failed nil
  "Cons `(FILE . MTIME)' recording a previously failed module load attempt.")

(defvar egfx-wgpu--module-last-error nil
  "Last native module load error string, or nil.")

(defvar egfx-wgpu--egfx-registered nil
  "Non-nil once the `egfx-wgpu' provider has been registered with `egfx'.")

(defun egfx-wgpu--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-wgpu--package-root ()
  "Return the root directory of `egfx-wgpu', or nil."
  (or (let ((lib (ignore-errors (locate-library "egfx-wgpu"))))
        (and lib (not (string-suffix-p ".eln" lib))
             (file-name-directory lib)))
      (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           (expand-file-name ".." (file-name-directory load-file-name)))))

(defun egfx-wgpu--cache-module-paths ()
  "Return candidate user-cache paths for a prebuilt `egfx-wgpu-native' module."
  (let* ((xdg-base
          (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                (and xdg (not (string-empty-p xdg)) xdg))
              (expand-file-name "~/.cache")))
         (roots (delq nil
                      (list (expand-file-name "emacs-gfx/native" xdg-base)
                            (and (boundp 'etaf-install-native-directory)
                                 (symbol-value 'etaf-install-native-directory))
                            (expand-file-name "emacs-taf/native" xdg-base))))
         (fname (format "egfx-wgpu-native.%s" (egfx-wgpu--module-extension)))
         (rel (concat "egfx-wgpu/" egfx-wgpu--native-abi-version)))
    (mapcar (lambda (root)
              (expand-file-name fname (expand-file-name rel root)))
            (cl-remove-duplicates roots :test #'equal))))

(defun egfx-wgpu--discover-module-path ()
  "Locate the compiled `egfx-wgpu-native' dynamic module on disk, or nil."
  (let* ((root (egfx-wgpu--package-root))
         (ext (egfx-wgpu--module-extension))
         (candidates
          (append
           (delq nil
                 (list egfx-wgpu--native-module-file
                       (and root
                            (expand-file-name
                             (format "native/egfx-wgpu-native.%s" ext) root))))
           (egfx-wgpu--cache-module-paths))))
    (cl-find-if #'file-exists-p candidates)))

(defun egfx-wgpu--load-module ()
  "Load `egfx-wgpu-native' once and register it with `egfx'.
Return loaded path (or t) on success, or nil on failure."
  (let ((loaded
         (cond
          (egfx-wgpu--loaded-module-file egfx-wgpu--loaded-module-file)
          ((fboundp 'egfx-wgpu--native-available-p)
           (setq egfx-wgpu--module-last-error nil
                 egfx-wgpu--loaded-module-file
                 (or (egfx-wgpu--discover-module-path) t)))
          ((not (fboundp 'module-load))
           (setq egfx-wgpu--module-last-error "Emacs built without dynamic module support")
           nil)
          (t
           (let ((file (egfx-wgpu--discover-module-path)))
             (if (not file)
                 (progn
                   (setq egfx-wgpu--module-last-error
                         (format "egfx-wgpu-native.%s not found (build with make -C native)"
                                 (egfx-wgpu--module-extension)))
                   nil)
               (let* ((attrs (file-attributes file))
                      (mtime (and attrs (file-attribute-modification-time attrs))))
                 (unless (and (consp egfx-wgpu--module-failed)
                              (equal (car egfx-wgpu--module-failed) file)
                              (equal (cdr egfx-wgpu--module-failed) mtime))
                   (let ((load-err nil))
                     (if (condition-case err
                             (progn (module-load file) t)
                           (error
                            (setq load-err (error-message-string err))
                            nil))
                         (setq egfx-wgpu--module-failed nil
                               egfx-wgpu--module-last-error nil
                               egfx-wgpu--loaded-module-file file)
                       (setq egfx-wgpu--module-failed (cons file mtime)
                             egfx-wgpu--module-last-error
                             (format "Failed to load %s: %s" file (or load-err "unknown")))
                       nil))))))))))
    (when (and loaded (not egfx-wgpu--egfx-registered)
               (fboundp 'egfx-wgpu--native-register-egfx))
      (when (egfx-register-native-module #'egfx-wgpu--native-register-egfx)
        (setq egfx-wgpu--egfx-registered t)))
    loaded))

(defun egfx-wgpu--parse-kv-lines (raw)
  "Parse newline-delimited `key=value' string RAW into a plist."
  (let ((out nil))
    (when (stringp raw)
      (dolist (line (split-string raw "\n" t))
        (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" line)
          (let ((k (match-string 1 line))
                (v (match-string 2 line)))
            (pcase k
              ("fps"         (setq out (plist-put out :fps (string-to-number v))))
              ("speed"       (setq out (plist-put out :speed (string-to-number v))))
              ("frames"      (setq out (plist-put out :frames (string-to-number v))))
              ("width"       (setq out (plist-put out :width (string-to-number v))))
              ("height"      (setq out (plist-put out :height (string-to-number v))))
              ("paused"      (setq out (plist-put out :paused (string= v "1"))))
              ("name"        (setq out (plist-put out :name v)))
              ("adapter"     (setq out (plist-put out :adapter v)))
              ("backend"     (setq out (plist-put out :backend v)))
              ("device_type" (setq out (plist-put out :device-type v)))
              ("driver"      (setq out (plist-put out :driver v)))
              ("driver_info" (setq out (plist-put out :driver-info v)))
              ("format"      (setq out (plist-put out :format v)))
              ("mode"        (setq out (plist-put out :mode v)))
              ("postfx"      (setq out (plist-put out :postfx v)))
              ("sprites"     (setq out (plist-put out :sprites (string-to-number v))))
              ("textures"    (setq out (plist-put out :textures (string-to-number v))))
              ("preset"      (setq out (plist-put out :preset v))))))))
    out))

(defun egfx-wgpu--call (canvas method &rest args)
  "Invoke native `egfx-wgpu' command METHOD with ARGS on live CANVAS."
  (unless (and canvas (egfx-live-p canvas))
    (signal 'egfx-wgpu-error '("No live egfx-wgpu canvas")))
  (condition-case err
      (apply #'egfx-native-call canvas method args)
    (egfx-error
     (signal 'egfx-wgpu-error (cdr err)))))

(provide 'egfx-wgpu-backend)
;;; egfx-wgpu-backend.el ends here
