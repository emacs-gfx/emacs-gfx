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
(require 'subr-x)
(require 'url)
(require 'url-parse)
(require 'egfx-core)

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
Uses bundled manifest `urls' in ENTRY first, then falls back to
`egfx-native-module-url'."
  (let* ((manifest-urls
          (cl-remove-if-not
           (lambda (u) (and (stringp u) (not (string-empty-p u))))
           (and entry (cdr (assoc "urls" entry)))))
         (fallback (egfx-native-module-url package platform)))
    (cl-remove-duplicates
     (append manifest-urls (list fallback))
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

(provide 'egfx-install)
;;; egfx-install.el ends here
