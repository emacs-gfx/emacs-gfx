;;; egfx-install.el --- Prebuilt native module 1-click downloader & verifier -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Downloads prebuilt `emacs-gfx' native dynamic modules from GitHub Releases
;; (matching the exact `scripts/native-release.py' manifest contract),
;; verifies optional SHA-256 digests with Emacs's built-in `secure-hash', and
;; installs them into `~/.cache/emacs-gfx/native/<pkg>/<ver>/' so users can
;; play immediately without installing Xcode, Clang, or Rust.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'package)
(require 'subr-x)
(require 'tabulated-list)
(require 'url)
(require 'url-parse)
(require 'egfx-core)

(defcustom egfx-install-archive-url "https://emacs-gfx.github.io/packages/"
  "HTTPS URL or local directory path of the official Emacs GFX ELPA archive.
Existing `package-archives' entries and TLS verification policy are preserved."
  :type 'string
  :group 'egfx)

(defcustom egfx-install-auto-native t
  "When non-nil, automatically download and verify prebuilt native modules
during `egfx-install', `egfx-install-ensure', and `egfx-install-update'."
  :type 'boolean
  :group 'egfx)

(defcustom egfx-install-native-url nil
  "Optional HTTPS base URL or local directory overriding native download URLs.
Useful for mirrors, offline installations, and deterministic test fixtures."
  :type '(choice (const :tag "Use bundled manifest & GitHub Releases" nil)
                 (string :tag "Base URL or local directory"))
  :group 'egfx)

(defconst egfx-package-catalog
  '((egfx
     :group framework :native t :open egfx-doctor :deps nil
     :summary "Hardware-accelerated canvas & native container host")
    (egfx-audio
     :group framework :native t :open nil :deps (egfx)
     :summary "Cross-platform zero-dependency native PCM audio")
    (egfx-wgpu
     :group framework :native t :open nil :deps (egfx)
     :summary "Hardware WebGPU 2D/3D compute & rendering engine")
    (egfx-browser
     :group application :native t :open egfx-browser :deps (egfx)
     :summary "Cross-platform native WebView browser")
    (egfx-game
     :group games :native nil :open nil :deps (egfx egfx-wgpu egfx-audio)
     :summary "L1 60 Hz 2D game engine & sprite/tilemap framework")
    (egfx-retro
     :group games :native t :open egfx-retro :deps (egfx egfx-game)
     :summary "Native libretro multi-system emulator host")
    (egfx-doom
     :group games :native t :open egfx-doom :deps (egfx egfx-game)
     :summary "Native Doom engine embedded in Emacs")
    (egfx-bevy
     :group games :native t :open egfx-bevy :deps (egfx egfx-game)
     :summary "Native Bevy 3D ECS game runtime")
    (egfx-arcade
     :group games :native nil :open egfx-arcade
     :deps (egfx egfx-game egfx-audio egfx-browser egfx-retro egfx-doom)
     :summary "Unified Emacs GFX game hub & boutique arcade"))
  "Catalog of official Emacs GFX packages managed by `egfx-install'.")

(defcustom egfx-native-release-catalog
  '((egfx         :module "egfx-core"            :version "3" :repo "emacs-gfx/egfx")
    (egfx-audio   :module "egfx-audio-native"    :version "1" :repo "emacs-gfx/egfx-audio")
    (egfx-wgpu    :module "egfx-wgpu-native"     :version "2" :repo "emacs-gfx/egfx-wgpu")
    (egfx-browser :module "egfx-browser-webview" :version "2" :repo "emacs-gfx/egfx-browser")
    (egfx-retro   :module "egfx-retro-native"    :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-doom    :module "egfx-doom-native"     :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-bevy    :module "egfx-bevy-native"     :version "1" :repo "emacs-gfx/egfx-games"))
  "Catalog of prebuilt `emacs-gfx' native modules for `egfx-install-native'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egfx)

