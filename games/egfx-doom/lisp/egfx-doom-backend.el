;;; egfx-doom-backend.el --- Native module loader and egfx ABI bridge for egfx-doom -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Loads `egfx-doom-native' dynamic module, registers the `"egfx-doom"`
;; provider with `egfx''s C ABI v3, and provides typed `egfx-call' helpers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(define-error 'egfx-doom-error "EGFX Doom error")

(defvar egfx-doom--package-root
  (let* ((file (or load-file-name buffer-file-name
                   (locate-library "egfx-doom")))
         (dir (and file (file-name-directory file))))
    (if (and dir (string= (file-name-nondirectory (directory-file-name dir)) "lisp"))
        (file-name-directory (directory-file-name dir))
      dir))
  "Root directory of the `egfx-doom' package.")

(defvar egfx-doom--module-loaded nil)
(defvar egfx-doom--module-last-error nil)
(defvar egfx-doom--egfx-registered nil)

(declare-function egfx-doom--native-available-p "egfx-doom-native")
(declare-function egfx-doom--native-version "egfx-doom-native")
(declare-function egfx-doom--native-register-egfx "egfx-doom-native" (host-ptr))

(defun egfx-doom--module-path ()
  "Locate compiled `egfx-doom-native' shared module on disk, or return nil."
  (egfx-native-find-module 'egfx-doom nil egfx-doom--package-root))

(defun egfx-doom--load-module ()
  "Load `egfx-doom-native' and register its `egfx-doom' provider with `egfx'."
  (let ((res (egfx-load-native-module
              'egfx-doom
              :root-dir egfx-doom--package-root
              :check-fn (lambda () (or (featurep 'egfx-doom-native)
                                       (fboundp 'egfx-doom--native-available-p)))
              :register-fn #'egfx-doom--native-register-egfx)))
    (setq egfx-doom--module-loaded (and (plist-get res :ok) t)
          egfx-doom--module-last-error (plist-get res :error)
          egfx-doom--egfx-registered (and (plist-get res :registered) t))
    (and (plist-get res :ok) (or (plist-get res :path) t))))

(defun egfx-doom--call (canvas method &rest args)
  "Invoke METHOD with ARGS on `egfx-doom' CANVAS."
  (if (eq (plist-get (egfx-canvas-info canvas) :backend) 'mock)
      (pcase method
        ('stats "fps=35.0\npaused=0\nmuted=0\nwidth=640\nheight=400\ntitle=Freedoom\nwad=mock.wad\n")
        ('set-mute (and (car args) t))
        ('set-volume (float (or (car args) 0.8)))
        ('set-mouse-sens (float (or (car args) 3.5)))
        (_ t))
    (apply #'egfx-native-call canvas method args)))

(defun egfx-doom--parse-stats (text)
  "Parse newline-delimited key=value TEXT returned by `egfx-doom' stats."
  (let ((plist nil))
    (dolist (line (split-string (or text "") "\n" t))
      (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" line)
        (let ((k (intern (concat ":" (match-string 1 line))))
              (v (match-string 2 line)))
          (setq plist
                (plist-put plist k
                           (cond
                            ((memq k '(:fps)) (string-to-number v))
                            ((memq k '(:width :height)) (string-to-number v))
                            ((memq k '(:paused :muted)) (not (string= v "0")))
                            (t v)))))))
    plist))

(defun egfx-doom--encode-pwad-args (pwads)
  "Encode PWADS (string or list of strings) into native `init_args' format.
Returns nil when PWADS is empty, \"pwad=<path>\" for a single PWAD, or
\"pwads=<p1>;<p2>\" for multiple PWADs."
  (let* ((raw (cond
               ((null pwads) nil)
               ((stringp pwads) (list pwads))
               ((listp pwads) pwads)
               (t nil)))
         (clean (cl-loop for p in raw
                         when (and (stringp p) (not (string-empty-p (string-trim p))))
                         collect (expand-file-name (string-trim p)))))
    (cond
     ((null clean) nil)
     ((= (length clean) 1) (concat "pwad=" (car clean)))
     (t (concat "pwads=" (mapconcat #'identity clean ";"))))))

(defun egfx-doom--mount-canvas (window fit filter pointer-lock on-event &optional native-args)
  "Mount an `egfx-doom' canvas into WINDOW.
Uses aspect policy FIT, pixel sampling FILTER, POINTER-LOCK flag, event
callback ON-EVENT, and optional provider NATIVE-ARGS (e.g. PWAD specs)."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (if use-mock 'mock 'native-gpu)))
    (unless use-mock
      (unless (egfx-doom--load-module)
        (signal 'egfx-doom-error
                (list (or egfx-doom--module-last-error
                          "egfx-doom native module unavailable"))))
      (unless egfx-doom--egfx-registered
        (signal 'egfx-doom-error
                '("Failed to register `egfx-doom' provider with `egfx' GPU host"))))
    (let ((cv (egfx-canvas
               :in window
               :backend backend
               :fallback (if use-mock '(mock) '(ascii))
               :background "#08080a"
               :key-mode 'raw
               :pointer-lock (and pointer-lock t)
               :fit fit
               :pixel-filter filter
               :native-renderer 'egfx-doom
               :native-args native-args
               :multi-window 'active-only
               :on-native-event on-event)))
      (unless (and cv (egfx-live-p cv)
                   (eq (plist-get (egfx-canvas-info cv) :backend) backend))
        (when (and cv (egfx-live-p cv))
          (egfx-close cv))
        (signal 'egfx-doom-error
                '("Failed to attach native GPU surface for egfx-doom")))
      cv)))

(provide 'egfx-doom-backend)
;;; egfx-doom-backend.el ends here
