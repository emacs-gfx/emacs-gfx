;;; egfx-browser-downloads.el --- Download tracking and manager UI for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tracks native WebView file downloads across all `egfx-browser' buffers,
;; persists finished download history through `egfx-browser-store', provides
;; a compact active-download summary for `header-line-format', and implements
;; the `*Browser Downloads*' `tabulated-list-mode' manager buffer.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'subr-x)
(require 'tabulated-list)
(require 'url-util)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)

(declare-function egfx-browser--hub-open "egfx-browser-hub" (section &optional interactive-p))
(declare-function egfx-browser--hub-notify-changed "egfx-browser-hub" (section))
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--canvas-of "egfx-browser-app" (buffer))
(declare-function egfx-browser--client-rpc-sync "egfx-browser-client"
                  (method &optional params timeout))
(declare-function egfx-browser-remote-download "egfx-browser-app"
                  (&optional url dest-dir filename host))
(declare-function egfx-browser--shell-active-p "egfx-browser-shell"
                  (&optional window))
(declare-function egfx-browser--toast-egaf-show-download "egfx-browser-shell"
                  (rec &optional anchor-window))

(defconst egfx-browser--downloads-buffer-name "*Browser Downloads*"
  "Name of the interactive downloads manager buffer.")

(defcustom egfx-browser-download-open-action 'system
  "Default action when opening a downloaded file (`RET' or `Open' button).
`system' opens local files with the OS default application (`open' on
macOS, `xdg-open' on Linux/BSD, `w32-shell-execute' on Windows; remote
TRAMP files fall back to `find-file').
`smart' opens plain-text and source-code files in Emacs via `find-file'
and hands binary, archive, installer, media, and document files to the
OS default application.
`reveal' reveals and highlights the file in the OS file manager (`Finder',
`Explorer', or desktop file manager, falling back to `dired' remotely).
`emacs' always opens the file in Emacs via `find-file'."
  :type '(choice (const :tag "System default application" system)
                 (const :tag "Smart (text/code in Emacs, binary via OS)" smart)
                 (const :tag "Reveal in OS file manager" reveal)
                 (const :tag "Always open in Emacs" emacs))
  :group 'egfx-browser)

(defconst egfx-browser--download-text-extensions
  '("txt" "md" "markdown" "org" "rst" "adoc" "tex" "bib"
    "csv" "tsv" "json" "jsonl" "ndjson" "yaml" "yml" "toml"
    "ini" "cfg" "conf" "env" "xml" "svg" "html" "htm" "css" "scss" "less"
    "js" "mjs" "cjs" "ts" "tsx" "jsx" "el" "lisp" "cl" "scm"
    "py" "rb" "rs" "c" "h" "cc" "cpp" "hpp" "m" "mm" "go" "java" "kt" "swift"
    "sh" "bash" "zsh" "fish" "ps1" "bat" "sql" "graphql" "patch" "diff" "log")
  "Lowercase file extensions treated as Emacs-editable text in `smart' open.")

(defconst egfx-browser--download-text-basenames
  '("README" "LICENSE" "COPYING" "Makefile" "GNUmakefile" "Dockerfile" "CHANGELOG")
  "Extensionless file basenames treated as Emacs-editable text in `smart' open.")

(defvar egfx-browser--download-seq 0
  "Monotonic global ID counter for tracked downloads.")

(defvar egfx-browser--downloads nil
  "List of in-session download record plists, newest first.")

