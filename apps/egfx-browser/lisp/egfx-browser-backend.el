;;; egfx-browser-backend.el --- Native WebView module loader and egfx container bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal native bridge for `egfx-browser'.  Loads the optional
;; `egfx-browser-webview' dynamic module once, registers its GPU-less
;; `"egfx-webview"' native container provider with `egfx', probes native
;; capabilities, encodes structured initialization arguments, and provides thin
;; Elisp wrappers around `egfx-native-call'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function egfx-browser--native-available-p "egfx-browser-webview" ())
(declare-function egfx-browser--native-engine "egfx-browser-webview" ())
(declare-function egfx-browser--native-capabilities "egfx-browser-webview" ())
(declare-function egfx-browser--native-register-egfx "egfx-browser-webview" (abi-handle))

(defvar egfx-browser--native-module-file nil
  "Explicit path to the compiled `egfx-browser-webview' dynamic module, or nil.")

(defvar egfx-browser--loaded-module-file nil
  "Loaded path of the `egfx-browser-webview' dynamic module, or nil.")

(defvar egfx-browser--module-failed nil
  "Cons `(FILE . MTIME)' recording a previously failed module load attempt.")

(defvar egfx-browser--egfx-registered nil
  "Non-nil once the `egfx-webview' provider has been registered with `egfx'.")

(defconst egfx-browser--native-abi-version "2"
  "Cache ABI directory version for prebuilt `egfx-browser-webview' binaries.")