(defvar egfx--native-module-states (make-hash-table :test #'eq)
  "Per-package native module load state table.
Each entry maps a package symbol to a plist:
`(:path PATH :error ERR :failed (FILE . MTIME) :registered BOOL)'.")

(defun egfx-native-platform (&optional sys-type sys-config)
  "Return canonical prebuilt platform tag (e.g. `\"darwin-arm64\"').
Optional SYS-TYPE and SYS-CONFIG override host detection."
  (let* ((st (or sys-type system-type))
         (cfg (downcase (or sys-config system-configuration "")))
         (os-tag (pcase st
                   ('darwin "darwin")
                   ('windows-nt "windows")
                   (_ "linux")))
         (arch-tag (if (string-match-p "aarch64\\|arm64" cfg) "arm64" "x86_64")))
    (format "%s-%s" os-tag arch-tag)))

(defun egfx--native-package-spec (package)
  "Return `(SYM . SPEC)' from `egfx-native-release-catalog' for PACKAGE."
  (let* ((sym (if (stringp package) (intern package) package))
         (spec (cdr (assq sym egfx-native-release-catalog))))
    (unless spec
      (user-error "Unknown native module package: %S" package))
    (cons sym spec)))

(defun egfx-native-find-module (package &optional explicit-file root-dir)
  "Locate compiled native dynamic module for PACKAGE on disk, or return nil.
PACKAGE may be a symbol or string listed in `egfx-native-release-catalog'.
Searches in order:
1. EXPLICIT-FILE (when non-nil and existing).
2. `<ROOT-DIR>/native/<module>.<ext>' (deriving ROOT-DIR via `locate-library'
   when omitted).
3. `<egfx-native-cache-dir>/<package>/<version>/<module>.<ext>'."
  (pcase-let* ((`(,sym . ,spec) (egfx--native-package-spec package))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version))
               (ext (egfx--module-extension))
               (root (or root-dir
                         (let ((lib (ignore-errors (locate-library (symbol-name sym)))))
                           (and lib (not (string-suffix-p ".eln" lib))
                                (file-name-directory lib)))))
               (candidates
                (delq nil
                      (list explicit-file
                            (and root
                                 (expand-file-name
                                  (format "native/%s.%s" mod ext) root))
                            (expand-file-name
                             (format "%s/%s/%s.%s" sym ver mod ext)
                             (egfx-native-cache-dir))))))
    (cl-find-if (lambda (path) (and (stringp path) (file-exists-p path)))
                candidates)))

(cl-defun egfx-load-native-module (package &key explicit-file root-dir check-fn register-fn)
  "Load native dynamic module for PACKAGE once and optionally register it.
EXPLICIT-FILE and ROOT-DIR are forwarded to `egfx-native-find-module'.
If CHECK-FN is supplied and returns non-nil, treats the module as already
loaded.  If REGISTER-FN is supplied, calls `(egfx-register-native-module
REGISTER-FN)' once upon load (and retries if a previous call succeeded loading
the library before `egfx-core' was available).

Failed `(FILE . MTIME)' pairs are remembered so broken binaries are not retried
repeatedly while rebuilt binaries retry automatically.

Returns `(:ok BOOL :path PATH-OR-NIL :error ERR-OR-NIL :registered BOOL)'."
  (pcase-let* ((`(,sym . ,spec) (egfx--native-package-spec package))
               (mod (plist-get spec :module))
               (ext (egfx--module-extension))
               (state (or (gethash sym egfx--native-module-states)
                          (let ((s (list :path nil :error nil :failed nil :registered nil)))
                            (puthash sym s egfx--native-module-states)
                            s)))
               (loaded-path (plist-get state :path))
               (ok nil))
    (cond
     (loaded-path
      (setq ok t))
     ((and (functionp check-fn) (funcall check-fn))
      (setq loaded-path (or (egfx-native-find-module sym explicit-file root-dir) t)
            ok t)
      (plist-put state :path loaded-path)
      (plist-put state :error nil)
      (plist-put state :failed nil))
     ((not (fboundp 'module-load))
      (plist-put state :error "Emacs built without dynamic module support"))
     (t
      (let ((file (egfx-native-find-module sym explicit-file root-dir)))
        (if (not file)
            (plist-put state :error
                       (format "%s.%s not found (run M-x egfx-install-native or build from source)"
                               mod ext))
          (let* ((attrs (file-attributes file))
                 (mtime (and attrs (file-attribute-modification-time attrs)))
                 (failed (plist-get state :failed)))
            (unless (and (consp failed)
                         (equal (car failed) file)
                         (equal (cdr failed) mtime))
              (condition-case err
                  (progn
                    (module-load file)
                    (setq loaded-path file
                          ok t)
                    (plist-put state :path file)
                    (plist-put state :error nil)
                    (plist-put state :failed nil))
                (error
                 (plist-put state :failed (cons file mtime))
                 (plist-put state :error
                            (format "Failed to load %s: %s"
                                    file (error-message-string err)))))))))))
    (when (and ok register-fn
               (not (plist-get state :registered))
               (functionp register-fn))
      (when (egfx-register-native-module register-fn)
        (plist-put state :registered t)))
    (list :ok ok
          :path (and ok loaded-path)
          :error (and (not ok) (plist-get state :error))
          :registered (and ok (plist-get state :registered) t))))

