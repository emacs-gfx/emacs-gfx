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

(defconst egfx-retro--native-abi-version "1"
  "Cache ABI directory version for prebuilt `egfx-retro-native' binaries.")

(defconst egfx-retro--builtin-demo-core "__builtin_demo__"
  "Sentinel core path activating the built-in zero-ROM arcade demo.")

(defvar egfx-retro--native-module-file nil
  "Explicit path to the compiled `egfx-retro-native' dynamic module, or nil.")

(defvar egfx-retro--loaded-module-file nil
  "Loaded path of the `egfx-retro-native' dynamic module, or nil.")

(defvar egfx-retro--module-failed nil
  "Cons `(FILE . MTIME)' recording a previously failed module load attempt.")

(defvar egfx-retro--module-last-error nil
  "Last native module load error string, or nil.")

(defvar egfx-retro--egfx-registered nil
  "Non-nil once the `egfx-retro' provider has been registered with `egfx'.")

;; Canonical USB HID Usage Page 0x07 scancode table matching `egfx_key_t'.
(defconst egfx-retro--hid-codes
  '((a . 4) (b . 5) (c . 6) (d . 7) (e . 8) (f . 9) (g . 10) (h . 11)
    (i . 12) (j . 13) (k . 14) (l . 15) (m . 16) (n . 17) (o . 18) (p . 19)
    (q . 20) (r . 21) (s . 22) (t . 23) (u . 24) (v . 25) (w . 26) (x . 27)
    (y . 28) (z . 29)
    (\1 . 30) (\2 . 31) (\3 . 32) (\4 . 33) (\5 . 34)
    (\6 . 35) (\7 . 36) (\8 . 37) (\9 . 38) (\0 . 39)
    (return . 40) (enter . 40) (escape . 41) (backspace . 42) (tab . 43) (space . 44)
    (minus . 45) (equal . 46) (lbracket . 47) (rbracket . 48) (backslash . 49)
    (semicolon . 51) (apostrophe . 52) (grave . 53)
    (comma . 54) (period . 55) (slash . 56)
    (f1 . 58) (f2 . 59) (f3 . 60) (f4 . 61) (f5 . 62) (f6 . 63)
    (f7 . 64) (f8 . 65) (f9 . 66) (f10 . 67) (f11 . 68) (f12 . 69)
    (insert . 73) (home . 74) (pageup . 75) (delete . 76)
    (end . 77) (pagedown . 78)
    (right . 79) (left . 80) (down . 81) (up . 82)
    (lctrl . 224) (lshift . 225) (lalt . 226) (lsuper . 227)
    (rctrl . 228) (rshift . 229) (ralt . 230) (rsuper . 231))
  "Alist mapping canonical key symbols to USB HID physical scancodes.")

;; Libretro RETRO_DEVICE_ID_JOYPAD_* indices.
(defconst egfx-retro--joypad-ids
  '((b . 0) (y . 1) (select . 2) (start . 3)
    (up . 4) (down . 5) (left . 6) (right . 7)
    (a . 8) (x . 9) (l . 10) (r . 11)
    (l2 . 12) (r2 . 13) (l3 . 14) (r3 . 15))
  "Alist mapping logical joypad button symbols to Libretro button indices.")

(defun egfx-retro--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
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

(defun egfx-retro--cache-module-paths ()
  "Return candidate user-cache paths for a prebuilt `egfx-retro-native' module."
  (let* ((xdg-base
          (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                (and xdg (not (string-empty-p xdg)) xdg))
              (expand-file-name "~/.cache")))
         (roots (delq nil
                      (list (expand-file-name "emacs-gfx/native" xdg-base)
                            (and (boundp 'etaf-install-native-directory)
                                 (symbol-value 'etaf-install-native-directory))
                            (expand-file-name "emacs-taf/native" xdg-base))))
         (fname (format "egfx-retro-native.%s" (egfx-retro--module-extension)))
         (rel (concat "egfx-retro/" egfx-retro--native-abi-version)))
    (mapcar (lambda (root)
              (expand-file-name fname (expand-file-name rel root)))
            (cl-remove-duplicates roots :test #'equal))))

(defun egfx-retro--discover-module-path ()
  "Locate the compiled `egfx-retro-native' dynamic module on disk, or nil."
  (let* ((root (egfx-retro--package-root))
         (ext (egfx-retro--module-extension))
         (candidates
          (append
           (delq nil
                 (list egfx-retro--native-module-file
                       (and root
                            (expand-file-name
                             (format "native/egfx-retro-native.%s" ext) root))))
           (egfx-retro--cache-module-paths))))
    (cl-find-if #'file-exists-p candidates)))

(defun egfx-retro--load-module ()
  "Load `egfx-retro-native' once and register it with `egfx'.
Return loaded path (or t) on success, or nil on failure."
  (let ((loaded
         (cond
          (egfx-retro--loaded-module-file egfx-retro--loaded-module-file)
          ((fboundp 'egfx-retro--native-available-p)
           (setq egfx-retro--module-last-error nil
                 egfx-retro--loaded-module-file
                 (or (egfx-retro--discover-module-path) t)))
          ((not (fboundp 'module-load))
           (setq egfx-retro--module-last-error "Emacs built without dynamic module support")
           nil)
          (t
           (let ((file (egfx-retro--discover-module-path)))
             (if (not file)
                 (progn
                   (setq egfx-retro--module-last-error
                         (format "egfx-retro-native.%s not found (build with make -C native)"
                                 (egfx-retro--module-extension)))
                   nil)
               (let* ((attrs (file-attributes file))
                      (mtime (and attrs (file-attribute-modification-time attrs))))
                 (unless (and (consp egfx-retro--module-failed)
                              (equal (car egfx-retro--module-failed) file)
                              (equal (cdr egfx-retro--module-failed) mtime))
                   (let ((load-err nil))
                     (if (condition-case err
                             (progn (module-load file) t)
                           (error
                            (setq load-err (error-message-string err))
                            nil))
                         (setq egfx-retro--module-failed nil
                               egfx-retro--module-last-error nil
                               egfx-retro--loaded-module-file file)
                       (setq egfx-retro--module-failed (cons file mtime)
                             egfx-retro--module-last-error
                             (format "Failed to load %s: %s" file (or load-err "unknown")))
                       nil))))))))))
    (when (and loaded (not egfx-retro--egfx-registered)
               (fboundp 'egfx-retro--native-register-egfx))
      (when (egfx-register-native-module #'egfx-retro--native-register-egfx)
        (setq egfx-retro--egfx-registered t)))
    loaded))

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
             (hid (if (integerp k) k (cdr (assq k egfx-retro--hid-codes))))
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
