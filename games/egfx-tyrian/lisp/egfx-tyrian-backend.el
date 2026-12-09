;;; egfx-tyrian-backend.el --- Native module loader and egfx ABI bridge for egfx-tyrian -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Loads `egfx-tyrian-native' dynamic module, registers the `"egfx-tyrian"`
;; provider with `egfx''s C ABI v3, and provides typed `egfx-native-call'
;; helpers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(define-error 'egfx-tyrian-error "EGFX Tyrian error")

(defvar egfx-tyrian--package-root
  (let* ((file (or load-file-name buffer-file-name
                   (locate-library "egfx-tyrian")))
         (dir (and file (file-name-directory file))))
    (if (and dir (string= (file-name-nondirectory (directory-file-name dir)) "lisp"))
        (file-name-directory (directory-file-name dir))
      dir))
  "Root directory of the `egfx-tyrian' package.")

(defvar egfx-tyrian--module-loaded nil)
(defvar egfx-tyrian--module-last-error nil)
(defvar egfx-tyrian--egfx-registered nil)

(declare-function egfx-tyrian--native-available-p "egfx-tyrian-native")
(declare-function egfx-tyrian--native-version "egfx-tyrian-native")
(declare-function egfx-tyrian--native-register-egfx "egfx-tyrian-native" (host-ptr))

(defun egfx-tyrian--module-path ()
  "Locate compiled `egfx-tyrian-native' shared module on disk, or return nil."
  (egfx-native-find-module 'egfx-tyrian nil egfx-tyrian--package-root))

(defun egfx-tyrian--load-module ()
  "Load `egfx-tyrian-native' and register its `egfx-tyrian' provider with `egfx'."
  (let ((res (egfx-load-native-module
              'egfx-tyrian
              :root-dir egfx-tyrian--package-root
              :check-fn (lambda () (or (featurep 'egfx-tyrian-native)
                                       (fboundp 'egfx-tyrian--native-available-p)))
              :register-fn #'egfx-tyrian--native-register-egfx)))
    (setq egfx-tyrian--module-loaded (and (plist-get res :ok) t)
          egfx-tyrian--module-last-error (plist-get res :error)
          egfx-tyrian--egfx-registered (and (plist-get res :registered) t))
    (and (plist-get res :ok) (or (plist-get res :path) t))))

(defun egfx-tyrian--call (canvas method &rest args)
  "Invoke METHOD with ARGS on `egfx-tyrian' CANVAS."
  (if (eq (plist-get (egfx-canvas-info canvas) :backend) 'mock)
      (pcase method
        ('stats "fps=70.0\npaused=0\nmuted=0\naudio_ready=1\nwidth=320\nheight=200\ndata_dir=mock\n")
        ('set-mute (and (car args) t))
        ('set-volume (float (or (car args) 0.8)))
        (_ t))
    (apply #'egfx-native-call canvas method args)))

(defun egfx-tyrian--parse-stats (text)
  "Parse newline-delimited key=value TEXT returned by `egfx-tyrian' stats."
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
                            ((memq k '(:paused :muted :audio_ready)) (not (string= v "0")))
                            (t v)))))))
    plist))

(defun egfx-tyrian--mount-canvas (window fit filter on-event)
  "Mount an `egfx-tyrian' canvas into WINDOW.
Uses aspect policy FIT, pixel sampling FILTER, and event callback ON-EVENT."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (if use-mock 'mock 'native-gpu)))
    (unless use-mock
      (unless (egfx-tyrian--load-module)
        (signal 'egfx-tyrian-error
                (list (or egfx-tyrian--module-last-error
                          "egfx-tyrian native module unavailable"))))
      (unless egfx-tyrian--egfx-registered
        (signal 'egfx-tyrian-error
                '("Failed to register `egfx-tyrian' provider with `egfx' GPU host"))))
    (let ((cv (egfx-canvas
               :in window
               :backend backend
               :fallback (if use-mock '(mock) '(ascii))
               :background "#05070d"
               :key-mode 'raw
               :on-click #'ignore
               :on-hover #'ignore
               :fit fit
               :pixel-filter filter
               :native-renderer 'egfx-tyrian
               :multi-window 'active-only
               :on-native-event on-event)))
      (unless (and cv (egfx-live-p cv)
                   (eq (plist-get (egfx-canvas-info cv) :backend) backend))
        (when (and cv (egfx-live-p cv))
          (egfx-close cv))
        (signal 'egfx-tyrian-error
                '("Failed to attach native GPU surface for egfx-tyrian")))
      cv)))

(provide 'egfx-tyrian-backend)
;;; egfx-tyrian-backend.el ends here
