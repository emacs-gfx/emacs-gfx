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
(require 'json)
(require 'subr-x)
(require 'egfx)

(declare-function egfx-browser--native-available-p "egfx-browser-webview" ())
(declare-function egfx-browser--native-engine "egfx-browser-webview" ())
(declare-function egfx-browser--native-capabilities "egfx-browser-webview" ())
(declare-function egfx-browser--native-register-egfx "egfx-browser-webview" (abi-handle))
(declare-function egfx-browser--native-delete-profile-store "egfx-browser-webview" (profile-dir))
(declare-function egfx-browser--native-sync-host-selection "egfx-browser-webview" (selection text))
(declare-function egfx-browser--shell-webview-target "egfx-browser-shell" (buffer window))
(declare-function egfx-browser--canvas-bg-color "egfx-browser-tabs"
                  (&optional color-scheme url frame))

(defvar egfx-browser--native-module-file nil
  "Explicit path to the compiled `egfx-browser-webview' dynamic module, or nil.")

(defvar egfx-browser--loaded-module-file nil
  "Loaded path of the `egfx-browser-webview' dynamic module, or nil.")

(defvar egfx-browser--module-last-error nil
  "Last native module load error string, or nil.")

(defvar egfx-browser--egfx-registered nil
  "Non-nil once the `egfx-webview' provider has been registered with `egfx'.")

(defvar egfx-browser--last-mount-error nil
  "Human-readable reason for the most recent WebView mount failure, or nil.")

(defvar egfx-browser--module-missing-methods nil
  "Native `egfx-webview' methods reported unsupported by the loaded binary.")

(defvar egfx-browser--module-outdated-warned nil
  "Non-nil once an outdated native module warning has been shown this session.")

(defun egfx-browser--package-root-candidates ()
  "Return ordered candidate root directories for `egfx-browser'.
Follows symlinks (e.g. `straight/build/<pkg>/egfx-browser.el' ->
`straight/repos/<pkg>/') and checks sibling `straight/repos/' so bundled
non-Elisp assets such as `assets/darkreader.js' and `native/manifest.json'
are discovered under symlink-farm and copy-mode package managers alike."
  (let ((cands nil))
    (cl-flet ((add (dir)
                (when (and (stringp dir) (not (string-empty-p dir)))
                  (let ((d (file-name-as-directory (expand-file-name dir))))
                    (unless (member d cands)
                      (push d cands))
                    ;; Handle straight.el copy mode (Windows without symlinks)
                    (when (string-match "\\`\\(.*/straight/\\)build/\\([^/]+\\)/\\'" d)
                      (let ((repo (file-name-as-directory
                                   (concat (match-string 1 d) "repos/" (match-string 2 d)))))
                        (unless (member repo cands)
                          (push repo cands))))))))
      (when-let* ((lib (ignore-errors (locate-library "egfx-browser")))
                  ((not (string-suffix-p ".eln" lib))))
        (let ((dir (file-name-directory lib)))
          (add dir)
          (let ((el-next (expand-file-name "egfx-browser.el" dir)))
            (when (file-exists-p el-next)
              (add (file-name-directory (file-truename el-next)))))
          (add (file-name-directory (file-truename lib)))))
      (when-let* ((src (ignore-errors (locate-library "egfx-browser.el")))
                  ((not (string-suffix-p ".eln" src))))
        (add (file-name-directory src))
        (add (file-name-directory (file-truename src))))
      (when (and load-file-name (not (string-suffix-p ".eln" load-file-name)))
        (let ((parent (expand-file-name ".." (file-name-directory load-file-name))))
          (add parent)
          (add (file-truename parent)))))
    (nreverse cands)))

(defvar egfx-browser--package-root-cache nil
  "Cached `(LOCATE-FN LOAD-PATH LOAD-FILE-NAME DIR)' for package root lookup.")

(defun egfx-browser--package-root ()
  "Return the root directory of `egfx-browser', or nil.
Prefers a candidate directory containing `assets/darkreader.js' or
`native/manifest.json' so package managers like `straight.el' that only
link `.el'/`.elc' files into a build directory still resolve bundled assets."
  (let ((loc-fn (symbol-function 'locate-library)))
    (if (and (consp egfx-browser--package-root-cache)
             (eq (nth 0 egfx-browser--package-root-cache) loc-fn)
             (equal (nth 1 egfx-browser--package-root-cache) load-path)
             (equal (nth 2 egfx-browser--package-root-cache) load-file-name)
             (stringp (nth 3 egfx-browser--package-root-cache)))
        (nth 3 egfx-browser--package-root-cache)
      (let* ((cands (egfx-browser--package-root-candidates))
             (dir (or (cl-find-if (lambda (d)
                                    (or (file-readable-p (expand-file-name "assets/darkreader.js" d))
                                        (file-readable-p (expand-file-name "native/manifest.json" d))))
                                  cands)
                      (cl-find-if #'file-directory-p cands)
                      (car cands))))
        (when (stringp dir)
          (setq egfx-browser--package-root-cache
                (list loc-fn (copy-sequence load-path) load-file-name dir)))
        dir))))

(defun egfx-browser--discover-module-path ()
  "Locate the compiled `egfx-browser-webview' dynamic module on disk, or nil."
  (egfx-native-find-module
   'egfx-browser egfx-browser--native-module-file (egfx-browser--package-root)))

(defun egfx-browser--load-module ()
  "Load `egfx-browser-webview' once and register it with `egfx'.
Return the loaded module path (or t) on success, or nil on failure."
  (if (and egfx-browser--loaded-module-file
           egfx-browser--egfx-registered
           (fboundp 'egfx-browser--native-available-p)
           (or (null egfx-browser--native-module-file)
               (equal egfx-browser--native-module-file egfx-browser--loaded-module-file)))
      egfx-browser--loaded-module-file
    (let ((res (egfx-load-native-module
                'egfx-browser
                :explicit-file egfx-browser--native-module-file
                :root-dir (egfx-browser--package-root)
                :check-fn (lambda () (fboundp 'egfx-browser--native-available-p))
                :register-fn #'egfx-browser--native-register-egfx)))
      (setq egfx-browser--loaded-module-file (and (plist-get res :ok) (plist-get res :path))
            egfx-browser--module-last-error (plist-get res :error)
            egfx-browser--egfx-registered (and (plist-get res :registered) t))
      (when (plist-get res :ok)
        (egfx-browser--install-host-selection-bridge))
      (and (plist-get res :ok) (or (plist-get res :path) t)))))

(defvar egfx-browser--host-selection-bridge-installed nil
  "Non-nil once the Linux GTK3 in-process selection bridge is installed.")

(defun egfx-browser--selection-data-to-string (selection data)
  "Normalize Emacs SELECTION DATA into a plain UTF-8 string, or nil.
Strips text properties from strings, resolves live marker pairs and
overlays, and falls back to `gui-get-selection' when Emacs currently owns
SELECTION."
  (cond
   ((null data) nil)
   ((stringp data) (substring-no-properties data))
   ((and (consp data)
         (markerp (car data))
         (markerp (cdr data))
         (marker-buffer (car data))
         (buffer-live-p (marker-buffer (car data)))
         (eq (marker-buffer (car data)) (marker-buffer (cdr data))))
    (with-current-buffer (marker-buffer (car data))
      (buffer-substring-no-properties
       (min (marker-position (car data)) (marker-position (cdr data)))
       (max (marker-position (car data)) (marker-position (cdr data))))))
   ((and (overlayp data)
         (overlay-buffer data)
         (buffer-live-p (overlay-buffer data)))
    (with-current-buffer (overlay-buffer data)
      (buffer-substring-no-properties (overlay-start data) (overlay-end data))))
   ((and (fboundp 'gui-backend-selection-owner-p)
         (ignore-errors (gui-backend-selection-owner-p selection)))
    (let ((val (ignore-errors (gui-get-selection selection 'UTF8_STRING))))
      (and (stringp val) (substring-no-properties val))))
   (t nil)))

(defun egfx-browser--sync-host-selection (selection data)
  "Mirror Emacs SELECTION DATA into the Linux GTK3 native selection bridge."
  (when (and (memq selection '(CLIPBOARD PRIMARY))
             (fboundp 'egfx-browser--native-sync-host-selection))
    (let ((text (egfx-browser--selection-data-to-string selection data)))
      (ignore-errors
        (egfx-browser--native-sync-host-selection (symbol-name selection) text)))))

(defun egfx-browser--on-host-selection-set (type data &rest _)
  "After-advice for `gui-backend-set-selection' mirroring TYPE and DATA."
  (when (and (not noninteractive) (display-graphic-p))
    (let ((sel (cond ((null type) 'PRIMARY)
                     ((stringp type) (intern type))
                     (t type))))
      (egfx-browser--sync-host-selection sel data))))

(defun egfx-browser--on-host-selection-lost (selection &rest _)
  "Clear cached native selection slot when Emacs loses SELECTION ownership."
  (when (and (memq selection '(CLIPBOARD PRIMARY))
             (fboundp 'egfx-browser--native-sync-host-selection))
    (ignore-errors
      (egfx-browser--native-sync-host-selection (symbol-name selection) nil))))

(defun egfx-browser--sync-existing-host-selections ()
  "Sync any `CLIPBOARD' or `PRIMARY' selection already owned by Emacs."
  (when (and (not noninteractive)
             (display-graphic-p)
             (fboundp 'egfx-browser--native-sync-host-selection)
             (fboundp 'gui-backend-selection-owner-p))
    (dolist (sel '(CLIPBOARD PRIMARY))
      (when (ignore-errors (gui-backend-selection-owner-p sel))
        (let ((val (or (ignore-errors (gui-get-selection sel 'UTF8_STRING))
                       (ignore-errors (gui-get-selection sel 'STRING)))))
          (when (stringp val)
            (egfx-browser--sync-host-selection sel val)))))))

(defun egfx-browser--install-host-selection-bridge ()
  "Install Linux GTK3 in-process selection synchronization hooks once."
  (when (and (memq system-type '(gnu/linux berkeley-unix))
             (not noninteractive)
             (display-graphic-p)
             (fboundp 'egfx-browser--native-sync-host-selection))
    (unless egfx-browser--host-selection-bridge-installed
      (setq egfx-browser--host-selection-bridge-installed t)
      (when (fboundp 'gui-backend-set-selection)
        (advice-add 'gui-backend-set-selection :after
                    #'egfx-browser--on-host-selection-set))
      (add-hook 'pgtk-lost-selection-functions
                #'egfx-browser--on-host-selection-lost)
      (add-hook 'x-lost-selection-functions
                #'egfx-browser--on-host-selection-lost))
    (egfx-browser--sync-existing-host-selections)))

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

(defun egfx-browser--module-outdated-p ()
  "Return non-nil when a loaded native WebView binary lacks current APIs.
Detects legacy prebuilt binaries lacking `egfx-browser--native-capabilities'
or missing newer provider methods; replace via `C-u M-x egfx-install-native'."
  (and (egfx-browser--load-module)
       (fboundp 'egfx-browser--native-available-p)
       (or (not (fboundp 'egfx-browser--native-capabilities))
           egfx-browser--module-missing-methods)
       t))

(defun egfx-browser--linux-toolkit-hint (&optional features)
  "Return a Linux GTK3 toolkit diagnostic hint string when incompatible, or nil.
Optional FEATURES overrides `system-configuration-features' for testing."
  (when (memq system-type '(gnu/linux berkeley-unix))
    (let ((feat (or features
                    (and (boundp 'system-configuration-features)
                         (stringp system-configuration-features)
                         system-configuration-features)
                    "")))
      (cond
       ((string-match-p "\\<LUCID\\>" feat)
        "Emacs built with Lucid toolkit; Linux native WebView requires GTK3 (--with-x-toolkit=gtk3, without --with-x-toolkit=lucid)")
       ((string-match-p "\\<MOTIF\\>" feat)
        "Emacs built with Motif toolkit; Linux native WebView requires GTK3 (--with-x-toolkit=gtk3)")
       ((and (not (string-empty-p feat))
             (not (string-match-p "\\<\\(GTK3\\|PGTK\\)\\>" feat)))
        "Emacs built without GTK3 toolkit; Linux native WebView requires GTK3 (--with-x-toolkit=gtk3)")
       (t nil)))))

(defun egfx-browser--module-ready-p ()
  "Return non-nil when `egfx-browser-webview' is loaded and registered."
  (and (egfx-browser--load-module)
       egfx-browser--egfx-registered
       (fboundp 'egfx-browser--native-available-p)
       (egfx-browser--native-available-p)
       t))

(defun egfx-browser--delete-profile-store (profile-dir)
  "Delete the OS-level persistent WebView data store for PROFILE-DIR.
Returns non-nil when removed or cleaned, nil when unavailable."
  (when (and (stringp profile-dir) (not (string-empty-p profile-dir))
             (not noninteractive)
             (display-graphic-p))
    (ignore-errors (egfx-browser--load-module))
    (when (fboundp 'egfx-browser--native-delete-profile-store)
      (ignore-errors
        (egfx-browser--native-delete-profile-store
         (directory-file-name (expand-file-name profile-dir)))))))

(defun egfx-browser--native-ready-p (&optional frame)
  "Return non-nil when `egfx' containers and WebView are usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx-available-p 'native-container f)
         (egfx-browser--module-ready-p)
         t)))

(defun egfx-browser--call (canvas method &rest args)
  "Invoke native WebView METHOD with ARGS on live CANVAS safely.
When an older loaded native binary does not recognize METHOD, record it,
display a one-time update hint, and return nil instead of signaling."
  (when (and canvas (egfx-live-p canvas)
             (not (member method egfx-browser--module-missing-methods)))
    (condition-case err
        (apply #'egfx-native-call canvas method args)
      (egfx-error
       (let ((detail (if (stringp (cadr err))
                         (cadr err)
                       (error-message-string err))))
         (if (string-match-p "Unknown egfx-webview method:" detail)
             (progn
               (cl-pushnew method egfx-browser--module-missing-methods :test #'equal)
               (unless egfx-browser--module-outdated-warned
                 (setq egfx-browser--module-outdated-warned t)
                 (message "egfx-browser: loaded native module is outdated (missing `%s'); run C-u M-x egfx-install-native and restart Emacs"
                          method))
               nil)
           (signal (car err) (cdr err))))))))

(defun egfx-browser--encode-init-args (profile-dir download-dir file-chooser-style
                                                   &optional ephemeral user-agent proxy
                                                   color-scheme color-scheme-default
                                                   color-scheme-overrides bg-color)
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
    (when (and (stringp color-scheme) (not (string-empty-p color-scheme)))
      (push (concat "color_scheme=" (replace-regexp-in-string "[\r\n]+" "" color-scheme)) lines))
    (when (and (stringp color-scheme-default) (not (string-empty-p color-scheme-default)))
      (push (concat "color_scheme_default="
                    (replace-regexp-in-string "[\r\n]+" "" color-scheme-default))
            lines))
    (when (and (stringp color-scheme-overrides) (not (string-empty-p color-scheme-overrides)))
      (push (concat "color_scheme_overrides="
                    (replace-regexp-in-string "[\r\n]+" "," color-scheme-overrides))
            lines))
    (when (and (stringp bg-color)
               (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" bg-color))
      (push (concat "bg_color=" (downcase bg-color)) lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun egfx-browser--mount-canvas (window profile-dir on-event
                                          &optional download-dir file-chooser-style
                                          ephemeral user-agent proxy color-scheme
                                          color-scheme-default color-scheme-overrides
                                          bg-color in-target-override z-index)
  "Mount an `egfx-canvas' hosting `egfx-webview' in WINDOW.
PROFILE-DIR selects persistent cookie/storage location, DOWNLOAD-DIR sets the
default download destination, FILE-CHOOSER-STYLE selects `native' or `emacs'
upload dialogs, EPHEMERAL enables incognito/non-persistent storage, USER-AGENT
overrides the engine User-Agent, PROXY configures a per-view proxy, and
ON-EVENT receives custom native WebView events.
Returns the created `egfx-canvas', or nil when no native or mock backend is
available."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (frame (and (window-live-p window) (window-frame window)))
         (backend (cond
                   (use-mock 'mock)
                   ((egfx-browser--native-ready-p frame)
                    'native-container)
                   (t nil))))
    (setq egfx-browser--last-mount-error nil)
    (if (not backend)
        (progn
          (setq egfx-browser--last-mount-error
                (cond
                 ((or noninteractive (not (display-graphic-p frame)))
                  "Not running inside a graphical Emacs frame")
                 ((not (egfx-available-p 'native-container frame))
                  (or (egfx-browser--linux-toolkit-hint)
                      "egfx native-container host is unavailable (run M-x egfx-doctor)"))
                 ((not (egfx-browser--load-module))
                  (or egfx-browser--module-last-error
                      "egfx-browser-webview native module not loaded (run M-x egfx-install-native)"))
                 ((not egfx-browser--egfx-registered)
                  "egfx-webview provider failed to register with egfx-core (update both modules via M-x egfx-install-all-native)")
                 ((not (and (fboundp 'egfx-browser--native-available-p)
                            (egfx-browser--native-available-p)))
                  "OS WebView runtime unavailable (install WebKitGTK on Linux or Edge WebView2 on Windows)")
                 (t "Native WebView prerequisites not met")))
          nil)
      (unless (or use-mock ephemeral (null profile-dir) (string-empty-p profile-dir))
        (ignore-errors (make-directory profile-dir t)))
      (unless (or use-mock (null download-dir) (string-empty-p download-dir))
        (ignore-errors (make-directory download-dir t)))
      (let* ((eff-bg (or (and (stringp bg-color) (not (string-empty-p bg-color))
                              bg-color)
                         (and (fboundp 'egfx-browser--canvas-bg-color)
                              (egfx-browser--canvas-bg-color color-scheme nil frame))
                         (if (equal color-scheme "light") "#ffffff" "#181a1b")))
             (init-args (egfx-browser--encode-init-args
                         profile-dir download-dir file-chooser-style
                         ephemeral user-agent proxy color-scheme
                         color-scheme-default color-scheme-overrides eff-bg))
             (safe-on-event
              (when (functionp on-event)
                (lambda (ev)
                  (condition-case err
                      (funcall on-event ev)
                    (error
                     (egfx-browser--notify "egfx-browser: event error (%S): %s"
                                           (and (listp ev) (plist-get ev :type))
                                           (error-message-string err)))))))
             (in-target (or in-target-override
                            (and (fboundp 'egfx-browser--shell-webview-target)
                                 (egfx-browser--shell-webview-target (current-buffer) window))
                            window))
             (cv (egfx-canvas
                  :in in-target
                  :backend backend
                  :fallback (if use-mock '(mock) '(ascii))
                  :background eff-bg
                  :z-index (or z-index 0)
                  :native-renderer 'egfx-webview
                  :native-args init-args
                  :multi-window 'active-only
                  :on-native-event safe-on-event)))
        (if (and cv (egfx-live-p cv)
                 (eq (plist-get (egfx-canvas-info cv) :backend) backend))
            (progn
              (when (eq backend 'native-container)
                (egfx-browser--install-host-selection-bridge))
              cv)
          (when (and cv (egfx-live-p cv))
            (egfx-close cv))
          (let ((native-err (and (fboundp 'egfx-browser--native-last-error)
                                 (egfx-browser--native-last-error))))
            (setq egfx-browser--last-mount-error
                  (cond
                   ((and (stringp native-err) (not (string-empty-p native-err)))
                    native-err)
                   ((egfx-browser--module-outdated-p)
                    "Loaded egfx-browser-webview module is outdated; run M-x egfx-install-native to fetch the latest GitHub Release")
                   ((and (stringp proxy) (not (string-empty-p proxy)))
                    (format "Native WebView failed to initialize with proxy %S (check proxy URL or runtime environment)" proxy))
                   (t
                    "Native WebView surface creation failed (run M-x egfx-browser-doctor for diagnostics)"))))
          nil)))))

(defvar egfx-browser--echo-clear-timer nil
  "One-shot timer clearing transient `egfx-browser' echo-area notifications.")

(defvar egfx-browser--echo-idle-timer nil
  "Idle safety-net timer clearing stray echo messages in `egfx-browser-mode'.")

(defvar egfx-browser--last-echo-text nil
  "Exact echo-area text last scheduled by `egfx-browser--schedule-echo-clear'.")

(defvar egfx-browser--force-echo-clear nil
  "When non-nil in tests, enables echo-clear scheduling in batch mode.")

(defconst egfx-browser--echo-timeout 3.0
  "Seconds before transient `egfx-browser' echo-area notifications auto-clear.")

(defun egfx-browser--clear-echo ()
  "Clear the echo area if it still displays the last browser notification.
Never disturbs an active minibuffer or messages from other commands."
  (when (timerp egfx-browser--echo-clear-timer)
    (cancel-timer egfx-browser--echo-clear-timer)
    (setq egfx-browser--echo-clear-timer nil))
  (let ((expected egfx-browser--last-echo-text))
    (setq egfx-browser--last-echo-text nil)
    (when (and (or (not noninteractive) egfx-browser--force-echo-clear)
               (stringp expected)
               (not (active-minibuffer-window))
               (equal (current-message) expected))
      (let ((message-log-max nil))
        (message nil)))))

(defun egfx-browser--schedule-echo-clear (text)
  "Schedule clearing TEXT from the echo area after `egfx-browser--echo-timeout'."
  (when (and (or (not noninteractive) egfx-browser--force-echo-clear)
             (stringp text)
             (not (string-empty-p text)))
    (when (timerp egfx-browser--echo-clear-timer)
      (cancel-timer egfx-browser--echo-clear-timer))
    (setq egfx-browser--last-echo-text text
          egfx-browser--echo-clear-timer
          (run-at-time
           egfx-browser--echo-timeout nil
           (lambda (expected)
             (setq egfx-browser--echo-clear-timer nil)
             (when (and (equal egfx-browser--last-echo-text expected)
                        (not (egfx-browser--echo-busy-p))
                        (equal (current-message) expected))
               (setq egfx-browser--last-echo-text nil)
               (let ((message-log-max nil))
                 (message nil))))
           text)))
  text)

(defun egfx-browser--echo-busy-p ()
  "Return non-nil when the echo area is owned by minibuffer, prefix, or menu."
  (or (active-minibuffer-window)
      (bound-and-true-p isearch-mode)
      (and (boundp 'egfx-browser--hints-state) egfx-browser--hints-state)
      (and (boundp 'transient--window) (window-live-p transient--window))
      (and (fboundp 'which-key--popup-showing-p)
           (which-key--popup-showing-p))
      (bound-and-true-p which-key--automatic-display)
      (bound-and-true-p which-key--pages-obj)
      (and (null this-command)
           (or prefix-arg
               (> (length (this-single-command-keys)) 0)))))

(defun egfx-browser--maybe-schedule-current-echo (&optional msg-override)
  "Schedule auto-clear for the current echo-area message if non-empty.
Ignores active minibuffers, Link Hints, transient menus, and live hover URLs."
  (unless (or (and noninteractive (not egfx-browser--force-echo-clear))
              (egfx-browser--echo-busy-p))
    (when-let* ((msg (or msg-override (current-message)))
                ((stringp msg))
                ((not (string-empty-p msg))))
      (let* ((buf (window-buffer (selected-window)))
             (hover (and (buffer-live-p buf)
                         (boundp 'egfx-browser-hover-url-display)
                         (eq egfx-browser-hover-url-display 'echo)
                         (buffer-local-value 'egfx-browser--hover-url buf))))
        (unless (and (stringp hover) (equal msg hover))
          (egfx-browser--schedule-echo-clear msg))))))

(defun egfx-browser--echo-idle-sweep ()
  "Idle safety net clearing stale echo-area messages while in `egfx-browser-mode'."
  (when (and (not noninteractive)
             (not (egfx-browser--echo-busy-p))
             (window-live-p (selected-window))
             (with-current-buffer (window-buffer (selected-window))
               (derived-mode-p 'egfx-browser-mode)))
    (when-let* ((msg (current-message))
                ((stringp msg))
                ((not (string-empty-p msg))))
      (let* ((buf (window-buffer (selected-window)))
             (hover (and (boundp 'egfx-browser-hover-url-display)
                         (eq egfx-browser-hover-url-display 'echo)
                         (buffer-local-value 'egfx-browser--hover-url buf))))
        (unless (and (stringp hover) (equal msg hover))
          (setq egfx-browser--last-echo-text nil)
          (let ((message-log-max nil))
            (message nil)))))))

(defun egfx-browser--ensure-echo-idle-timer ()
  "Ensure the echo-area idle safety-net timer is running on GUI/interactive Emacs."
  (when (and (not noninteractive)
             (not (timerp egfx-browser--echo-idle-timer)))
    (setq egfx-browser--echo-idle-timer
          (run-with-idle-timer egfx-browser--echo-timeout t
                               #'egfx-browser--echo-idle-sweep))))

(defun egfx-browser--stop-echo-idle-timer ()
  "Cancel the echo-area idle safety-net timer when all browser tabs close."
  (when (timerp egfx-browser--echo-idle-timer)
    (cancel-timer egfx-browser--echo-idle-timer)
    (setq egfx-browser--echo-idle-timer nil)))

(defun egfx-browser--frame-minibuffer-active-p (&optional window-or-frame)
  "Return the active minibuffer window if it belongs to WINDOW-OR-FRAME's frame."
  (let* ((mbw (active-minibuffer-window))
         (frame (cond
                 ((window-live-p window-or-frame) (window-frame window-or-frame))
                 ((frame-live-p window-or-frame) window-or-frame)
                 (t (selected-frame)))))
    (when (and (window-live-p mbw)
               (frame-live-p frame)
               (eq mbw (minibuffer-window frame)))
      mbw)))

(defun egfx-browser--run-outside-minibuffer (win fn)
  "Invoke zero-arg FN cleanly outside any active minibuffer or `egfx' pipe filter.
When called synchronously inside native `egfx' pipe event dispatch, defers FN
onto the top-level Emacs event loop (`run-at-time 0') with `inhibit-quit' nil
so interactive minibuffer prompts (`read-string', `completing-read') never
block inside `egfx-events' process filters.  Runs synchronously in batch/mock."
  (cond
   ((and (> (minibuffer-depth) 0)
         (egfx-browser--frame-minibuffer-active-p win))
    (let ((target-win win)
          (action fn))
      (when (functionp action)
        (run-at-time
         0 nil
         (lambda ()
           (let ((inhibit-quit nil))
             (if (and (> (minibuffer-depth) 0)
                      (egfx-browser--frame-minibuffer-active-p target-win))
                 (egfx-browser--run-outside-minibuffer target-win action)
               (condition-case nil
                   (funcall action)
                 (quit nil)))))))
      (abort-recursive-edit)))
   ((and (not noninteractive)
         (fboundp 'egfx-in-event-dispatch-p)
         (egfx-in-event-dispatch-p))
    (when (functionp fn)
      (run-at-time
       0 nil
       (lambda ()
         (let ((inhibit-quit nil))
           (condition-case nil
               (funcall fn)
             (quit nil))))))
    nil)
   (t
    (when (functionp fn)
      (funcall fn)))))

(defun egfx-browser--notify (fmt &rest args)
  "Display a transient browser notification formatted from FMT and ARGS.
Logs to `*Messages*' as normal and clears the echo area automatically after
`egfx-browser--echo-timeout' seconds unless replaced or in a minibuffer."
  (let ((text (apply #'message fmt args)))
    (egfx-browser--schedule-echo-clear text)
    text))

;; ---------------------------------------------------------------------------
;; Single-Source Injected JS Asset Manifest (`assets/manifest.json')
;; ---------------------------------------------------------------------------

(defconst egfx-browser--compile-time-asset-manifest
  (eval-when-compile
    (let* ((here (or (bound-and-true-p byte-compile-current-file)
                     load-file-name
                     buffer-file-name))
           (mpath (and here
                       (expand-file-name "../assets/manifest.json"
                                         (file-name-directory here)))))
      (when (and mpath (file-readable-p mpath))
        (with-temp-buffer
          (insert-file-contents mpath)
          (json-parse-buffer :object-type 'alist :array-type 'list)))))
  "Compile-time snapshot of `assets/manifest.json' for isolated/mocked roots.")

(defvar egfx-browser--asset-manifest-cache nil
  "Cached `(PATH MTIME . PARSED-ALIST)' for `assets/manifest.json'.")

(defvar egfx-browser--asset-source-caches (make-hash-table :test #'equal)
  "Map script ID to `(PATH MTIME . GUARDED-SOURCE)' from `assets/manifest.json'.")

(defun egfx-browser--asset-manifest (&optional root)
  "Load and cache `assets/manifest.json' from ROOT (or package root)."
  (let* ((pkg-root (or (and (stringp root)
                            (file-readable-p (expand-file-name "assets/manifest.json" root))
                            root)
                       (egfx-browser--package-root)))
         (path (and pkg-root (expand-file-name "assets/manifest.json" pkg-root)))
         (attrs (and path (file-readable-p path) (file-attributes path)))
         (mtime (and attrs (file-attribute-modification-time attrs))))
    (if attrs
        (if (and (consp egfx-browser--asset-manifest-cache)
                 (equal (nth 0 egfx-browser--asset-manifest-cache) path)
                 (equal (nth 1 egfx-browser--asset-manifest-cache) mtime))
            (cddr egfx-browser--asset-manifest-cache)
          (let ((parsed (with-temp-buffer
                          (insert-file-contents path)
                          (json-parse-buffer :object-type 'alist :array-type 'list))))
            (setq egfx-browser--asset-manifest-cache (cons path (cons mtime parsed)))
            parsed))
      egfx-browser--compile-time-asset-manifest)))

(defun egfx-browser--asset-fingerprint-files (&optional root)
  "Return ordered relative paths hashed into `code_fingerprint'."
  (or (alist-get 'fingerprint_files (egfx-browser--asset-manifest root))
      '("assets/manifest.json"
        "assets/egfx-clip-engine.js"
        "assets/egfx-io-bus.js"
        "assets/egfx-caret-engine.js"
        "assets/egfx-autofill.js")))

(defun egfx-browser--asset-spec (id &optional root)
  "Return manifest entry alist for script ID (string or symbol)."
  (let* ((key (if (symbolp id) id (intern id)))
         (scripts (alist-get 'scripts (egfx-browser--asset-manifest root))))
    (alist-get key scripts)))

(defun egfx-browser--asset-path (id &optional root)
  "Return readable absolute file path for script ID, or nil."
  (when-let* ((pkg-root (or root (egfx-browser--package-root)))
              (spec (egfx-browser--asset-spec id pkg-root))
              (rel (alist-get 'path spec))
              (full (expand-file-name rel pkg-root)))
    (and (file-readable-p full) full)))

(defun egfx-browser--asset-version (id &optional root)
  "Return integer version declared for script ID in `assets/manifest.json'."
  (alist-get 'version (egfx-browser--asset-spec id root)))

(defun egfx-browser--asset-sentinel (id &optional root)
  "Return missing-script sentinel string declared for script ID."
  (alist-get 'sentinel (egfx-browser--asset-spec id root)))

(defun egfx-browser--asset-missing-check-js (id &optional local-var)
  "Return JS boolean expression testing whether script ID must be (re)injected."
  (let* ((spec (egfx-browser--asset-spec id))
         (glob (alist-get 'global spec))
         (ver (alist-get 'version spec))
         (target (or local-var (concat "window." glob))))
    (if (integerp ver)
        (format "!%s||%s.version!==%d" target target ver)
      (format "!%s" target))))

(defun egfx-browser--asset-guarded-source (id &optional bare)
  "Return mtime-cached JS bundle for script ID wrapped per `assets/manifest.json'.
When BARE is non-nil, return the raw file text without outer idempotency guard."
  (when-let* ((path (egfx-browser--asset-path id))
              (spec (egfx-browser--asset-spec id))
              (attrs (file-attributes path))
              (mtime (file-attribute-modification-time attrs))
              (ckey (format "%s:%s" id (if bare "bare" "guarded"))))
    (let ((hit (gethash ckey egfx-browser--asset-source-caches)))
      (if (and (consp hit)
               (equal (nth 0 hit) path)
               (equal (nth 1 hit) mtime))
          (cddr hit)
        (let* ((raw (with-temp-buffer
                      (insert-file-contents path)
                      (buffer-string)))
               (glob (alist-get 'global spec))
               (wrap (alist-get 'wrap spec))
               (out (cond
                     ((or bare (string-empty-p raw)) raw)
                     ((equal wrap "umd")
                      (concat (format "if(!window.%s){(function(define,module,exports){\n" glob)
                              raw
                              "\n}).call(window,void 0,void 0,void 0);}\n"))
                     ((integerp (alist-get 'version spec))
                      (concat (format "if(%s){\n" (egfx-browser--asset-missing-check-js id))
                              raw
                              "\n}\n"))
                     (t raw))))
          (puthash ckey (cons path (cons mtime out)) egfx-browser--asset-source-caches)
          out)))))

(provide 'egfx-browser-backend)
;;; egfx-browser-backend.el ends here