(defun egfx-native-module-url (package &optional platform)
  "Return official prebuilt release download URL for PACKAGE on PLATFORM."
  (pcase-let* ((`(,_sym . ,spec) (egfx--native-package-spec package))
               (plat (or platform (egfx-native-platform)))
               (ext (cond
                     ((string-prefix-p "darwin-" plat) ".dylib")
                     ((string-prefix-p "windows-" plat) ".dll")
                     (t ".so")))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version))
               (repo (plist-get spec :repo))
               (fname (format "%s-v%s-%s%s" mod ver plat ext)))
    (format "https://github.com/%s/releases/download/native-v%s/%s" repo ver fname)))

(defun egfx--download-binary (url dest)
  "Download binary URL to DEST using local copy, `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (cond
           ((string-prefix-p "file://" url)
            (let* ((raw (if (string-match-p "\\`file://[A-Za-z]:" url)
                            (url-unhex-string (substring url 7))
                          (url-unhex-string
                           (or (url-filename (url-generic-parse-url url)) ""))))
                   (src (if (and (eq system-type 'windows-nt)
                                 (string-match-p "\\`/[A-Za-z]:" raw))
                            (substring raw 1)
                          raw)))
              (unless (and (not (string-empty-p src)) (file-readable-p src))
                (signal 'egfx-error
                        (list (format "Download failed (file not readable): %s" url))))
              (copy-file src tmp t)))
           ((executable-find "curl")
            (let* ((curl (executable-find "curl"))
                   (rc (call-process curl nil nil nil
                                     "-fsSL" "--retry" "3" "--retry-delay" "2"
                                     "--connect-timeout" "15" "--max-time" "180"
                                     "-o" tmp url)))
              (unless (and (integerp rc) (= rc 0))
                (signal 'egfx-error (list (format "Download failed (curl %s): %s" rc url))))))
           (t
            (url-copy-file url tmp t)))
          (unless (and (file-exists-p tmp)
                       (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-error (list (format "Empty native module download: %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp) (delete-file tmp)))))

(defun egfx--verify-sha256 (file expected &optional url)
  "Verify FILE matches EXPECTED hex SHA-256 digest when EXPECTED is non-nil.
Optional URL is included in mismatch diagnostics."
  (when (and (stringp expected) (not (string-empty-p expected)))
    (let ((actual (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (secure-hash 'sha256 (current-buffer)))))
      (unless (string= (downcase actual) (downcase expected))
        (delete-file file)
        (signal 'egfx-error
                (list (format "SHA-256 mismatch for %s%s (got %s, want %s). Update your Lisp package to match the latest GitHub Release or build locally with `make native'"
                              file
                              (if (and (stringp url) (not (string-empty-p url)))
                                  (format " from %s" url)
                                "")
                              actual expected)))))))

(defun egfx--manifest-entry (package platform)
  "Look up bundled `native/manifest.json' platform entry for PACKAGE on PLATFORM."
  (let* ((lib (ignore-errors (locate-library (symbol-name package))))
         (dir (and lib (not (string-suffix-p ".eln" lib)) (file-name-directory lib)))
         (mpath (and dir (expand-file-name "native/manifest.json" dir))))
    (when (and mpath (file-exists-p mpath))
      (condition-case nil
          (let* ((json-object-type 'alist)
                 (json-array-type 'list)
                 (json-key-type 'string)
                 (data (json-read-file mpath))
                 (mods (cdr (assoc "modules" data)))
                 (plats (and mods (cdr (assoc "platforms" (car mods))))))
            (and plats (cdr (assoc platform plats))))
        (error nil)))))

(defun egfx--native-candidate-urls (package platform &optional entry)
  "Return ordered mirror download URLs for PACKAGE on PLATFORM.
Honors `egfx-install-native-url' override first when set, then uses bundled
manifest `urls' in ENTRY, and finally falls back to `egfx-native-module-url'."
  (let* ((override-url
          (when (and (stringp egfx-install-native-url)
                     (not (string-empty-p (string-trim egfx-install-native-url))))
            (pcase-let* ((`(,_sym . ,spec) (egfx--native-package-spec package))
                         (ext (cond
                               ((string-prefix-p "darwin-" platform) ".dylib")
                               ((string-prefix-p "windows-" platform) ".dll")
                               (t ".so")))
                         (fname (format "%s-v%s-%s%s"
                                        (plist-get spec :module)
                                        (plist-get spec :version)
                                        platform ext))
                         (base (string-trim egfx-install-native-url)))
              (cond
               ((string-match-p "\\`\\(https?\\|file\\)://" base)
                (concat (string-remove-suffix "/" base) "/" fname))
               ((file-directory-p base)
                (concat "file://" (expand-file-name fname base)))
               (t nil)))))
         (manifest-urls
          (cl-remove-if-not
           (lambda (u) (and (stringp u) (not (string-empty-p u))))
           (and entry (cdr (assoc "urls" entry)))))
         (fallback (egfx-native-module-url package platform)))
    (cl-remove-duplicates
     (delq nil (append (list override-url) manifest-urls (list fallback)))
     :test #'equal :from-end t)))

(defun egfx-install-native (package &optional force expected-sha256)
  "Download and install the prebuilt native dynamic module for PACKAGE.
When FORCE is non-nil (or with prefix arg), re-download even if cached.
Tries mirror URLs from PACKAGE's bundled `native/manifest.json' in order before
falling back to `egfx-native-module-url'.  Optional EXPECTED-SHA256 overrides
any digest found in the manifest.  Returns installed module file path."
  (interactive
   (list (intern (completing-read
                  "Install prebuilt native module: "
                  (mapcar (lambda (e) (symbol-name (car e))) egfx-native-release-catalog)
                  nil t))
         current-prefix-arg))
  (pcase-let* ((`(,sym . ,spec) (egfx--native-package-spec package))
               (plat (egfx-native-platform))
               (ext (concat "." (egfx--module-extension)))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version))
               (dest (expand-file-name
                      (format "%s/%s/%s%s" sym ver mod ext)
                      (egfx-native-cache-dir))))
    (if (and (not force) (file-exists-p dest))
        (progn
          (message "egfx: %s already cached at %s" sym dest)
          dest)
      (let* ((entry (egfx--manifest-entry sym plat))
             (urls (egfx--native-candidate-urls sym plat entry))
             (want-sha (or expected-sha256 (and entry (cdr (assoc "sha256" entry)))))
             (downloaded nil)
             (last-err nil))
        (dolist (url urls)
          (unless downloaded
            (message "egfx: downloading prebuilt %s from %s..." sym url)
            (condition-case err
                (progn
                  (egfx--download-binary url dest)
                  (egfx--verify-sha256 dest want-sha url)
                  (setq downloaded t))
              (error
               (setq last-err err)))))
        (unless downloaded
          (if last-err
              (signal (car last-err) (cdr last-err))
            (signal 'egfx-error
                    (list (format "No download URLs available for %s" sym)))))
        (set-file-modes dest #o755)
        (when (and (eq system-type 'darwin) (executable-find "codesign"))
          (call-process "codesign" nil nil nil "--force" "--sign" "-" dest))
        (when-let* ((state (gethash sym egfx--native-module-states)))
          (plist-put state :failed nil)
          (plist-put state :error nil))
        (message "egfx: installed %s -> %s" sym dest)
        dest))))

(defun egfx-install-all-native (&optional force)
  "Download and install all prebuilt modules in `egfx-native-release-catalog'.
When FORCE is non-nil (or with prefix arg), re-download cached modules.
Returns a plist `(:installed ALIST :failed ALIST)' and continues installing
remaining packages if one fails."
  (interactive "P")
  (let ((installed nil)
        (failed nil))
    (dolist (entry egfx-native-release-catalog)
      (let ((pkg (car entry)))
        (condition-case err
            (push (cons pkg (egfx-install-native pkg force)) installed)
          (error
           (push (cons pkg (error-message-string err)) failed)))))
    (setq installed (nreverse installed)
          failed (nreverse failed))
    (message "egfx: native install complete (%d installed, %d failed)%s"
             (length installed) (length failed)
             (if failed
                 (format " (%s)"
                         (mapconcat (lambda (f) (format "%s: %s" (car f) (cdr f)))
                                    failed "; "))
               ""))
    (list :installed installed :failed failed)))

;; ---------------------------------------------------------------------------
;; Full `package.el' Lifecycle Management (aligned with `etaf-install')
;; ---------------------------------------------------------------------------

(defun egfx-install--archive-location ()
  "Return normalized `package-archives' URL or directory for Emacs GFX."
  (let ((raw (string-trim (or egfx-install-archive-url
                              "https://emacs-gfx.github.io/packages/"))))
    (if (string-match-p "\\`https?://" raw)
        (if (string-suffix-p "/" raw) raw (concat raw "/"))
      (file-name-as-directory (expand-file-name raw)))))

(defun egfx-install--register-archive ()
  "Register the official Emacs GFX `package.el' archive locally without network."
  (let* ((loc (egfx-install--archive-location))
         (existing (assoc "egfx" package-archives)))
    (if existing
        (setcdr existing loc)
      (setq package-archives (append package-archives (list (cons "egfx" loc)))))
    (unless package--initialized
      (package-initialize))
    loc))

(defun egfx-install--refresh-archive ()
  "Refresh only the Emacs GFX archive index without touching third-party repos."
  (let ((loc (egfx-install--register-archive)))
    (let ((package-archives (list (cons "egfx" loc))))
      (package-refresh-contents))
    t))

(defun egfx-install--validate-package (package)
  "Return canonical catalog symbol for PACKAGE or signal `user-error'."
  (let ((sym (if (stringp package) (intern package) package)))
    (unless (assq sym egfx-package-catalog)
      (user-error "Unknown Emacs GFX package: %S (supported: %s)"
                  package
                  (mapconcat (lambda (e) (symbol-name (car e)))
                             egfx-package-catalog ", ")))
    sym))

(defun egfx-install--dep-closure (package)
  "Return ordered dependency closure of PACKAGE (dependencies before target)."
  (let ((seen nil)
        (out nil))
    (cl-labels ((visit (sym)
                  (unless (memq sym seen)
                    (push sym seen)
                    (let ((deps (plist-get (cdr (assq sym egfx-package-catalog)) :deps)))
                      (dolist (d deps)
                        (when (assq d egfx-package-catalog)
                          (visit d))))
                    (push sym out))))
      (visit package))
    (nreverse out)))

(defun egfx-install--sync-native-for (packages &optional force)
  "Install prebuilt native modules for PACKAGES and their `egfx' dependencies.
Returns `(INSTALLED-ALIST . FAILED-ALIST)' without failing Lisp installation."
  (let ((targets nil)
        (installed nil)
        (failed nil))
    (dolist (pkg packages)
      (dolist (dep (egfx-install--dep-closure pkg))
        (when (and (assq dep egfx-native-release-catalog)
                   (not (memq dep targets)))
          (push dep targets))))
    (dolist (sym (nreverse targets))
      (condition-case err
          (push (cons sym (egfx-install-native sym force)) installed)
        (error
         (push (cons sym (error-message-string err)) failed))))
    (cons (nreverse installed) (nreverse failed))))

(defun egfx-install--package-desc (sym table)
  "Return first `package-desc' for SYM in alist TABLE, or nil."
  (car (cdr (assq sym table))))

(defun egfx-install--version-string (desc)
  "Return version string for `package-desc' DESC, or nil."
  (when (package-desc-p desc)
    (package-version-join (package-desc-version desc))))

(defun egfx-install--target-installed-p (sym)
  "Return non-nil when Emacs GFX target SYM is installed via `package.el'."
  (and (package-installed-p sym) t))

(defun egfx-install--read-target (prompt &optional only-installed)
  "Prompt interactively for an Emacs GFX package symbol with grouped labels."
  (let* ((items (cl-remove-if-not
                 (lambda (entry)
                   (or (not only-installed)
                       (egfx-install--target-installed-p (car entry))))
                 egfx-package-catalog))
         (_ (unless items
              (user-error "No installed Emacs GFX packages found")))
         (alist
          (mapcar (lambda (entry)
                    (let* ((sym (car entry))
                           (sp (cdr entry))
                           (label (format "%-14s [%s] %s"
                                          (symbol-name sym)
                                          (plist-get sp :group)
                                          (plist-get sp :summary))))
                      (cons label sym)))
                  items))
         (default-label (car (cl-find 'egfx-browser alist :key #'cdr)))
         (choice (completing-read prompt alist nil t nil nil default-label)))
    (cdr (assoc choice alist))))

(defun egfx-install-status (&optional package)
  "Return installation and native-module status for PACKAGE or all targets.
Does not perform network requests.  When PACKAGE is non-nil, returns a single
plist; otherwise returns a list of plists in catalog order."
  (egfx-install--register-archive)
  (let* ((syms (if package
                   (list (egfx-install--validate-package package))
                 (mapcar #'car egfx-package-catalog)))
         (rows
          (mapcar
           (lambda (sym)
             (let* ((spec (cdr (assq sym egfx-package-catalog)))
                    (inst-desc (egfx-install--package-desc sym package-alist))
                    (avail-desc (egfx-install--package-desc sym package-archive-contents))
                    (inst-ver (egfx-install--version-string inst-desc))
                    (avail-ver (egfx-install--version-string avail-desc))
                    (upgrade-p (and inst-desc avail-desc
                                    (version-list-< (package-desc-version inst-desc)
                                                    (package-desc-version avail-desc))
                                    t))
                    (needs-native (and (plist-get spec :native) t))
                    (nat-path (when needs-native
                                (ignore-errors (egfx-native-find-module sym))))
                    (nat-state (cond
                                ((not needs-native) 'n/a)
                                (nat-path 'ready)
                                (t 'missing))))
               (list :package sym
                     :group (plist-get spec :group)
                     :installed inst-ver
                     :available avail-ver
                     :upgrade-p upgrade-p
                     :native nat-state
                     :native-path nat-path
                     :summary (plist-get spec :summary))))
           syms)))
    (if package (car rows) rows)))

(defun egfx-install (&optional package no-open)
  "Install Emacs GFX PACKAGE from the official ELPA archive and open it.
When `egfx-install-auto-native' is non-nil (default), automatically downloads
and verifies prebuilt native dynamic modules for PACKAGE and its dependencies.
When NO-OPEN is non-nil, skips launching PACKAGE's entry command.
Returns the installed package symbol."
  (interactive
   (list (egfx-install--read-target "Install Emacs GFX package: ")
         current-prefix-arg))
  (let* ((sym (egfx-install--validate-package (or package 'egfx-browser)))
         (spec (cdr (assq sym egfx-package-catalog))))
    (egfx-install--register-archive)
    (unless (egfx-install--target-installed-p sym)
      (egfx-install--refresh-archive)
      (unless (assq sym package-archive-contents)
        (user-error "Package %s not found in archive %s"
                    sym (egfx-install--archive-location)))
      (package-install sym))
    (when egfx-install-auto-native
      (let* ((res (egfx-install--sync-native-for (list sym) nil))
             (failed (cdr res)))
        (when failed
          (message "egfx-install: installed %s (native warning: %s)"
                   sym
                   (mapconcat (lambda (f) (format "%s: %s" (car f) (cdr f)))
                              failed "; ")))))
    (unless no-open
      (when-let* ((open-fn (plist-get spec :open)))
        (when (require sym nil t)
          (when (fboundp open-fn)
            (call-interactively open-fn)))))
    sym))

(defun egfx-install-ensure (packages &optional refresh)
  "Declaratively ensure every target in PACKAGES is installed from Emacs GFX.
PACKAGES may be a symbol or list of symbols from `egfx-package-catalog'.
When every target is already installed and REFRESH is nil, performs zero
network requests and returns immediately.  Returns a plist with `:installed',
`:already', `:native-installed', and `:native-failed'."
  (let* ((targets (mapcar #'egfx-install--validate-package
                          (if (listp packages) packages (list packages))))
         (missing nil)
         (already nil))
    (egfx-install--register-archive)
    (dolist (sym targets)
      (if (egfx-install--target-installed-p sym)
          (push sym already)
        (push sym missing)))
    (setq already (nreverse already)
          missing (nreverse missing))
    (if (and (null missing) (not refresh))
        (list :installed nil :already already :native-installed nil :native-failed nil)
      (egfx-install--refresh-archive)
      (let ((installed nil))
        (dolist (sym missing)
          (unless (assq sym package-archive-contents)
            (user-error "Package %s not found in archive %s"
                        sym (egfx-install--archive-location)))
          (package-install sym)
          (push sym installed))
        (let ((nat (if egfx-install-auto-native
                       (egfx-install--sync-native-for targets nil)
                     (cons nil nil))))
          (list :installed (nreverse installed)
                :already already
                :native-installed (car nat)
                :native-failed (cdr nat)))))))

(defun egfx-install--reload-descriptors ()
  "Rebuild `package-alist' cleanly from installed descriptors on disk."
  (setq package-alist nil)
  (package-load-all-descriptors))

(defun egfx-install-update (&optional package)
  "Refresh Emacs GFX archive and upgrade PACKAGE (or all installed targets).
Upgrades installed targets in dependency order, removes superseded old package
directories, and refreshes prebuilt native modules when
`egfx-install-auto-native' is non-nil.  Returns a plist with `:updated',
`:failed', `:native-installed', `:native-failed', and `:restart'."
  (interactive
   (list (when current-prefix-arg
           (egfx-install--read-target "Update Emacs GFX package: " t))))
  (egfx-install--refresh-archive)
  (let* ((targets (if package
                      (cl-remove-if-not
                       #'egfx-install--target-installed-p
                       (egfx-install--dep-closure
                        (egfx-install--validate-package package)))
                    (cl-remove-if-not
                     #'egfx-install--target-installed-p
                     (mapcar #'car egfx-package-catalog))))
         (updated nil)
         (failed nil)
         (restart nil))
    (dolist (sym targets)
      (let ((inst (egfx-install--package-desc sym package-alist))
            (avail (egfx-install--package-desc sym package-archive-contents)))
        (when (and inst avail
                   (version-list-< (package-desc-version inst)
                                   (package-desc-version avail)))
          (condition-case err
              (progn
                (when (featurep sym)
                  (setq restart t))
                (package-install avail)
                (when (and (package-desc-dir inst)
                           (file-exists-p (package-desc-dir inst)))
                  (ignore-errors (package-delete inst t t)))
                (egfx-install--reload-descriptors)
                (push sym updated))
            (error
             (push (cons sym (error-message-string err)) failed))))))
    (setq updated (nreverse updated)
          failed (nreverse failed))
    (let ((nat (if (and egfx-install-auto-native updated)
                   (egfx-install--sync-native-for updated t)
                 (cons nil nil))))
      (message "egfx-install: updated %d package(s)%s%s"
               (length updated)
               (if updated (format " (%s)" (mapconcat #'symbol-name updated ", ")) "")
               (if restart " — restart Emacs to reload updated Lisp" ""))
      (list :updated updated
            :failed failed
            :native-installed (car nat)
            :native-failed (cdr nat)
            :restart restart))))

(defun egfx-install-remove (package &optional no-confirm)
  "Remove installed Emacs GFX PACKAGE while preserving user data and caches.
When NO-CONFIRM is non-nil, skips interactive confirmation."
  (interactive
   (list (egfx-install--read-target "Remove Emacs GFX package: " t)
         current-prefix-arg))
  (egfx-install--register-archive)
  (let* ((sym (egfx-install--validate-package package))
         (descs (cdr (assq sym package-alist))))
    (unless descs
      (user-error "Package %s is not installed via package.el" sym))
    (when (or no-confirm noninteractive
              (y-or-n-p (format "Remove package %s (user data and caches are kept)? " sym)))
      (dolist (d (copy-sequence descs))
        (when (and (package-desc-dir d) (file-exists-p (package-desc-dir d)))
          (package-delete d t)))
      (egfx-install--reload-descriptors)
      (when (boundp 'package-selected-packages)
        (setq package-selected-packages (delq sym package-selected-packages)))
      (message "egfx-install: removed %s" sym)
      t)))

(defun egfx-install--manage-entries ()
  "Build `tabulated-list-entries' for `*EGFX Packages*'."
  (mapcar
   (lambda (row)
     (let* ((sym (plist-get row :package))
            (grp (symbol-name (plist-get row :group)))
            (inst (or (plist-get row :installed) "-"))
            (avail (let ((v (plist-get row :available)))
                     (cond
                      ((and v (plist-get row :upgrade-p))
                       (propertize (concat v " ↑") 'face 'warning))
                      (v v)
                      (t "-"))))
            (nat (pcase (plist-get row :native)
                   ('ready (propertize "ready" 'face 'success))
                   ('missing (propertize "missing" 'face 'warning))
                   (_ (propertize "n/a" 'face 'shadow))))
            (sum (or (plist-get row :summary) "")))
       (list sym (vector (symbol-name sym) grp inst avail nat sum))))
   (egfx-install-status)))

(defun egfx-install--manage-current-package ()
  "Return package symbol at point in `*EGFX Packages*', or signal `user-error'."
  (or (tabulated-list-get-id)
      (user-error "No Emacs GFX package on current line")))

(defun egfx-install--manage-do-install ()
  "Install the Emacs GFX package at point."
  (let ((sym (egfx-install--manage-current-package)))
    (egfx-install sym t)
    (tabulated-list-revert)))

(defun egfx-install--manage-do-native (&optional force)
  "Download and verify prebuilt native module for the package at point."
  (let ((sym (egfx-install--manage-current-package)))
    (if (assq sym egfx-native-release-catalog)
        (egfx-install-native sym force)
      (let ((res (egfx-install--sync-native-for (list sym) force)))
        (message "egfx-install: synced %d native dependency module(s) for %s"
                 (length (car res)) sym)))
    (tabulated-list-revert)))

(defun egfx-install--manage-do-update (all-p)
  "Upgrade package at point, or all installed targets when ALL-P is non-nil."
  (egfx-install-update (unless all-p (egfx-install--manage-current-package)))
  (tabulated-list-revert))

(defun egfx-install--manage-do-remove ()
  "Remove the Emacs GFX package at point."
  (egfx-install-remove (egfx-install--manage-current-package))
  (tabulated-list-revert))

(defun egfx-install--manage-do-open ()
  "Launch the Emacs GFX package at point."
  (let* ((sym (egfx-install--manage-current-package))
         (open-fn (plist-get (cdr (assq sym egfx-package-catalog)) :open)))
    (unless open-fn
      (user-error "%s is a library package without a standalone UI" sym))
    (unless (require sym nil t)
      (user-error "Package %s is not installed (press `i' first)" sym))
    (call-interactively open-fn)))

(defun egfx-install--manage-do-doctor ()
  "Run diagnostics for the package at point (or `egfx-doctor')."
  (let ((sym (ignore-errors (egfx-install--manage-current-package))))
    (cond
     ((and (eq sym 'egfx-browser) (require 'egfx-browser nil t)
           (fboundp 'egfx-browser-doctor))
      (call-interactively #'egfx-browser-doctor))
     ((fboundp 'egfx-doctor)
      (call-interactively #'egfx-doctor))
     (t
      (user-error "No doctor command available")))))

(defun egfx-install--manage-do-refresh ()
  "Refresh the Emacs GFX archive index and redraw `*EGFX Packages*'."
  (ignore-errors (egfx-install--refresh-archive))
  (tabulated-list-revert)
  (message "Refreshed Emacs GFX package catalog"))

(defvar egfx-install--manage-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "i") (lambda () (interactive) (egfx-install--manage-do-install)))
    (define-key map (kbd "RET") (lambda () (interactive) (egfx-install--manage-do-install)))
    (define-key map (kbd "n") (lambda (force) (interactive "P") (egfx-install--manage-do-native force)))
    (define-key map (kbd "u") (lambda () (interactive) (egfx-install--manage-do-update nil)))
    (define-key map (kbd "U") (lambda () (interactive) (egfx-install--manage-do-update t)))
    (define-key map (kbd "d") (lambda () (interactive) (egfx-install--manage-do-remove)))
    (define-key map (kbd "o") (lambda () (interactive) (egfx-install--manage-do-open)))
    (define-key map (kbd "?") (lambda () (interactive) (egfx-install--manage-do-doctor)))
    (define-key map (kbd "g") (lambda () (interactive) (egfx-install--manage-do-refresh)))
    map)
  "Keymap for `egfx-install--manage-mode'.")

(define-derived-mode egfx-install--manage-mode tabulated-list-mode "EGFX-Packages"
  "Major mode for managing Emacs GFX packages and native modules.
Keys: `i' install, `n' native module (`C-u' force), `u' update, `U' update all,
`d' remove, `o' open, `?' doctor, `g' refresh, `q' quit."
  :interactive nil
  :keymap egfx-install--manage-mode-map
  (setq tabulated-list-format
        [("Package" 15 t)
         ("Group" 12 t)
         ("Installed" 10 nil)
         ("Available" 11 nil)
         ("Native" 9 nil)
         ("Summary" 0 nil)])
  (setq tabulated-list-padding 2)
  (setq tabulated-list-entries #'egfx-install--manage-entries)
  (setq-local header-line-format nil)
  (tabulated-list-init-header))

(defun egfx-install-manage ()
  "Open the interactive `*EGFX Packages*' management panel.
Supports installing, upgrading, removing, launching, diagnosing, and syncing
prebuilt native modules for all Emacs GFX packages through `package.el'."
  (interactive)
  (egfx-install--register-archive)
  (let ((buf (get-buffer-create "*EGFX Packages*")))
    (with-current-buffer buf
      (egfx-install--manage-mode)
      (tabulated-list-print t))
    (pop-to-buffer buf)
    (message "EGFX Packages: i install · n native · u/U update · d remove · o open · ? doctor · g refresh")
    buf))

(provide 'egfx-install)
;;; egfx-install.el ends here