(defun egfx-browser--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-browser--cache-module-paths ()
  "Return candidate user-cache paths for a prebuilt `egfx-browser-webview' module."
  (let* ((xdg-base
          (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                (and xdg (not (string-empty-p xdg)) xdg))
              (expand-file-name "~/.cache")))
         (roots (delq nil
                      (list (expand-file-name "emacs-gfx/native" xdg-base)
                            (and (boundp 'etaf-install-native-directory)
                                 (symbol-value 'etaf-install-native-directory))
                            (expand-file-name "emacs-taf/native" xdg-base))))
         (fname (format "egfx-browser-webview.%s" (egfx-browser--module-extension)))
         (rel (concat "egfx-browser/" egfx-browser--native-abi-version)))
    (mapcar (lambda (root)
              (expand-file-name fname (expand-file-name rel root)))
            (cl-remove-duplicates roots :test #'equal))))

(defun egfx-browser--package-root ()
  "Return the root directory of `egfx-browser', or nil."
  (or (let ((lib (ignore-errors (locate-library "egfx-browser"))))
        (and lib (not (string-suffix-p ".eln" lib))
             (file-name-directory lib)))
      (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           (expand-file-name ".." (file-name-directory load-file-name)))))

(defun egfx-browser--discover-module-path ()
  "Locate the compiled `egfx-browser-webview' dynamic module on disk, or nil."
  (let* ((root (egfx-browser--package-root))
         (ext (egfx-browser--module-extension))
         (candidates
          (append
           (delq nil
                 (list egfx-browser--native-module-file
                       (and root
                            (expand-file-name
                             (format "native/egfx-browser-webview.%s" ext) root))))
           (egfx-browser--cache-module-paths))))
    (cl-find-if #'file-exists-p candidates)))

(defun egfx-browser--load-module ()
  "Load `egfx-browser-webview' once and register it with `egfx'.
Return the loaded module path (or t) on success, or nil on failure."
  (let ((loaded
         (cond
          (egfx-browser--loaded-module-file egfx-browser--loaded-module-file)
          ((fboundp 'egfx-browser--native-available-p)
           (setq egfx-browser--loaded-module-file
                 (or (egfx-browser--discover-module-path) t)))
          (t
           (when-let* ((file (egfx-browser--discover-module-path))
                       (attrs (file-attributes file))
                       (mtime (file-attribute-modification-time attrs))
                       ((fboundp 'module-load))
                       ((not (and (consp egfx-browser--module-failed)
                                  (equal (car egfx-browser--module-failed) file)
                                  (equal (cdr egfx-browser--module-failed) mtime)))))
             (if (condition-case nil
                     (progn (module-load file) t)
                   (error nil))
                 (setq egfx-browser--module-failed nil
                       egfx-browser--loaded-module-file file)
               (setq egfx-browser--module-failed (cons file mtime))
               nil))))))
    (when (and loaded (not egfx-browser--egfx-registered)
               (fboundp 'egfx-browser--native-register-egfx))
      (when (egfx-register-native-module #'egfx-browser--native-register-egfx)
        (setq egfx-browser--egfx-registered t)))
    loaded))

(defun egfx-browser--engine-symbol ()
  "Return the active native WebView engine symbol, or `unavailable'."
  (if (and (egfx-browser--load-module)
           (fboundp 'egfx-browser--native-engine))
      (egfx-browser--native-engine)
    'unavailable))

(defun egfx-browser--parse-capabilities (raw)
  "Parse comma-separated capability string RAW into a list of symbols."
  (if (and (stringp raw) (not (string-empty-p raw)))
      (mapcar #'intern
              (cl-remove-if #'string-empty-p
                            (mapcar #'string-trim (split-string raw ","))))
    nil))

(defun egfx-browser--native-capabilities-list ()
  "Return the list of capability symbols advertised by the native module."
  (if (and (egfx-browser--load-module)
           (fboundp 'egfx-browser--native-capabilities))
      (egfx-browser--parse-capabilities (egfx-browser--native-capabilities))
    nil))

(defun egfx-browser--module-ready-p ()
  "Return non-nil when `egfx-browser-webview' is loaded and registered."
  (and (egfx-browser--load-module)
       egfx-browser--egfx-registered
       (fboundp 'egfx-browser--native-available-p)
       (egfx-browser--native-available-p)
       t))

(defun egfx-browser--native-ready-p (&optional frame)
  "Return non-nil when `egfx' containers and WebView are usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx-available-p 'native-container f)
         (egfx-browser--module-ready-p)
         t)))

(defun egfx-browser--call (canvas method &rest args)
  "Invoke native WebView METHOD with ARGS on live CANVAS safely."
  (when (and canvas (egfx-live-p canvas))
    (apply #'egfx-native-call canvas method args)))

(defun egfx-browser--encode-init-args (profile-dir download-dir file-chooser-style
                                                   &optional ephemeral user-agent proxy)
  "Encode structured `init_args' for the native `egfx-webview' provider."
  (let ((lines nil))
    (when (and (not ephemeral) (stringp profile-dir) (not (string-empty-p profile-dir)))
      (push (concat "profile=" (expand-file-name profile-dir)) lines))
    (when (and (stringp download-dir) (not (string-empty-p download-dir)))
      (push (concat "download_dir=" (expand-file-name download-dir)) lines))
    (when (eq file-chooser-style 'emacs)
      (push "file_chooser=emacs" lines))
    (when ephemeral
      (push "ephemeral=1" lines))
    (when (and (stringp user-agent) (not (string-empty-p user-agent)))
      (push (concat "user_agent=" (replace-regexp-in-string "[\r\n]+" " " user-agent)) lines))
    (when (and (stringp proxy) (not (string-empty-p proxy)))
      (push (concat "proxy=" (replace-regexp-in-string "[\r\n]+" "" proxy)) lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun egfx-browser--mount-canvas (window profile-dir on-event
                                          &optional download-dir file-chooser-style
                                          ephemeral user-agent proxy)
  "Mount an `egfx-canvas' hosting `egfx-webview' in WINDOW.
PROFILE-DIR selects persistent cookie/storage location, DOWNLOAD-DIR sets the
default download destination, FILE-CHOOSER-STYLE selects `native' or `emacs'
upload dialogs, EPHEMERAL enables incognito/non-persistent storage, USER-AGENT
overrides the engine User-Agent, PROXY configures a per-view proxy, and
ON-EVENT receives custom native WebView events.
Returns the created `egfx-canvas', or nil when no native or mock backend is
available."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (cond
                   (use-mock 'mock)
                   ((egfx-browser--native-ready-p (and (window-live-p window)
                                                       (window-frame window)))
                    'native-container)
                   (t nil))))
    (when backend
      (unless (or use-mock ephemeral (null profile-dir) (string-empty-p profile-dir))
        (ignore-errors (make-directory profile-dir t)))
      (unless (or use-mock (null download-dir) (string-empty-p download-dir))
        (ignore-errors (make-directory download-dir t)))
      (let* ((init-args (egfx-browser--encode-init-args
                         profile-dir download-dir file-chooser-style
                         ephemeral user-agent proxy))
             (cv (egfx-canvas
                  :in window
                  :backend backend
                  :fallback (if use-mock '(mock) '(ascii))
                  :native-renderer 'egfx-webview
                  :native-args init-args
                  :multi-window 'active-only
                  :on-native-event on-event)))
        (if (and cv (egfx-live-p cv)
                 (eq (plist-get (egfx-canvas-info cv) :backend) backend))
            cv
          (when (and cv (egfx-live-p cv))
            (egfx-close cv))
          nil)))))

(provide 'egfx-browser-backend)
;;; egfx-browser-backend.el ends here
