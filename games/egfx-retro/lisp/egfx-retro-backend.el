;;; egfx-retro-backend.el --- Native Libretro module loader and egfx GPU bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal native bridge for `egfx-retro'.  Loads the `egfx-retro-native'
;; dynamic module once, registers its `"egfx-retro"' provider with `egfx' via
;; `(egfx-register-native-module ...)', encodes keymaps and stats, and mounts
;; raw-keyboard pixel-blitted GPU canvases.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function egfx-retro--native-version "egfx-retro-native" ())
(declare-function egfx-retro--native-available-p "egfx-retro-native" ())
(declare-function egfx-retro--native-register-egfx "egfx-retro-native" (abi-handle))

(define-error 'egfx-retro-error "EGFX Retro error")

(defconst egfx-retro--builtin-demo-core "__builtin_demo__"
  "Sentinel core path activating the built-in zero-ROM arcade demo.")

(defvar egfx-retro--native-module-file nil
  "Explicit path to the compiled `egfx-retro-native' dynamic module, or nil.")

(defvar egfx-retro--loaded-module-file nil
  "Loaded path of the `egfx-retro-native' dynamic module, or nil.")

(defvar egfx-retro--module-last-error nil
  "Last native module load error string, or nil.")

(defvar egfx-retro--egfx-registered nil
  "Non-nil once the `egfx-retro' provider has been registered with `egfx'.")

;; Libretro RETRO_DEVICE_ID_JOYPAD_* indices.
(defconst egfx-retro--joypad-ids
  '((b . 0) (y . 1) (select . 2) (start . 3)
    (up . 4) (down . 5) (left . 6) (right . 7)
    (a . 8) (x . 9) (l . 10) (r . 11)
    (l2 . 12) (r2 . 13) (l3 . 14) (r3 . 15))
  "Alist mapping logical joypad button symbols to Libretro button indices.")

(defun egfx-retro--module-extension ()
  "Return the platform shared-library extension for Libretro cores."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-retro--package-root ()
  "Return the root directory of `egfx-retro', or nil."
  (or (let ((lib (ignore-errors (locate-library "egfx-retro"))))
        (and lib (not (string-suffix-p ".eln" lib))
             (file-name-directory lib)))
      (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           (expand-file-name ".." (file-name-directory load-file-name)))))

(defun egfx-retro--discover-module-path ()
  "Locate the compiled `egfx-retro-native' dynamic module on disk, or nil."
  (egfx-native-find-module
   'egfx-retro egfx-retro--native-module-file (egfx-retro--package-root)))

(defun egfx-retro--load-module ()
  "Load `egfx-retro-native' once and register it with `egfx'.
Return loaded path (or t) on success, or nil on failure."
  (let ((res (egfx-load-native-module
              'egfx-retro
              :explicit-file egfx-retro--native-module-file
              :root-dir (egfx-retro--package-root)
              :check-fn (lambda () (fboundp 'egfx-retro--native-available-p))
              :register-fn #'egfx-retro--native-register-egfx)))
    (setq egfx-retro--loaded-module-file (and (plist-get res :ok) (plist-get res :path))
          egfx-retro--module-last-error (plist-get res :error)
          egfx-retro--egfx-registered (and (plist-get res :registered) t))
    (and (plist-get res :ok) (or (plist-get res :path) t))))

(defun egfx-retro--native-ready-p (&optional frame)
  "Return non-nil when `egfx' GPU and `egfx-retro-native' are ready on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx-available-p 'native-gpu f)
         (egfx-retro--load-module)
         egfx-retro--egfx-registered
         (fboundp 'egfx-retro--native-available-p)
         (egfx-retro--native-available-p)
         t)))

(defun egfx-retro--encode-keymap (alist)
  "Serialize keymap ALIST of `(KEY-SYM . BUTTON-SYM)' into C `hid:btn,...' form."
  (let ((pairs nil))
    (dolist (entry alist)
      (let* ((k (car entry))
             (b (cdr entry))
             (hid (cond
                   ((integerp k) k)
                   ((eq k 'enter) (egfx-hid-code 'return))
                   (t (egfx-hid-code k))))
             (btn (if (integerp b) b (cdr (assq b egfx-retro--joypad-ids)))))
        (when (and (integerp hid) (> hid 0) (< hid 256)
                   (integerp btn) (>= btn 0) (< btn 16))
          (push (format "%d:%d" hid btn) pairs))))
    (mapconcat #'identity (nreverse pairs) ",")))

(defun egfx-retro--parse-stats (raw)
  "Parse newline-delimited `key=val' stats string RAW into a plist."
  (let ((out nil))
    (when (stringp raw)
      (dolist (line (split-string raw "\n" t))
        (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" line)
          (let ((k (match-string 1 line))
                (v (match-string 2 line)))
            (pcase k
              ("fps"    (setq out (plist-put out :fps (string-to-number v))))
              ("speed"  (setq out (plist-put out :speed (string-to-number v))))
              ("paused" (setq out (plist-put out :paused (string= v "1"))))
              ("muted"  (setq out (plist-put out :muted (string= v "1"))))
              ("width"  (setq out (plist-put out :width (string-to-number v))))
              ("height" (setq out (plist-put out :height (string-to-number v))))
              ("shader" (setq out (plist-put out :shader (intern v))))
              ("core"   (setq out (plist-put out :core v)))
              ("game"   (setq out (plist-put out :game v))))))))
    out))

(defun egfx-retro--call (canvas method &rest args)
  "Invoke native provider METHOD with ARGS on live CANVAS."
  (unless (and canvas (egfx-live-p canvas))
    (signal 'egfx-retro-error '("No live egfx-retro surface")))
  (apply #'egfx-native-call canvas method args))

(defun egfx-retro--mount-canvas (window fit filter on-event)
  "Mount an `egfx-canvas' hosting `egfx-retro' inside WINDOW.
FIT is `contain', `integer', or `fill'; FILTER is `nearest' or `linear'.
ON-EVENT receives native stats and focus events."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (cond
                   (use-mock 'mock)
                   ((egfx-retro--native-ready-p (and (window-live-p window)
                                                     (window-frame window)))
                    'native-gpu)
                   (t nil))))
    (unless backend
      (signal 'egfx-retro-error
              (list (or egfx-retro--module-last-error
                        "Hardware GPU backend or egfx-retro-native module unavailable"))))
    (let ((cv (egfx-canvas
               :in window
               :backend backend
               :fallback (if use-mock '(mock) '(ascii))
               :background "#000000"
               :key-mode 'raw
               :fit fit
               :pixel-filter filter
               :native-renderer 'egfx-retro
               :multi-window 'active-only
               :on-click #'ignore
               :on-native-event on-event)))
      (unless (and cv (egfx-live-p cv)
                   (eq (plist-get (egfx-canvas-info cv) :backend) backend))
        (when (and cv (egfx-live-p cv))
          (egfx-close cv))
        (signal 'egfx-retro-error
                '("Failed to attach native GPU surface for egfx-retro")))
      cv)))

(provide 'egfx-retro-backend)
;;; egfx-retro-backend.el ends here