(defvar egfx-browser--download-key-map (make-hash-table :test #'equal)
  "Map `(BUFFER . NATIVE-DL-ID)' to global integer download ID.")

(defvar egfx-browser--remote-download-key-map (make-hash-table :test #'equal)
  "Map remote download string ID (`rdl_...') to global integer download ID.")

(defvar egfx-browser--downloads-loaded-store nil
  "Store path whose persisted download history was loaded into memory.")

(defun egfx-browser--downloads-ensure-loaded ()
  "Hydrate finished downloads from the active profile store once per profile."
  (let ((path (egfx-browser--store-path)))
    (unless (equal egfx-browser--downloads-loaded-store path)
      (setq egfx-browser--downloads-loaded-store path)
      ;; Keep only active downloads from current session and merge persisted history.
      (let ((active (cl-remove-if-not
                     (lambda (d) (memq (plist-get d :state) '(started progress)))
                     egfx-browser--downloads))
            (persisted (egfx-browser--store-downloads-list 100)))
        (setq egfx-browser--downloads
              (append active
                      (mapcar (lambda (p)
                                (let ((rec (copy-sequence p)))
                                  (plist-put rec :id (cl-incf egfx-browser--download-seq))
                                  rec))
                              persisted)))))))

(defun egfx-browser--downloads-format-bytes (bytes)
  "Format byte count BYTES into a compact human-readable string."
  (let ((n (float (max 0 (or bytes 0)))))
    (cond
     ((>= n (* 1024.0 1024.0 1024.0))
      (format "%.1f GB" (/ n (* 1024.0 1024.0 1024.0))))
     ((>= n (* 1024.0 1024.0))
      (format "%.1f MB" (/ n (* 1024.0 1024.0))))
     ((>= n 1024.0)
      (format "%.1f KB" (/ n 1024.0)))
     (t
      (format "%d B" (round n))))))

(defun egfx-browser--downloads-find (id)
  "Return the internal download plist matching global ID, or nil."
  (cl-find id egfx-browser--downloads :key (lambda (d) (plist-get d :id)) :test #'eql))

(defun egfx-browser--downloads-active-summary ()
  "Return a compact header-line indicator for active downloads, or \"\"."
  (let ((active (cl-remove-if-not
                 (lambda (d) (memq (plist-get d :state) '(started progress)))
                 egfx-browser--downloads)))
    (if (null active)
        ""
      (let ((count (length active))
            (first (car active)))
        (if (= count 1)
            (let ((rcv (or (plist-get first :received) 0))
                  (tot (or (plist-get first :total) -1)))
              (if (> tot 0)
                  (format " ↓1 %d%%" (min 100 (max 0 (round (* 100.0 (/ (float rcv) (float tot)))))))
                (format " ↓1 %s" (egfx-browser--downloads-format-bytes rcv))))
          (format " ↓%d" count))))))

(defun egfx-browser--downloads-progress-text (rec)
  "Format progress column text for download REC."
  (let ((rcv (or (plist-get rec :received) 0))
        (tot (or (plist-get rec :total) -1))
        (state (plist-get rec :state)))
    (cond
     ((eq state 'completed)
      (egfx-browser--downloads-format-bytes (if (> tot 0) tot rcv)))
     ((> tot 0)
      (format "%3d%% (%s / %s)"
              (min 100 (max 0 (round (* 100.0 (/ (float rcv) (float tot))))))
              (egfx-browser--downloads-format-bytes rcv)
              (egfx-browser--downloads-format-bytes tot)))
     (t
      (egfx-browser--downloads-format-bytes rcv)))))

(defun egfx-browser--downloads-state-face (state)
  "Return a theme-native face for download STATE."
  (pcase state
    ('completed 'success)
    ('failed 'error)
    ('canceled 'shadow)
    (_ 'warning)))

(defun egfx-browser--downloads-refresh-buffer ()
  "Refresh the `*Browser Downloads*' buffer if it is currently live."
  (egfx-browser--downloads-ensure-loaded)
  (when-let* ((buf (get-buffer egfx-browser--downloads-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-downloads-mode)
          (let ((saved-id (tabulated-list-get-id)))
            (setq tabulated-list-entries
                  (mapcar
                   (lambda (rec)
                     (let* ((id (plist-get rec :id))
                            (state (plist-get rec :state))
                            (st-str (propertize (symbol-name state)
                                                'face (egfx-browser--downloads-state-face state)))
                            (prog (egfx-browser--downloads-progress-text rec))
                            (fname (or (plist-get rec :filename) ""))
                            (path (or (plist-get rec :path) ""))
                            (err (or (plist-get rec :error) ""))
                            (detail (if (and (eq state 'failed) (not (string-empty-p err)))
                                        (format "%s (%s)" path err)
                                      (if (string-empty-p path)
                                          (or (plist-get rec :url) "")
                                        path))))
                       (list id (vector (number-to-string id)
                                        st-str
                                        prog
                                        (if (string-empty-p fname) "(pending)" fname)
                                        detail))))
                   egfx-browser--downloads))
            (tabulated-list-print t)
            (when saved-id
              (goto-char (point-min))
              (while (and (not (eobp))
                          (not (eql (tabulated-list-get-id) saved-id)))
                (forward-line 1))))))))
  (when (fboundp 'egfx-browser--hub-notify-changed)
    (egfx-browser--hub-notify-changed 'downloads)))

(defun egfx-browser--downloads-record (buffer ev)
  "Ingest a native `download-updated' event EV originating from BUFFER."
  (egfx-browser--downloads-ensure-loaded)
  (let* ((native-id (or (plist-get ev :id) 0))
         (key (cons buffer native-id))
         (gid (or (gethash key egfx-browser--download-key-map)
                  (let ((next (cl-incf egfx-browser--download-seq)))
                    (puthash key next egfx-browser--download-key-map)
                    next)))
         (raw-state (plist-get ev :state))
         (state (cond
                 ((symbolp raw-state) raw-state)
                 ((stringp raw-state) (intern raw-state))
                 (t 'started)))
         (url (or (plist-get ev :url) ""))
         (filename (or (plist-get ev :filename) ""))
         (path (or (plist-get ev :path) ""))
         (received (or (plist-get ev :received) 0))
         (total (or (plist-get ev :total) -1))
         (err (or (plist-get ev :error) ""))
         (now (float-time))
         (is-priv (and (buffer-live-p buffer)
                       (with-current-buffer buffer
                         (and (boundp 'egfx-browser--private)
                              (symbol-value 'egfx-browser--private)
                              t))))
         (rec (egfx-browser--downloads-find gid))
         (prev-state (and rec (plist-get rec :state))))
    (if rec
        (progn
          (when (not (string-empty-p url)) (plist-put rec :url url))
          (when (not (string-empty-p filename)) (plist-put rec :filename filename))
          (when (not (string-empty-p path)) (plist-put rec :path path))
          (plist-put rec :received received)
          (plist-put rec :total total)
          (plist-put rec :state state)
          (plist-put rec :error err)
          (plist-put rec :updated-at now))
      (setq rec (list :id gid
                      :native-id native-id
                      :buffer buffer
                      :private is-priv
                      :url url
                      :filename filename
                      :path path
                      :received received
                      :total total
                      :state state
                      :error err
                      :started-at now
                      :updated-at now))
      (push rec egfx-browser--downloads))
    (when (and (memq state '(completed failed canceled))
               (not (memq prev-state '(completed failed canceled))))
      (remhash key egfx-browser--download-key-map)
      (unless (or is-priv (plist-get rec :private))
        (ignore-errors (egfx-browser--store-download-save rec))))
    (unless (eq prev-state state)
      (pcase state
        ('started
         (egfx-browser--notify "Downloading %s..." (if (string-empty-p filename) url filename)))
        ('completed
         (egfx-browser--notify "Download complete: %s" (if (string-empty-p path) filename path))
         (when (and (fboundp 'egfx-browser--shell-active-p)
                    (egfx-browser--shell-active-p)
                    (fboundp 'egfx-browser--toast-egaf-show-download))
           (egfx-browser--toast-egaf-show-download rec)))
        ('failed
         (egfx-browser--notify "Download failed (%s): %s" filename err))
        ('canceled
         (egfx-browser--notify "Download canceled: %s" filename))))
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (egfx-browser--downloads-refresh-buffer)
    rec))

(defun egfx-browser--downloads-record-remote (data)
  "Ingest a `remote.download' event alist DATA from a connected Browser Server."
  (egfx-browser--downloads-ensure-loaded)
  (let* ((rdl-id (or (alist-get 'id data) ""))
         (host (or (alist-get 'host data) "remote"))
         (gid (or (and (not (string-empty-p rdl-id))
                       (gethash rdl-id egfx-browser--remote-download-key-map))
                  (let ((next (cl-incf egfx-browser--download-seq)))
                    (unless (string-empty-p rdl-id)
                      (puthash rdl-id next egfx-browser--remote-download-key-map))
                    next)))
         (raw-st (alist-get 'state data))
         (state (cond ((symbolp raw-st) raw-st)
                      ((stringp raw-st) (intern raw-st))
                      (t 'started)))
         (url (or (alist-get 'url data) ""))
         (filename (or (alist-get 'filename data) ""))
         (rpath (or (alist-get 'path data) ""))
         (disp-path (if (string-empty-p rpath) "" (format "%s:%s" host rpath)))
         (received (or (alist-get 'received data) 0))
         (total (or (alist-get 'total data) -1))
         (err (or (alist-get 'error data) ""))
         (now (float-time))
         (rec (egfx-browser--downloads-find gid))
         (prev-state (and rec (plist-get rec :state))))
    (if (and (memq prev-state '(completed failed canceled))
             (memq state '(started progress)))
        rec
      (if rec
          (progn
            (unless (string-empty-p url) (plist-put rec :url url))
            (unless (string-empty-p filename) (plist-put rec :filename filename))
            (unless (string-empty-p disp-path) (plist-put rec :path disp-path))
            (unless (string-empty-p rpath) (plist-put rec :remote-path rpath))
            (plist-put rec :remote-host host)
            (plist-put rec :remote-id rdl-id)
            (plist-put rec :received received)
            (plist-put rec :total total)
            (plist-put rec :state state)
            (plist-put rec :error err)
            (plist-put rec :updated-at now))
        (setq rec (list :id gid
                        :remote-id rdl-id
                        :remote-host host
                        :remote-path rpath
                        :private nil
                        :url url
                        :filename filename
                        :path disp-path
                        :received received
                        :total total
                        :state state
                        :error err
                        :started-at now
                        :updated-at now))
        (push rec egfx-browser--downloads))
      (when (and (memq state '(completed failed canceled))
                 (not (memq prev-state '(completed failed canceled))))
        (ignore-errors (egfx-browser--store-download-save rec)))
      (unless (eq prev-state state)
        (pcase state
          ('started
           (egfx-browser--notify "Remote downloading on %s: %s..."
                                 host (if (string-empty-p filename) url filename)))
          ('completed
           (egfx-browser--notify "Remote download complete (%s): %s"
                                 host (if (string-empty-p rpath) filename rpath))
           (when (and (fboundp 'egfx-browser--shell-active-p)
                      (egfx-browser--shell-active-p)
                      (fboundp 'egfx-browser--toast-egaf-show-download))
             (egfx-browser--toast-egaf-show-download rec)))
          ('failed
           (egfx-browser--notify "Remote download failed on %s (%s): %s"
                                 host filename err))
          ('canceled
           (egfx-browser--notify "Remote download canceled on %s: %s"
                                 host filename))))
      (when (fboundp 'egfx-browser--refresh-all-chrome)
        (egfx-browser--refresh-all-chrome))
      (egfx-browser--downloads-refresh-buffer)
      rec)))

;; ---------------------------------------------------------------------------
;; Public Downloads API & Manager Mode
;; ---------------------------------------------------------------------------

(defvar egfx-browser-downloads-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'egfx-browser-download-open)
    (define-key map (kbd "o") #'egfx-browser-download-reveal)
    (define-key map (kbd "e") #'egfx-browser-download-open-emacs)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "d") #'egfx-browser-download-dired)
    (define-key map (kbd "R") #'egfx-browser-download-to-remote)
    (define-key map (kbd "x") #'egfx-browser-download-cancel-at-point)
    (define-key map (kbd "c") #'egfx-browser-download-clear)
    map)
  "Keymap active in `egfx-browser-downloads-mode' buffers.")

(define-derived-mode egfx-browser-downloads-mode tabulated-list-mode "Browser-Downloads"
  "Major mode for inspecting and managing `egfx-browser' file downloads."
  (setq tabulated-list-format [("ID" 5 t)
                               ("State" 11 t)
                               ("Progress" 22 nil)
                               ("File" 28 t)
                               ("Destination" 0 nil)])
  (setq tabulated-list-padding 2)
  (add-hook 'tabulated-list-revert-hook #'egfx-browser--downloads-refresh-buffer nil t)
  (tabulated-list-init-header))

(defun egfx-browser-download-list ()
  "Return a detached list of `egfx-browser' download status plists, newest first."
  (egfx-browser--downloads-ensure-loaded)
  (mapcar #'copy-sequence egfx-browser--downloads))

(defun egfx-browser-download-cancel (id)
  "Cancel the active `egfx-browser' download identified by global ID.
Return non-nil when the cancel request was delivered."
  (interactive "nCancel download ID: ")
  (egfx-browser--downloads-ensure-loaded)
  (let ((rec (egfx-browser--downloads-find id)))
    (unless rec
      (user-error "No download with ID %s" id))
    (unless (memq (plist-get rec :state) '(started progress))
      (user-error "Download %s is already %s" id (plist-get rec :state)))
    (let* ((rid (plist-get rec :remote-id))
           (rhost (plist-get rec :remote-host))
           (buf (plist-get rec :buffer))
           (nid (plist-get rec :native-id))
           (cv (and (buffer-live-p buf)
                    (fboundp 'egfx-browser--canvas-of)
                    (egfx-browser--canvas-of buf)))
           (ok (if (and (stringp rid) (not (string-empty-p rid)))
                   (ignore-errors
                     (alist-get 'ok
                                (egfx-browser--client-rpc-sync
                                 "remote.download_cancel"
                                 `(("host" . ,(or rhost ""))
                                   ("download_id" . ,rid))
                                 5.0)))
                 (and cv (egfx-browser--call cv 'download-cancel nid)))))
      (when ok
        (plist-put rec :state 'canceled)
        (plist-put rec :updated-at (float-time))
        ;; Keep `(buf . nid)' in `egfx-browser--download-key-map' until the native
        ;; `canceled' event arrives (which removes it in `--downloads-record'),
        ;; preventing a duplicate canceled row in memory and SQLite.
        (unless (plist-get rec :private)
          (ignore-errors (egfx-browser--store-download-save rec)))
        (when (fboundp 'egfx-browser--refresh-all-chrome)
          (egfx-browser--refresh-all-chrome))
        (egfx-browser--downloads-refresh-buffer))
      (and ok t))))

(defun egfx-browser--downloads-tramp-or-local-path (rec)
  "Resolve local or `/ssh:HOST:PATH' file path for download plist REC."
  (let ((rhost (plist-get rec :remote-host))
        (rpath (plist-get rec :remote-path))
        (path (plist-get rec :path)))
    (cond
     ((and (stringp rhost) (not (string-empty-p rhost))
           (stringp rpath) (not (string-empty-p rpath)))
      (format "/ssh:%s:%s" rhost rpath))
     ((and (stringp path)
           (string-match "\\`\\([A-Za-z0-9._-]\\{2,\\}\\):\\(/.*\\)\\'" path)
           (not (file-exists-p path)))
      (format "/ssh:%s:%s" (match-string 1 path) (match-string 2 path)))
     (t path))))

(defun egfx-browser--download-in-progress-p (rec)
  "Return non-nil when download plist REC is still actively transferring."
  (and rec (memq (plist-get rec :state) '(started progress in-progress)) t))

(defun egfx-browser--download-text-file-p (path)
  "Return non-nil when PATH looks like a plain-text or source-code file."
  (when (and (stringp path) (not (string-empty-p path)))
    (let* ((base (file-name-nondirectory path))
           (ext (file-name-extension base)))
      (if (and (stringp ext) (not (string-empty-p ext)))
          (and (member (downcase ext) egfx-browser--download-text-extensions) t)
        (and (member base egfx-browser--download-text-basenames) t)))))

(defun egfx-browser--download-reveal-label (&optional rec)
  "Return platform-appropriate reveal button label for download plist REC."
  (let ((path (and rec (egfx-browser--downloads-tramp-or-local-path rec))))
    (cond
     ((and (stringp path) (not (string-empty-p path)) (file-remote-p path))
      "Show in Dired")
     ((eq system-type 'darwin) "Show in Finder")
     ((eq system-type 'windows-nt) "Show in Explorer")
     (t "Show in Folder"))))

(defun egfx-browser--download-reveal-short-noun ()
  "Return short destination noun (`Finder', `Explorer', or `Folder') for hints."
  (pcase system-type
    ('darwin "Finder")
    ('windows-nt "Explorer")
    (_ "Folder")))

(defun egfx-browser--os-desktop-available-p ()
  "Return non-nil when an OS desktop launcher/file-manager is available."
  (pcase system-type
    ('darwin
     (and (or (executable-find "open")
              (file-executable-p "/usr/bin/open"))
          t))
    ('windows-nt t)
    (_
     (and (or (display-graphic-p)
              (getenv "WAYLAND_DISPLAY")
              (getenv "DISPLAY"))
          (or (executable-find "xdg-open")
              (executable-find "gio")
              (executable-find "dbus-send")
              (executable-find "gdbus"))
          t))))

(defun egfx-browser--os-file-uri (file)
  "Encode local FILE path as a valid `file://' URI."
  (let ((norm (if (and (not (eq system-type 'windows-nt))
                       (string-prefix-p "/" file))
                  file
                (expand-file-name file))))
    (concat "file://"
            (if (string-prefix-p "/" norm) "" "/")
            (mapconcat #'url-hexify-string (split-string norm "/") "/"))))

(defun egfx-browser--os-win32-path (file)
  "Normalize FILE into a native backslash-separated Windows path.
GNU Emacs `convert-standard-filename' on `windows-nt' preserves forward
slashes, which `explorer.exe /select,' rejects."
  (replace-regexp-in-string
   "/" "\\\\"
   (convert-standard-filename file)))

(defun egfx-browser--os-open-command (file)
  "Build OS launch command spec for local expanded FILE, or nil."
  (pcase system-type
    ('darwin
     (let ((prog (or (executable-find "open")
                     (and (file-executable-p "/usr/bin/open") "/usr/bin/open"))))
       (when prog (list prog file))))
    ('windows-nt
     (let ((win-path (egfx-browser--os-win32-path file)))
       (if (fboundp 'w32-shell-execute)
           (cons :w32-open win-path)
         (list "explorer.exe" win-path))))
    (_
     (cond
      ((executable-find "xdg-open")
       (list (executable-find "xdg-open") file))
      ((executable-find "gio")
       (list (executable-find "gio") "open" file))))))

(defun egfx-browser--os-reveal-command (file &optional exists-p)
  "Build OS file-manager reveal command spec for local expanded FILE, or nil.
When EXISTS-P is non-nil, highlights FILE itself; otherwise opens its folder."
  (let ((dir (or (file-name-directory file) file)))
    (pcase system-type
      ('darwin
       (let ((prog (or (executable-find "open")
                       (and (file-executable-p "/usr/bin/open") "/usr/bin/open"))))
         (when prog
           (if exists-p
               (list prog "-R" file)
             (list prog dir)))))
      ('windows-nt
       (let ((target (egfx-browser--os-win32-path (if exists-p file dir))))
         (if (fboundp 'w32-shell-execute)
             (if exists-p
                 (cons :w32-select target)
               (cons :w32-open target))
           (if exists-p
               (list "explorer.exe" (concat "/select," target))
             (list "explorer.exe" target)))))
      (_
       (cond
        ((and exists-p (executable-find "dbus-send"))
         ;; Prefer `dbus-send' over `gdbus call': `gdbus call' issues an
         ;; untimed 25s `Introspect' call before applying `--timeout'.
         (list (executable-find "dbus-send")
               "--session" "--print-reply" "--reply-timeout=1500"
               "--dest=org.freedesktop.FileManager1"
               "/org/freedesktop/FileManager1"
               "org.freedesktop.FileManager1.ShowItems"
               (concat "array:string:" (egfx-browser--os-file-uri file))
               "string:"))
        ((and exists-p (executable-find "gdbus"))
         (list (executable-find "gdbus")
               "call" "--session" "--timeout" "2"
               "--dest" "org.freedesktop.FileManager1"
               "--object-path" "/org/freedesktop/FileManager1"
               "--method" "org.freedesktop.FileManager1.ShowItems"
               (format "['%s']" (egfx-browser--os-file-uri file))
               ""))
        ((executable-find "xdg-open")
         (list (executable-find "xdg-open") dir))
        ((executable-find "gio")
         (list (executable-find "gio") "open" dir)))))))

(defun egfx-browser--os-open-file (file)
  "Launch local FILE asynchronously via the OS default application.
Return non-nil when handed off to the OS, or nil if no OS launcher is available."
  (when (egfx-browser--os-desktop-available-p)
    (let* ((expanded (expand-file-name file))
           (spec (egfx-browser--os-open-command expanded)))
      (pcase spec
        (`(:w32-open . ,win-path)
         (when (fboundp 'w32-shell-execute)
           (w32-shell-execute "open" win-path)
           t))
        (`(,prog . ,args)
         (let ((process-connection-type nil))
           (apply #'start-process "egfx-browser-os-open" nil prog args))
         t)))))

(defun egfx-browser--os-reveal-file (file &optional exists-p)
  "Reveal and highlight local FILE asynchronously in the OS file manager.
When EXISTS-P is nil, opens FILE's parent folder.  Return non-nil when handed
off to the OS, or nil if no OS file manager is available."
  (when (egfx-browser--os-desktop-available-p)
    (let* ((expanded (expand-file-name file))
           (present (if exists-p t (file-exists-p expanded)))
           (dir (or (file-name-directory expanded) expanded))
           (spec (egfx-browser--os-reveal-command expanded present)))
      (pcase spec
        (`(:w32-select . ,win-path)
         (when (fboundp 'w32-shell-execute)
           (w32-shell-execute "open" "explorer.exe"
                              (format "/select,\"%s\"" win-path))
           t))
        (`(:w32-open . ,win-dir)
         (when (fboundp 'w32-shell-execute)
           (w32-shell-execute "open" win-dir)
           t))
        (`(,prog . ,args)
         (let* ((process-connection-type nil)
                (proc (apply #'start-process "egfx-browser-os-reveal" nil prog args))
                (dired-fallback
                 (lambda ()
                   (when (file-directory-p dir)
                     (dired dir)
                     (when (file-exists-p expanded)
                       (ignore-errors (dired-goto-file expanded)))))))
           (when (processp proc)
             (let ((prog-base (file-name-nondirectory prog)))
               (if (or (string-suffix-p "dbus-send" prog-base)
                       (string-suffix-p "gdbus" prog-base))
                   (let ((handled nil))
                     (cl-labels
                         ((run-dir-fallback ()
                            (unless handled
                              (setq handled t)
                              (let ((fallback (cond
                                               ((executable-find "xdg-open")
                                                (list (executable-find "xdg-open") dir))
                                               ((executable-find "gio")
                                                (list (executable-find "gio") "open" dir)))))
                                (if fallback
                                    (let* ((process-connection-type nil)
                                           (fp (apply #'start-process
                                                      "egfx-browser-os-reveal-fallback"
                                                      nil (car fallback) (cdr fallback))))
                                      (when (processp fp)
                                        (set-process-sentinel
                                         fp
                                         (lambda (p2 _m2)
                                           (when (and (eq (process-status p2) 'exit)
                                                      (/= (process-exit-status p2) 0))
                                             (funcall dired-fallback))))))
                                  (funcall dired-fallback))))))
                       (set-process-sentinel
                        proc
                        (lambda (p _msg)
                          (cond
                           ((and (eq (process-status p) 'exit)
                                 (= (process-exit-status p) 0))
                            (setq handled t))
                           ((memq (process-status p) '(exit signal))
                            (run-dir-fallback)))))
                       ;; Watchdog against `gdbus call''s untimed 25s Introspect step.
                       (run-at-time
                        2.0 nil
                        (lambda ()
                          (when (process-live-p proc)
                            (ignore-errors (delete-process proc))
                            (run-dir-fallback))))))
                 (when (not (memq system-type '(darwin windows-nt)))
                   (set-process-sentinel
                    proc
                    (lambda (p _msg)
                      (when (and (eq (process-status p) 'exit)
                                 (/= (process-exit-status p) 0))
                        (funcall dired-fallback))))))))
           t))))))

(defun egfx-browser--download-dired-record (rec)
  "Open Dired on the containing directory of download record plist REC."
  (let ((path (and rec (egfx-browser--downloads-tramp-or-local-path rec))))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "No downloaded file path available"))
    (let ((dir (file-name-directory path)))
      (when (and (not (file-remote-p (or dir "")))
                 (not (and dir (file-directory-p dir))))
        (user-error "Directory does not exist: %s" (or dir path)))
      (dired dir)
      (when (or (file-remote-p path) (file-exists-p path))
        (ignore-errors (dired-goto-file (expand-file-name path)))))))

(defun egfx-browser--download-reveal-record (rec)
  "Reveal download record plist REC in the OS file manager (or Dired remotely)."
  (let ((path (and rec (egfx-browser--downloads-tramp-or-local-path rec))))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "No downloaded file path available"))
    (if (file-remote-p path)
        (egfx-browser--download-dired-record rec)
      (let* ((expanded (expand-file-name path))
             (exists (file-exists-p expanded))
             (dir (file-name-directory expanded))
             (in-prog (egfx-browser--download-in-progress-p rec)))
        (unless (or exists (and in-prog dir (file-directory-p dir)))
          (user-error "Downloaded file no longer exists: %s" path))
        (if (egfx-browser--os-reveal-file expanded exists)
            (egfx-browser--notify "%s: %s"
                                  (egfx-browser--download-reveal-label rec)
                                  (file-name-nondirectory expanded))
          (egfx-browser--download-dired-record rec))))))

(defun egfx-browser--download-open-record (rec &optional action)
  "Open downloaded file for download record plist REC using ACTION.
ACTION defaults to `egfx-browser-download-open-action' (`system', `smart',
`reveal', or `emacs')."
  (when (egfx-browser--download-in-progress-p rec)
    (user-error "Download is still in progress: %s"
                (or (let ((f (plist-get rec :filename)))
                      (and (stringp f) (not (string-empty-p f)) f))
                    (plist-get rec :url)
                    "download")))
  (let ((act (or action egfx-browser-download-open-action))
        (path (and rec (egfx-browser--downloads-tramp-or-local-path rec))))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "No downloaded file path available"))
    (if (eq act 'reveal)
        (egfx-browser--download-reveal-record rec)
      (when (and (not (file-remote-p path)) (not (file-exists-p path)))
        (user-error "Downloaded file no longer exists: %s" path))
      (if (or (file-remote-p path)
              (eq act 'emacs)
              (and (eq act 'smart) (egfx-browser--download-text-file-p path)))
          (find-file path)
        (let ((expanded (expand-file-name path)))
          (if (egfx-browser--os-open-file expanded)
              (egfx-browser--notify "Opened with system app: %s"
                                    (file-name-nondirectory expanded))
            (find-file expanded)))))))

(defun egfx-browser-download-open (&optional in-emacs)
  "Open the downloaded file on the current line.
Follows `egfx-browser-download-open-action' (`system' OS default application
by default).  With prefix argument IN-EMACS (`C-u'), opens directly in Emacs."
  (interactive "P")
  (let* ((id (tabulated-list-get-id))
         (rec (and id (egfx-browser--downloads-find id))))
    (unless rec
      (user-error "No downloaded file on this line"))
    (egfx-browser--download-open-record rec (when in-emacs 'emacs))))

(defun egfx-browser-download-open-emacs ()
  "Open the downloaded file on the current line directly in Emacs (`find-file')."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (rec (and id (egfx-browser--downloads-find id))))
    (unless rec
      (user-error "No downloaded file on this line"))
    (egfx-browser--download-open-record rec 'emacs)))

(defun egfx-browser-download-reveal ()
  "Reveal and highlight the downloaded file on the current line in OS folder.
Falls back to `dired' when the file lives on a remote host or headless TTY."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (rec (and id (egfx-browser--downloads-find id))))
    (unless rec
      (user-error "No downloaded file on this line"))
    (egfx-browser--download-reveal-record rec)))

(defun egfx-browser-download-dired ()
  "Open Dired on the containing directory of the downloaded file at point."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (rec (and id (egfx-browser--downloads-find id))))
    (unless rec
      (user-error "No downloaded file on this line"))
    (egfx-browser--download-dired-record rec)))

(defun egfx-browser-download-to-remote (&optional ask-dir)
  "Redirect or download the entry at point directly onto the remote Browser Server.
If the entry at point is an in-progress local download, cancels the local
download first and hands its URL and cookies off to the remote server.
With prefix argument ASK-DIR (`C-u'), prompts for the remote destination folder."
  (interactive "P")
  (let* ((id (tabulated-list-get-id))
         (rec (and id (egfx-browser--downloads-find id)))
         (url (and rec (plist-get rec :url)))
         (fname (and rec (plist-get rec :filename))))
    (unless (and rec (stringp url) (string-prefix-p "http" url))
      (user-error "No HTTP/HTTPS download URL on this line"))
    (when (and (null (plist-get rec :remote-id))
               (memq (plist-get rec :state) '(started progress)))
      (ignore-errors (egfx-browser-download-cancel id)))
    (let ((dest (when ask-dir
                  (read-string "Remote destination directory (default ~/Downloads): "
                               "~/Downloads"))))
      (egfx-browser-remote-download url dest fname))))

(defun egfx-browser-download-cancel-at-point ()
  "Cancel the active download on the current line."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (unless id
      (user-error "No download on this line"))
    (egfx-browser-download-cancel id)))

(defun egfx-browser-download-clear ()
  "Remove finished (completed, failed, and canceled) entries from the list."
  (interactive)
  (egfx-browser--downloads-ensure-loaded)
  (let ((before (length egfx-browser--downloads)))
    (setq egfx-browser--downloads
          (cl-remove-if-not
           (lambda (d) (memq (plist-get d :state) '(started progress)))
           egfx-browser--downloads))
    (ignore-errors (egfx-browser--store-downloads-clear))
    (egfx-browser--downloads-refresh-buffer)
    (let ((removed (- before (length egfx-browser--downloads))))
      (when (called-interactively-p 'any)
        (message "Cleared %d finished download(s)" removed))
      removed)))

(defun egfx-browser-downloads (&optional full-buffer)
  "Open downloads via the unified floating Browser Hub or full manager buffer.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, toggles the centered
floating Hub on the Downloads view (press `E' inside the Hub or use `C-u D'
to expand to `*Browser Downloads*').  Otherwise displays `*Browser Downloads*'
and returns its buffer."
  (interactive "P")
  (if (and (not full-buffer)
           (called-interactively-p 'any)
           (display-graphic-p)
           (eq egfx-browser-panel-style 'popup)
           (fboundp 'egfx-browser--hub-open))
      (egfx-browser--hub-open 'downloads t)
    (let ((buf (get-buffer-create egfx-browser--downloads-buffer-name)))
      (with-current-buffer buf
        (unless (derived-mode-p 'egfx-browser-downloads-mode)
          (egfx-browser-downloads-mode))
        (egfx-browser--downloads-refresh-buffer))
      (egfx-browser--display-panel-buffer buf))))

(provide 'egfx-browser-downloads)
;;; egfx-browser-downloads.el ends here
