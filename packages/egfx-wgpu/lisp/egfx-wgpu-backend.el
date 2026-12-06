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

(defvar egfx-wgpu--native-module-file nil
  "Explicit path to the compiled `egfx-wgpu-native' dynamic module, or nil.")

(defvar egfx-wgpu--loaded-module-file nil
  "Loaded path of the `egfx-wgpu-native' dynamic module, or nil.")

(defvar egfx-wgpu--module-last-error nil
  "Last native module load error string, or nil.")

(defvar egfx-wgpu--egfx-registered nil
  "Non-nil once the `egfx-wgpu' provider has been registered with `egfx'.")

(defun egfx-wgpu--package-root ()
  "Return the root directory of `egfx-wgpu', or nil."
  (or (let ((lib (ignore-errors (locate-library "egfx-wgpu"))))
        (and lib (not (string-suffix-p ".eln" lib))
             (file-name-directory lib)))
      (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           (expand-file-name ".." (file-name-directory load-file-name)))))

(defun egfx-wgpu--discover-module-path ()
  "Locate the compiled `egfx-wgpu-native' dynamic module on disk, or nil."
  (egfx-native-find-module
   'egfx-wgpu egfx-wgpu--native-module-file (egfx-wgpu--package-root)))

(defun egfx-wgpu--load-module ()
  "Load `egfx-wgpu-native' once and register it with `egfx'.
Return loaded path (or t) on success, or nil on failure."
  (let ((res (egfx-load-native-module
              'egfx-wgpu
              :explicit-file egfx-wgpu--native-module-file
              :root-dir (egfx-wgpu--package-root)
              :check-fn (lambda () (fboundp 'egfx-wgpu--native-available-p))
              :register-fn #'egfx-wgpu--native-register-egfx)))
    (setq egfx-wgpu--loaded-module-file (and (plist-get res :ok) (plist-get res :path))
          egfx-wgpu--module-last-error (plist-get res :error)
          egfx-wgpu--egfx-registered (and (plist-get res :registered) t))
    (and (plist-get res :ok) (or (plist-get res :path) t))))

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
