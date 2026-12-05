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

(defun egfx-doom--module-extension ()
  "Return native shared-library extension for this OS."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-doom--module-path ()
  "Return expected path to `egfx-doom-native' shared module."
  (when egfx-doom--package-root
    (expand-file-name
     (format "native/egfx-doom-native.%s" (egfx-doom--module-extension))
     egfx-doom--package-root)))

(defun egfx-doom--load-module ()
  "Load `egfx-doom-native' and register its `egfx-doom' provider with `egfx'."
  (cond
   ((and egfx-doom--module-loaded (featurep 'egfx-doom-native))
    (egfx-doom--ensure-registered)
    (or (egfx-doom--module-path) t))
   ((not (and (boundp 'module-file-suffix) module-file-suffix))
    (setq egfx-doom--module-last-error "Emacs built without dynamic module support")
    nil)
   (t
    (let ((path (egfx-doom--module-path)))
      (if (and path (file-exists-p path))
          (condition-case err
              (progn
                (module-load path)
                (setq egfx-doom--module-loaded t
                      egfx-doom--module-last-error nil)
                (egfx-doom--ensure-registered)
                path)
            (error
             (setq egfx-doom--module-last-error (error-message-string err))
             nil))
        (setq egfx-doom--module-last-error
              (format "Native module not built yet (run `make -C games/egfx-doom native'): %s"
                      (or path "<unknown>")))
        nil)))))

(defun egfx-doom--ensure-registered ()
  "Register `egfx-doom' provider with `egfx' if both native modules are loaded."
  (when (and (not egfx-doom--egfx-registered)
             (fboundp 'egfx-doom--native-register-egfx))
    (when (egfx-register-native-module #'egfx-doom--native-register-egfx)
      (setq egfx-doom--egfx-registered t))))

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

(defun egfx-doom--mount-canvas (window fit filter pointer-lock on-event)
  "Mount an `egfx-doom' canvas into WINDOW.
Uses aspect policy FIT, pixel sampling FILTER, POINTER-LOCK flag, and
event callback ON-EVENT."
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
