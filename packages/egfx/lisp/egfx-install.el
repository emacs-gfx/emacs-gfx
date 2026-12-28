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
(require 'parse-time)
(require 'subr-x)
(require 'tabulated-list)
(require 'url)
(require 'url-parse)
(require 'egfx-core)

(defcustom egfx-install-archive-url "https://emacs-gfx.github.io/packages/"
  "HTTPS URL or local directory path of the `egfx' package archive.
Existing `package-archives' entries and TLS verification policy are preserved."
  :type 'string
  :group 'egfx)

(defcustom egfx-install-auto-native t
  "When non-nil, automatically download and verify prebuilt native modules
during `egfx-install', `egfx-install-ensure', `egfx-install-update', and
when loading a missing or outdated cached module in interactive GUI Emacs."
  :type 'boolean
  :group 'egfx)

(defcustom egfx-install-native-url nil
  "Optional HTTPS base URL or local directory overriding native download URLs.
Useful for mirrors, offline installations, and deterministic test fixtures."
  :type '(choice (const :tag "Use bundled manifest & GitHub Releases" nil)
                 (string :tag "Base URL or local directory"))
  :group 'egfx)

(defcustom egfx-install-native-mirror-url "https://vhkd.top/egfx/native/"
  "Optional HTTPS mirror base URL for prebuilt `emacs-gfx' native modules.
Tried before GitHub Releases when the active `egfx' archive or local Git
checkout `origin' remote uses `vhkd.top', and kept as an automatic fallback
mirror whenever any candidate download URL targets `https://github.com/'."
  :type '(choice (const :tag "Disable mirror fallback" nil)
                 (string :tag "Mirror base URL"))
  :group 'egfx)

(defconst egfx-package-catalog
  '((egfx-browser
     :group application :native t :native-deps (egfx-mesh egfx-browser-host) :open egfx-browser :doctor egfx-browser-doctor :deps (egfx egaf)
     :summary "Cross-platform native WebView browser")
    (egfx-arcade
     :group application :native nil :open egfx-arcade :doctor nil
     :deps (egfx egaf egfx-game egfx-retro egfx-doom egfx-tyrian)
     :summary "Unified Emacs GFX game hub & boutique arcade")
    (egaf-monitor
     :group application :native nil :open egaf-monitor :doctor nil :deps (egfx egaf)
     :summary "Cross-host real-time system & Emacs telemetry monitor")
    (egaf-mesh
     :group application :native nil :open egaf-mesh-sidebar :doctor nil :deps (egfx egaf egfx-mesh)
     :summary "Multi-machine persistent terminal, Dired & web workspace sidebar")
    (egaf-ncm
     :group application :native nil :open egaf-ncm :doctor nil :deps (egfx egaf)
     :summary "Declarative GPU NetEase Cloud Music desktop player")
    (egaf-podcast
     :group application :native nil :open egaf-podcast :doctor nil :deps (egfx egaf)
     :summary "Account-free open-protocol GPU podcast client")
    (egaf-market
     :group application :native nil :open egaf-market :doctor egaf-market-check-env :deps (egfx egaf)
     :summary "Multi-market CN/HK/US & Options F5/F9 research, screener & charting workstation")
    (egfx-retro
     :group engine :native t :open egfx-retro-demo :doctor egfx-retro-doctor :deps (egfx egfx-game)
     :summary "Native libretro multi-system emulator host")
    (egfx-doom
     :group engine :native t :open egfx-doom-play :doctor egfx-doom-doctor :deps (egfx egfx-game)
     :summary "Native Doom / Freedoom 3D FPS engine in Emacs")
    (egfx-tyrian
     :group engine :native t :open egfx-tyrian-play :doctor egfx-tyrian-doctor :deps (egfx egfx-game)
     :summary "Native OpenTyrian vertical shoot-'em-up in Emacs")
    (egfx-bevy
     :group engine :native t :open egfx-bevy-play :doctor nil :deps (egfx egfx-wgpu egfx-game)
     :summary "3D Bevy ECS game (Prism Orbit) & live editor")
    (egfx
     :group framework :native t :open egfx-doctor :doctor egfx-doctor :deps nil
     :summary "Hardware-accelerated canvas & native container host")
    (egaf
     :group framework :native nil :open egaf-monitor :doctor nil :deps (egfx)
     :summary "Emacs Graphical Application Framework (reactive GPU UI & Text-DOM)")
    (egfx-mesh
     :group framework :native t :open egfx-mesh :doctor nil :deps (egfx egaf)
     :summary "Multi-machine persistent GPU terminal, /mesh: VFS & P2P runtime")
    (egfx-audio
     :group framework :native t :open nil :doctor egfx-audio-doctor :deps nil
     :summary "Cross-platform zero-dependency native PCM audio")
    (egfx-wgpu
     :group framework :native t :open nil :doctor egfx-wgpu-doctor :deps (egfx)
     :summary "Hardware WebGPU 2D/3D compute & rendering engine")
    (egfx-game
     :group framework :native nil :open nil :doctor nil :deps (egfx egfx-wgpu egfx-audio)
     :summary "L1 60 Hz 2D sprite/tilemap game framework"))
  "Catalog of official Emacs GFX packages managed by `egfx-install'.")

(defcustom egfx-native-release-catalog
  '((egfx              :module "egfx-core"            :version "3" :repo "emacs-gfx/egfx")
    (egfx-audio        :module "egfx-audio-native"    :version "1" :repo "emacs-gfx/egfx-audio")
    (egfx-wgpu         :module "egfx-wgpu-native"     :version "2" :repo "emacs-gfx/egfx-wgpu")
    (egfx-browser      :module "egfx-browser-webview" :version "2" :repo "emacs-gfx/egfx-browser")
    (egfx-browser-host :module "egfx-browser-host"    :kind binary :version "2" :repo "emacs-gfx/egfx-browser" :root-package egfx-browser)
    (egfx-retro        :module "egfx-retro-native"    :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-doom         :module "egfx-doom-native"     :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-tyrian       :module "egfx-tyrian-native"   :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-bevy         :module "egfx-bevy-native"     :version "1" :repo "emacs-gfx/egfx-games")
    (egfx-mesh         :module "egfx-meshd"           :kind binary :version "1" :repo "emacs-gfx/emacs-gfx"))
  "Catalog of prebuilt `emacs-gfx' native modules for `egfx-install-native'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egfx)

(defvar egfx--native-module-states (make-hash-table :test #'eq)
  "Per-package native module load state table.
Each entry maps a package symbol to a plist:
`(:path PATH :error ERR :failed (FILE . MTIME) :registered BOOL)'.")

(defvar egfx-install--restart-needed nil
  "Non-nil when an update replaced loaded Emacs GFX Lisp or native modules.")

(defvar egfx-install--auto-native-attempted (make-hash-table :test #'eq)
  "Packages for which on-demand `egfx-install-native' was already attempted.")

(defvar egfx-install--auto-native-busy nil
  "Non-nil while an on-demand native module download is in progress.")

(defun egfx-install--maybe-auto-native (package &optional existing-file)
  "Ensure a prebuilt native module for PACKAGE in interactive GUI Emacs.
When EXISTING-FILE is nil (module missing) or points to a cached binary whose
SHA-256 no longer matches the installed `native/manifest.json', attempts a
one-time per-session `egfx-install-native' download before `module-load'.
Local source-built binaries outside `egfx-native-cache-dir' and up-to-date
cached binaries are returned immediately without network requests.
Returns the resolved file path (falling back to EXISTING-FILE on failure),
or nil when unavailable."
  (let* ((sym (if (stringp package) (intern package) package))
         (outdated (and (stringp existing-file)
                        (egfx--native-module-outdated-p sym existing-file))))
    (cond
     ((and (stringp existing-file) (not outdated))
      existing-file)
     ((and (not noninteractive)
           (not egfx-install--auto-native-busy)
           egfx-install-auto-native
           (not (eq egfx-default-backend 'mock))
           (display-graphic-p)
           (assq sym egfx-native-release-catalog)
           (not (gethash sym egfx-install--auto-native-attempted)))
      (puthash sym t egfx-install--auto-native-attempted)
      (let ((egfx-install--auto-native-busy t))
        (condition-case err
            (progn
              (if outdated
                  (message "[egfx] Updating outdated prebuilt native module for `%s'..." sym)
                (message "[egfx] First-run setup: downloading prebuilt native module for `%s'..." sym))
              (egfx-install-native sym))
          (error
           (if outdated
               (message "[egfx] Auto-update of `%s' failed (%s); keeping cached module (run M-x egfx-install-native RET %s later)"
                        sym (error-message-string err) sym)
             (message "[egfx] Auto-download of `%s' failed (%s); run M-x egfx-install-native RET %s"
                      sym (error-message-string err) sym))
           existing-file))))
     (t existing-file))))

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

(defun egfx--native-spec-ext (spec &optional platform)
  "Return file suffix (with leading dot if non-empty) for SPEC on PLATFORM."
  (let ((plat (or platform (egfx-native-platform))))
    (if (eq (plist-get spec :kind) 'binary)
        (if (string-prefix-p "windows-" plat) ".exe" "")
      (cond
       ((string-prefix-p "darwin-" plat) ".dylib")
       ((string-prefix-p "windows-" plat) ".dll")
       (t ".so")))))

(defun egfx--package-root-candidates (package)
  "Return candidate root directories for installed or source PACKAGE.
Skips `.eln' native-comp files, resolves symlinks, and maps `straight.el'
copy-mode `straight/build/<pkg>/' directories to their repository roots so
bundled `native/manifest.json' files are found on Windows without symlinks."
  (let ((name (if (symbolp package) (symbol-name package) package))
        (cands nil))
    (cl-flet ((add (dir)
                (when (and (stringp dir) (not (string-empty-p dir)))
                  (let ((d (file-name-as-directory (expand-file-name dir))))
                    (unless (member d cands)
                      (push d cands))
                    ;; Handle straight.el copy mode (Windows without symlinks).
                    (when (string-match "\\`\\(.*/straight/\\)build/\\([^/]+\\)/\\'" d)
                      (let ((base (match-string 1 d))
                            (pkg-dir (match-string 2 d)))
                        (dolist (sub (list (concat "repos/" pkg-dir)
                                           (concat "repos/emacs-gfx/packages/" pkg-dir)
                                           (concat "repos/emacs-gfx/apps/" pkg-dir)
                                           (concat "repos/emacs-gfx/games/" pkg-dir)))
                          (let ((repo (file-name-as-directory (concat base sub))))
                            (when (and (file-directory-p repo)
                                       (not (member repo cands)))
                              (push repo cands))))))))))
      (dolist (probe (list name (concat name ".el")))
        (when-let* ((lib (ignore-errors (locate-library probe)))
                    ((not (string-suffix-p ".eln" lib))))
          (let ((dir (file-name-directory lib)))
            (add dir)
            (let ((src (expand-file-name (concat name ".el") dir)))
              (when (file-exists-p src)
                (add (file-name-directory (file-truename src)))))
            (add (file-name-directory (file-truename lib)))))))
    (nreverse cands)))

(defun egfx-native-find-module (package &optional explicit-file root-dir)
  "Locate compiled native module or binary for PACKAGE on disk, or return nil.
PACKAGE may be a symbol or string listed in `egfx-native-release-catalog'.
Searches in order:
1. EXPLICIT-FILE (when non-nil and existing).
2. `<ROOT-DIR>/native/<module><ext>' (deriving ROOT-DIR via `locate-library'
   when omitted).
3. `<egfx-native-cache-dir>/<package>/<version>/<module><ext>'."
  (pcase-let* ((`(,sym . ,spec) (egfx--native-package-spec package))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version))
               (ext (egfx--native-spec-ext spec))
               (root-sym (or (plist-get spec :root-package) sym))
               (roots (if root-dir
                          (list root-dir)
                        (egfx--package-root-candidates root-sym)))
               (local-cands
                (mapcar (lambda (r)
                          (expand-file-name (format "native/%s%s" mod ext) r))
                        roots))
               (candidates
                (delq nil
                      (append (list explicit-file)
                              local-cands
                              (list (expand-file-name
                                     (format "%s/%s/%s%s" sym ver mod ext)
                                     (egfx-native-cache-dir)))))))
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
      (let* ((found (egfx-native-find-module sym explicit-file root-dir))
             (file (if (null explicit-file)
                       (or (egfx-install--maybe-auto-native sym found) found)
                     found)))
        (if (not file)
            (plist-put state :error
                       (format "%s.%s not found (run M-x egfx-install-native or build from source)"
                               mod ext))
          (let* ((attrs (file-attributes file))
                 (mtime (and attrs (file-attribute-modification-time attrs)))
                 (failed (plist-get state :failed)))
            (egfx--cleanup-retired-binaries file)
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
               (ext (egfx--native-spec-ext spec plat))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version))
               (repo (plist-get spec :repo))
               (fname (format "%s-v%s-%s%s" mod ver plat ext)))
    (format "https://github.com/%s/releases/download/native-v%s/%s" repo ver fname)))

(defun egfx--cleanup-retired-binaries (dest)
  "Best-effort removal of stale retired `<DEST>.old.*' files."
  (when (and (stringp dest) (not (string-empty-p dest)))
    (let* ((dir (file-name-directory dest))
           (base (file-name-nondirectory dest)))
      (when (and dir (file-directory-p dir) (not (string-empty-p base)))
        (let ((prefix (concat base ".old.")))
          (dolist (name (ignore-errors (directory-files dir nil nil t)))
            (when (string-prefix-p prefix name)
              (ignore-errors (delete-file (expand-file-name name dir))))))))))

(defun egfx--replace-binary-file (src dest)
  "Atomically move staged binary SRC into DEST, handling locked Windows DLLs.
On Windows, an actively loaded `.dll' cannot be overwritten in place, but NTFS
permits renaming it aside before moving the replacement into place."
  (egfx--cleanup-retired-binaries dest)
  (condition-case err
      (rename-file src dest t)
    (file-error
     (if (not (file-exists-p dest))
         (signal (car err) (cdr err))
       (ignore-errors (set-file-modes dest #o755))
       (let ((retired (format "%s.old.%d-%d"
                              dest (emacs-pid)
                              (round (* 1000.0 (float-time))))))
         (condition-case _retire-err
             (progn
               (rename-file dest retired t)
               (condition-case swap-err
                   (progn
                     (rename-file src dest t)
                     (ignore-errors (delete-file retired)))
                 (error
                  (ignore-errors (rename-file retired dest t))
                  (signal (car swap-err) (cdr swap-err)))))
           (error
            (signal (car err) (cdr err))))))))
  dest)

(defun egfx--download-to-file (url dest-file)
  "Download binary URL into temporary or target DEST-FILE and verify non-empty."
  (make-directory (file-name-directory dest-file) t)
  (when (file-exists-p dest-file) (delete-file dest-file))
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
      (copy-file src dest-file t)))
   ((executable-find "curl")
    (let* ((curl (executable-find "curl"))
           (rc (call-process curl nil nil nil
                             "-fsSL" "--retry" "3" "--retry-delay" "2"
                             "--connect-timeout" "15" "--max-time" "180"
                             "-o" dest-file url)))
      (unless (and (integerp rc) (= rc 0))
        (signal 'egfx-error (list (format "Download failed (curl %s): %s" rc url))))))
   (t
    (url-copy-file url dest-file t)))
  (unless (and (file-exists-p dest-file)
               (> (file-attribute-size (file-attributes dest-file)) 0))
    (signal 'egfx-error (list (format "Empty native module download: %s" url))))
  dest-file)

(defun egfx--download-binary (url dest)
  "Download binary URL to DEST using local copy, `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (unwind-protect
        (progn
          (egfx--download-to-file url tmp)
          (egfx--replace-binary-file tmp dest))
      (when (file-exists-p tmp) (ignore-errors (delete-file tmp))))))

(defun egfx--file-sha256 (file)
  "Return lowercase hex SHA-256 digest of FILE on disk."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (downcase (secure-hash 'sha256 (current-buffer)))))

(defun egfx--verify-sha256 (file expected &optional url)
  "Verify FILE matches EXPECTED hex SHA-256 digest when EXPECTED is non-nil.
Optional URL is included in mismatch diagnostics."
  (when (and (stringp expected) (not (string-empty-p expected)))
    (let ((actual (egfx--file-sha256 file)))
      (unless (string= actual (downcase expected))
        (delete-file file)
        (signal 'egfx-error
                (list (format "SHA-256 mismatch for %s%s (got %s, want %s). Update your Lisp package to match the latest GitHub Release or build locally with `make native'"
                              file
                              (if (and (stringp url) (not (string-empty-p url)))
                                  (format " from %s" url)
                                "")
                              actual expected)))))))

(defun egfx--native-sha256-sidecar (file)
  "Return sidecar digest file path associated with cached module FILE."
  (concat file ".sha256"))

(defun egfx--write-native-sha256-sidecar (file upstream-sha disk-sha)
  "Record UPSTREAM-SHA and post-codesign DISK-SHA for FILE."
  (let ((sidecar (egfx--native-sha256-sidecar file)))
    (if (string= (downcase upstream-sha) (downcase disk-sha))
        (when (file-exists-p sidecar)
          (ignore-errors (delete-file sidecar)))
      (let ((coding-system-for-write 'utf-8-unix))
        (with-temp-file sidecar
          (insert (downcase upstream-sha) " " (downcase disk-sha) "\n"))))))

(defun egfx--native-module-matches-sha-p (file want-sha)
  "Return non-nil when on-disk module FILE matches expected WANT-SHA.
Accepts either an exact file SHA-256 match or a verified sidecar mapping from
WANT-SHA to the current post-codesign file digest."
  (when (and (stringp file) (file-exists-p file)
             (stringp want-sha) (not (string-empty-p want-sha)))
    (let ((want (downcase want-sha))
          (disk (egfx--file-sha256 file)))
      (or (string= disk want)
          (let ((sidecar (egfx--native-sha256-sidecar file)))
            (when (file-readable-p sidecar)
              (let* ((parts (split-string
                             (with-temp-buffer
                               (insert-file-contents sidecar)
                               (buffer-string))
                             nil t)))
                (and (= (length parts) 2)
                     (string= (downcase (car parts)) want)
                     (string= (downcase (cadr parts)) disk)))))))))

(defun egfx--native-module-outdated-p (package &optional path)
  "Return non-nil when cached native module for PACKAGE mismatches SHA-256.
Local source-built modules outside `egfx-native-cache-dir' are never flagged."
  (let* ((sym (if (stringp package) (intern package) package))
         (file (or path (ignore-errors (egfx-native-find-module sym))))
         (cache-root (file-name-as-directory (expand-file-name (egfx-native-cache-dir)))))
    (when (and (stringp file)
               (file-exists-p file)
               (file-in-directory-p (expand-file-name file) cache-root))
      (let* ((entry (egfx--manifest-entry sym (egfx-native-platform)))
             (want (and entry (cdr (assoc "sha256" entry)))))
        (when (and (stringp want) (not (string-empty-p want)))
          (not (egfx--native-module-matches-sha-p file want)))))))

(defun egfx--manifest-path-for-package (package)
  "Return readable `native/manifest.json' path for PACKAGE, or nil."
  (cl-some
   (lambda (dir)
     (let ((cand (expand-file-name "native/manifest.json" dir)))
       (and (file-exists-p cand) cand)))
   (egfx--package-root-candidates package)))

(defun egfx--manifest-entry-from-file (mpath want-mod platform &optional allow-first-fallback)
  "Read platform entry for WANT-MOD on PLATFORM from manifest file MPATH."
  (when (and (stringp mpath) (file-exists-p mpath))
    (condition-case nil
        (let* ((json-object-type 'alist)
               (json-array-type 'list)
               (json-key-type 'string)
               (data (json-read-file mpath))
               (mods (cdr (assoc "modules" data)))
               (mod (or (and (stringp want-mod)
                             (cl-find-if (lambda (m)
                                           (equal (cdr (assoc "name" m)) want-mod))
                                         mods))
                        (and allow-first-fallback (car mods))))
               (plats (and mod (cdr (assoc "platforms" mod)))))
          (and plats (cdr (assoc platform plats))))
      (error nil))))

(defun egfx--manifest-entry (package platform)
  "Look up bundled `native/manifest.json' platform entry for PACKAGE on PLATFORM.
Checks PACKAGE's own `native/manifest.json' first, then any installed catalog
package declaring PACKAGE in `:native-deps' (matching by module name)."
  (let* ((sym (if (stringp package) (intern package) package))
         (spec (cdr (assq sym egfx-native-release-catalog)))
         (want-mod (plist-get spec :module)))
    (or (egfx--manifest-entry-from-file
         (egfx--manifest-path-for-package sym) want-mod platform t)
        (cl-some
         (lambda (entry)
           (when (memq sym (plist-get (cdr entry) :native-deps))
             (egfx--manifest-entry-from-file
              (egfx--manifest-path-for-package (car entry)) want-mod platform nil)))
         egfx-package-catalog))))

(defun egfx-install--git-origin-matches-p (dir needle)
  "Return non-nil if DIR's Git `origin' remote URL contains NEEDLE."
  (when-let* ((git-root (and (stringp dir) (locate-dominating-file dir ".git")))
              (git-cfg (expand-file-name ".git/config" git-root)))
    (when (file-regular-p git-cfg)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents git-cfg)
            (goto-char (point-min))
            (when (re-search-forward "^\\[remote \"origin\"\\]" nil t)
              (let ((section-end (save-excursion
                                   (if (re-search-forward "^\\[" nil t)
                                       (match-beginning 0)
                                     (point-max)))))
                (re-search-forward (regexp-quote needle) section-end t))))
        (error nil)))))

(defun egfx-install--prefer-domestic-mirror-p (package)
  "Return non-nil if PACKAGE or active `egfx' archive uses `vhkd.top'."
  (let ((arch (ignore-errors (egfx-install--archive-location))))
    (or (and (stringp arch) (string-search "vhkd.top" arch))
        (cl-some (lambda (dir)
                   (egfx-install--git-origin-matches-p dir "vhkd.top"))
                 (egfx--package-root-candidates package)))))

(defun egfx--native-candidate-urls (package platform &optional entry)
  "Return ordered mirror download URLs for PACKAGE on PLATFORM.
Honors `egfx-install-native-url' override first when set, then uses bundled
manifest `urls' in ENTRY, and finally falls back to `egfx-native-module-url'.
When any candidate targets `https://github.com/' and
`egfx-install-native-mirror-url' is configured, includes the mirror URL
ahead of GitHub for `vhkd.top' installs or as a trailing fallback otherwise."
  (pcase-let* ((`(,_sym . ,spec) (egfx--native-package-spec package))
               (ext (egfx--native-spec-ext spec platform))
               (fname (format "%s-v%s-%s%s"
                              (plist-get spec :module)
                              (plist-get spec :version)
                              platform ext))
               (override-url
                (when (and (stringp egfx-install-native-url)
                           (not (string-empty-p (string-trim egfx-install-native-url))))
                  (let ((base (string-trim egfx-install-native-url)))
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
               (fallback (egfx-native-module-url package platform))
               (has-github-p
                (cl-some (lambda (u)
                           (and (stringp u)
                                (string-prefix-p "https://github.com/" u)))
                         (append manifest-urls (list fallback))))
               (mirror-url
                (when (and has-github-p
                           (stringp egfx-install-native-mirror-url)
                           (not (string-empty-p (string-trim egfx-install-native-mirror-url))))
                  (concat (string-remove-suffix "/" (string-trim egfx-install-native-mirror-url))
                          "/" fname)))
               (ordered
                (if (and mirror-url (egfx-install--prefer-domestic-mirror-p package))
                    (append (list override-url mirror-url) manifest-urls (list fallback))
                  (append (list override-url) manifest-urls (list fallback mirror-url)))))
    (cl-remove-duplicates (delq nil ordered) :test #'equal :from-end t)))

(defun egfx-install--native-cache-path (package)
  "Return canonical prebuilt native module/binary cache path for PACKAGE."
  (pcase-let* ((`(,sym . ,spec) (egfx--native-package-spec package))
               (ext (egfx--native-spec-ext spec))
               (mod (plist-get spec :module))
               (ver (plist-get spec :version)))
    (expand-file-name
     (format "%s/%s/%s%s" sym ver mod ext)
     (egfx-native-cache-dir))))

(defun egfx-install-native (package &optional force expected-sha256)
  "Download and install the prebuilt native dynamic module for PACKAGE.
When FORCE is non-nil (or with prefix arg), re-download even if cached.
Cached binaries whose SHA-256 differs from the bundled manifest are refreshed
automatically even without FORCE.  Tries mirror URLs from PACKAGE's bundled
`native/manifest.json' in order before falling back to `egfx-native-module-url'.
Optional EXPECTED-SHA256 overrides any digest found in the manifest.  Returns
installed module file path."
  (interactive
   (list (intern (completing-read
                  "Install prebuilt native module: "
                  (mapcar (lambda (e) (symbol-name (car e))) egfx-native-release-catalog)
                  nil t))
         current-prefix-arg))
  (pcase-let* ((`(,sym . ,_spec) (egfx--native-package-spec package))
               (plat (egfx-native-platform))
               (dest (egfx-install--native-cache-path sym))
               (entry (egfx--manifest-entry sym plat))
               (want-sha (or expected-sha256 (and entry (cdr (assoc "sha256" entry)))))
               (cache-valid-p
                (and (not force)
                     (file-exists-p dest)
                     (or (not (and (stringp want-sha) (not (string-empty-p want-sha))))
                         (egfx--native-module-matches-sha-p dest want-sha)))))
    (if cache-valid-p
        (progn
          (message "egfx: %s already cached at %s" sym dest)
          dest)
      (let* ((urls (egfx--native-candidate-urls sym plat entry))
             (tmp (concat dest ".part"))
             (downloaded nil)
             (last-err nil))
        (unwind-protect
            (progn
              (dolist (url urls)
                (unless downloaded
                  (message "egfx: downloading prebuilt %s from %s..." sym url)
                  (condition-case err
                      (progn
                        (egfx--download-to-file url tmp)
                        (egfx--verify-sha256 tmp want-sha url)
                        (setq downloaded t))
                    (error
                     (when (file-exists-p tmp) (ignore-errors (delete-file tmp)))
                     (setq last-err err)))))
              (unless downloaded
                (if last-err
                    (signal (car last-err) (cdr last-err))
                  (signal 'egfx-error
                          (list (format "No download URLs available for %s" sym)))))
              (let ((upstream-sha (egfx--file-sha256 tmp)))
                (set-file-modes tmp #o755)
                (when (and (eq system-type 'darwin) (executable-find "codesign"))
                  (unless (eql 0 (call-process "codesign" nil nil nil "-v" tmp))
                    (call-process "codesign" nil nil nil "--force" "--sign" "-" tmp)))
                (let ((disk-sha (egfx--file-sha256 tmp)))
                  (egfx--replace-binary-file tmp dest)
                  (egfx--write-native-sha256-sidecar dest upstream-sha disk-sha))))
          (when (file-exists-p tmp) (ignore-errors (delete-file tmp))))
        (when-let* ((state (gethash sym egfx--native-module-states)))
          (when (plist-get state :path)
            (setq egfx-install--restart-needed t))
          (plist-put state :failed nil)
          (plist-put state :error nil))
        (message "egfx: installed %s -> %s%s"
                 sym dest
                 (if (and-let* ((st (gethash sym egfx--native-module-states)))
                       (plist-get st :path))
                     " (restart Emacs to load updated native module)"
                   ""))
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

(defconst egfx-install--default-archive-url "https://emacs-gfx.github.io/packages/"
  "Default `egfx' package archive URL.")

(defvar egfx-install--busy nil
  "Non-nil while an `egfx-install' operation is running.")

(defvar egfx-install--manifest-cache nil
  "Cached archive `manifest.json' metadata alist keyed by package symbol.")

(defvar egfx-install--manifest-source nil
  "Key `(LOCATION . CACHE-FILE)' describing `egfx-install--manifest-cache'.")

(defvar egfx-install--manifest-mtime nil
  "Modification time of the file backing `egfx-install--manifest-cache'.")

(defvar egfx-install--manifest-sync-gen 0
  "Monotonic generation counter preventing stale async manifest writes.")

(defvar egfx-install--manifest-sync-in-flight nil
  "Target key `(LOCATION . CACHE-FILE)' while an async manifest fetch runs.")

(defconst egfx-install--group-labels
  '((application . "Application")
    (engine . "Game Engine")
    (framework . "Framework"))
  "Full display labels for `egfx-package-catalog' groups, in display order.")

(defconst egfx-install--group-short-labels
  '((application . "App")
    (engine . "Engine")
    (framework . "Core"))
  "Compact display labels for narrow `*EGFX Packages*' viewports.")

(defconst egfx-install--group-descriptions
  '((application . "Standalone end-user applications")
    (engine . "Playable native game engines & backends (also launched via egfx-arcade)")
    (framework . "Core libraries & frameworks (installed automatically as dependencies)"))
  "Hover tooltip descriptions for `egfx-package-catalog' groups.")

(defun egfx-install--archive-location ()
  "Return normalized `package-archives' URL or directory for Emacs GFX."
  (let* ((raw (string-trim (or egfx-install-archive-url
                               egfx-install--default-archive-url)))
         (custom-p (and (not (string-empty-p raw))
                        (not (equal raw egfx-install--default-archive-url))))
         (chosen (if custom-p
                     raw
                   (or (cdr (assoc "egfx" package-archives)) raw))))
    (if (string-match-p "\\`https?://" chosen)
        (if (string-suffix-p "/" chosen) chosen (concat chosen "/"))
      (file-name-as-directory (expand-file-name chosen)))))

(defun egfx-install--register-archive ()
  "Register the `egfx' `package.el' archive locally without network."
  (let* ((loc (egfx-install--archive-location))
         (existing (assoc "egfx" package-archives)))
    (if existing
        (setcdr existing loc)
      (setq package-archives (append package-archives (list (cons "egfx" loc)))))
    (unless package--initialized
      (package-initialize))
    (unless (assq 'egfx package-archive-contents)
      (ignore-errors (package-read-all-archive-contents)))
    loc))

(defun egfx-install--manifest-cache-file ()
  "Return local cache path for the `egfx' archive `manifest.json'."
  (expand-file-name "archives/egfx/manifest.json" package-user-dir))

(defun egfx-install--parse-manifest-file (file)
  "Parse `manifest.json' FILE into an alist keyed by package symbol, or nil."
  (when (and (stringp file) (file-readable-p file))
    (condition-case nil
        (let* ((json-object-type 'alist)
               (json-array-type 'list)
               (json-key-type 'string)
               (data (json-read-file file))
               (pkgs (and (listp data) (cdr (assoc "packages" data))))
               (out nil))
          (dolist (rec pkgs)
            (when (listp rec)
              (let ((name (cdr (assoc "name" rec))))
                (when (and (stringp name) (not (string-empty-p name)))
                  (push (cons (intern name)
                              (list :version (cdr (assoc "version" rec))
                                    :updated (cdr (assoc "updated" rec))
                                    :commit (cdr (assoc "commit" rec))
                                    :sha256 (cdr (assoc "sha256" rec))))
                        out)))))
          (nreverse out))
      (error nil))))

(defun egfx-install--apply-manifest-cache (loc cache-file parsed)
  "Update in-memory manifest cache for LOC and CACHE-FILE with PARSED."
  (when parsed
    (let* ((backing (if (string-match-p "\\`https?://" loc)
                        cache-file
                      (expand-file-name "manifest.json" loc)))
           (attrs (and (file-exists-p backing) (file-attributes backing))))
      (setq egfx-install--manifest-cache parsed
            egfx-install--manifest-source (cons loc cache-file)
            egfx-install--manifest-mtime
            (and attrs (file-attribute-modification-time attrs)))))
  parsed)

(defun egfx-install--sync-manifest (loc)
  "Fetch or read `manifest.json' from archive location LOC into local cache.
Failures are ignored so `package.el' operations stay resilient offline."
  (setq egfx-install--manifest-sync-gen (1+ egfx-install--manifest-sync-gen))
  (let* ((cache-file (egfx-install--manifest-cache-file))
         (parsed nil))
    (condition-case nil
        (if (string-match-p "\\`https?://" loc)
            (let* ((url (concat (string-remove-suffix "/" loc) "/manifest.json"))
                   (tmp (concat cache-file ".part")))
              (make-directory (file-name-directory cache-file) t)
              (when (file-exists-p tmp) (delete-file tmp))
              (unwind-protect
                  (progn
                    (cond
                     ((executable-find "curl")
                      (let ((rc (call-process (executable-find "curl") nil nil nil
                                              "-fsSL" "--connect-timeout" "8"
                                              "--max-time" "15" "-o" tmp url)))
                        (when (and (integerp rc) (= rc 0))
                          (setq parsed (egfx-install--parse-manifest-file tmp)))))
                     (t
                      (let ((buf (url-retrieve-synchronously url t t 5)))
                        (when (buffer-live-p buf)
                          (unwind-protect
                              (with-current-buffer buf
                                (goto-char (point-min))
                                (when (re-search-forward "\r?\n\r?\n" nil t)
                                  (let ((coding-system-for-write 'utf-8-unix))
                                    (write-region (point) (point-max) tmp nil 'silent))
                                  (setq parsed (egfx-install--parse-manifest-file tmp))))
                            (kill-buffer buf))))))
                    (when parsed
                      (rename-file tmp cache-file t)))
                (when (file-exists-p tmp) (delete-file tmp))))
          (let ((src (expand-file-name "manifest.json" loc)))
            (when (file-readable-p src)
              (setq parsed (egfx-install--parse-manifest-file src))
              (when parsed
                (make-directory (file-name-directory cache-file) t)
                (copy-file src cache-file t)))))
      (error nil))
    (egfx-install--apply-manifest-cache loc cache-file parsed)))

(defun egfx-install--manifest-needs-sync-p ()
  "Return non-nil when remote archive `manifest.json' cache is missing or stale.
Detects three cases without network I/O: missing/unreadable manifest cache,
`archives/egfx/archive-contents' newer than `manifest.json' (e.g. after plain
`package-refresh-contents'), or any package whose available version differs
from its cached manifest version."
  (let ((loc (egfx-install--archive-location)))
    (when (and (stringp loc) (string-match-p "\\`https?://" loc))
      (let* ((cache-file (egfx-install--manifest-cache-file))
             (ac-file (expand-file-name "archives/egfx/archive-contents" package-user-dir))
             (cache-attrs (and (file-exists-p cache-file) (file-attributes cache-file)))
             (ac-attrs (and (file-exists-p ac-file) (file-attributes ac-file))))
        (or (null cache-attrs)
            (progn
              ;; Prime in-memory cache from disk if needed.
              (egfx-install--manifest-package (caar egfx-package-catalog))
              (null egfx-install--manifest-cache))
            (and ac-attrs
                 (time-less-p (file-attribute-modification-time cache-attrs)
                              (file-attribute-modification-time ac-attrs)))
            (cl-some
             (lambda (entry)
               (let* ((sym (car entry))
                      (avail-ver (egfx-install--version-string
                                  (egfx-install--archive-desc sym)))
                      (rec (egfx-install--manifest-package sym)))
                 (and avail-ver
                      (or (null rec)
                          (not (equal (plist-get rec :version) avail-ver))
                          (null (plist-get rec :updated))))))
             egfx-package-catalog))))))

(defun egfx-install--sync-manifest-async (loc &optional callback)
  "Asynchronously fetch `manifest.json' from LOC into local cache.
Calls CALLBACK with the parsed manifest alist on success (or nil on failure).
Returns non-nil when a fetch was started or completed synchronously."
  (if (not (and (stringp loc) (string-match-p "\\`https?://" loc)))
      (let ((parsed (egfx-install--sync-manifest loc)))
        (when (functionp callback)
          (funcall callback parsed))
        t)
    (let* ((cache-file (egfx-install--manifest-cache-file))
           (key (cons loc cache-file)))
      (unless (equal egfx-install--manifest-sync-in-flight key)
        (setq egfx-install--manifest-sync-gen (1+ egfx-install--manifest-sync-gen)
              egfx-install--manifest-sync-in-flight key)
        (let* ((gen egfx-install--manifest-sync-gen)
               (url (concat (string-remove-suffix "/" loc) "/manifest.json"))
               (tmp (format "%s.async-%d.part" cache-file gen))
               (curl (executable-find "curl"))
               (finish
                (lambda (ok)
                  (when (equal egfx-install--manifest-sync-in-flight key)
                    (setq egfx-install--manifest-sync-in-flight nil))
                  (let ((parsed nil))
                    (unwind-protect
                        (when (and ok
                                   (= gen egfx-install--manifest-sync-gen)
                                   (file-readable-p tmp))
                          (setq parsed (egfx-install--parse-manifest-file tmp))
                          (when parsed
                            (make-directory (file-name-directory cache-file) t)
                            (rename-file tmp cache-file t)
                            (egfx-install--apply-manifest-cache loc cache-file parsed)))
                      (when (file-exists-p tmp)
                        (ignore-errors (delete-file tmp))))
                    (when (functionp callback)
                      (funcall callback parsed))))))
          (condition-case nil
              (progn
                (make-directory (file-name-directory cache-file) t)
                (when (file-exists-p tmp) (delete-file tmp))
                (if curl
                    (make-process
                     :name "egfx-manifest-sync"
                     :buffer nil
                     :command (list curl "-fsSL" "--connect-timeout" "8"
                                    "--max-time" "15" "-o" tmp url)
                     :noquery t
                     :connection-type 'pipe
                     :sentinel
                     (lambda (proc _event)
                       (when (memq (process-status proc) '(exit signal))
                         (funcall finish (and (eq (process-status proc) 'exit)
                                              (= (process-exit-status proc) 0))))))
                  (url-retrieve
                   url
                   (lambda (status)
                     (let ((buf (current-buffer))
                           (ok nil))
                       (unwind-protect
                           (unless (plist-get status :error)
                             (goto-char (point-min))
                             (when (re-search-forward "\r?\n\r?\n" nil t)
                               (let ((coding-system-for-write 'utf-8-unix))
                                 (write-region (point) (point-max) tmp nil 'silent))
                               (setq ok t)))
                         (when (buffer-live-p buf)
                           (kill-buffer buf)))
                       (funcall finish ok)))
                   nil t t))
                t)
            (error
             (funcall finish nil)
             nil)))))))

(defun egfx-install--manifest-package (sym)
  "Return cached archive manifest metadata plist for SYM without network access."
  (let* ((loc (egfx-install--archive-location))
         (cache-file (egfx-install--manifest-cache-file))
         (source-key (cons loc cache-file))
         (backing (if (string-match-p "\\`https?://" loc)
                      cache-file
                    (let ((direct (expand-file-name "manifest.json" loc)))
                      (if (file-readable-p direct) direct cache-file))))
         (attrs (and (file-exists-p backing) (file-attributes backing)))
         (mtime (and attrs (file-attribute-modification-time attrs))))
    (unless (and (equal egfx-install--manifest-source source-key)
                 (equal egfx-install--manifest-mtime mtime))
      (setq egfx-install--manifest-source source-key
            egfx-install--manifest-mtime mtime
            egfx-install--manifest-cache (and mtime (egfx-install--parse-manifest-file backing))))
    (cdr (assq sym egfx-install--manifest-cache))))

(defun egfx-install--parse-iso-time (stamp)
  "Parse ISO 8601 timestamp string STAMP into an Emacs time value, or nil."
  (when (and (stringp stamp) (not (string-empty-p stamp)))
    (ignore-errors (parse-iso8601-time-string stamp))))

(defun egfx-install--format-updated (stamp &optional with-time)
  "Format ISO 8601 STAMP in local time, or `—' when absent.
When WITH-TIME is non-nil, formats as `YYYY-MM-DD HH:MM'; else `YYYY-MM-DD'."
  (let ((parsed (egfx-install--parse-iso-time stamp)))
    (cond
     (parsed
      (format-time-string (if with-time "%Y-%m-%d %H:%M" "%Y-%m-%d") parsed))
     ((and with-time (stringp stamp)
           (string-match "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[T ]\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)"
                         stamp))
      (format "%s %s" (match-string 1 stamp) (match-string 2 stamp)))
     ((and (stringp stamp)
           (string-match "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" stamp))
      (match-string 1 stamp))
     (t "—"))))

(defun egfx-install--format-updated-tooltip (stamp &optional commit)
  "Format human-readable tooltip text for archive timestamp STAMP and COMMIT."
  (let* ((parsed (egfx-install--parse-iso-time stamp))
         (when-str (cond
                    (parsed (format-time-string "%Y-%m-%d %H:%M %Z" parsed))
                    ((and (stringp stamp) (not (string-empty-p stamp))) stamp)
                    (t nil)))
         (parts nil))
    (when when-str
      (push (format "Updated: %s" when-str) parts))
    (when (and (stringp commit) (not (string-empty-p commit)))
      (push (format "Commit: %s" (substring commit 0 (min 12 (length commit)))) parts))
    (when parts
      (mapconcat #'identity (nreverse parts) "\n"))))

(defun egfx-install--refresh-archive ()
  "Refresh only the Emacs GFX archive index without clobbering other repos."
  (let ((loc (egfx-install--register-archive)))
    (let ((package-archives (list (cons "egfx" loc))))
      (package-refresh-contents))
    ;; Re-read cached archive files for all registered archives (zero network)
    ;; so `gnu', `melpa', `nongnu', and `etaf' stay populated in memory.
    (when (> (length package-archives) 1)
      (ignore-errors (package-read-all-archive-contents)))
    (egfx-install--sync-manifest loc)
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

(defun egfx-install--dep-order (packages)
  "Return PACKAGES and their catalog dependencies in topological order.
Dependencies always appear before packages that depend on them."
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
      (dolist (p packages)
        (when (assq p egfx-package-catalog)
          (visit p))))
    (nreverse out)))

(defun egfx-install--dep-closure (package)
  "Return ordered dependency closure of PACKAGE (dependencies before target)."
  (egfx-install--dep-order (list package)))

(defun egfx-install--native-targets (packages)
  "Return ordered native release targets for PACKAGES and their native deps."
  (let ((targets nil))
    (dolist (pkg packages)
      (dolist (dep (egfx-install--dep-closure pkg))
        (when (and (assq dep egfx-native-release-catalog)
                   (not (memq dep targets)))
          (push dep targets))
        (dolist (nd (plist-get (cdr (assq dep egfx-package-catalog)) :native-deps))
          (when (and (assq nd egfx-native-release-catalog)
                     (not (memq nd targets)))
            (push nd targets)))))
    (nreverse targets)))

(defun egfx-install--sync-native-for (packages &optional force only-needed)
  "Install prebuilt native modules for PACKAGES and their `egfx' dependencies.
When ONLY-NEEDED is non-nil and FORCE is nil, skips cached modules whose
SHA-256 already matches the manifest.  Returns `(INSTALLED . FAILED)'."
  (let ((targets (egfx-install--native-targets packages))
        (installed nil)
        (failed nil))
    (dolist (sym targets)
      (let* ((existing (and only-needed (not force)
                            (ignore-errors (egfx-native-find-module sym))))
             (skip-p (and existing
                          (not (egfx--native-module-outdated-p sym existing)))))
        (unless skip-p
          (condition-case err
              (push (cons sym (egfx-install-native sym force)) installed)
            (error
             (push (cons sym (error-message-string err)) failed))))))
    (cons (nreverse installed) (nreverse failed))))

(defun egfx-install--live-descs (sym)
  "Return live installed `package-desc' list for SYM from `package-alist'."
  (cl-remove-if
   (lambda (desc)
     (let ((dir (and (package-desc-p desc) (package-desc-dir desc))))
       (and (stringp dir) (not (file-directory-p dir)))))
   (cdr (assq sym package-alist))))

(defun egfx-install--newest-installed-desc (sym)
  "Return highest-version live `package-desc' for SYM, or nil."
  (when-let* ((descs (egfx-install--live-descs sym)))
    (cl-reduce (lambda (a b)
                 (if (version-list-< (package-desc-version a)
                                     (package-desc-version b))
                     b a))
               descs)))

(defun egfx-install--archive-desc (sym)
  "Return archive `package-desc' for SYM, preferring the `egfx' archive."
  (let ((descs (cdr (assq sym package-archive-contents))))
    (or (cl-find "egfx" descs :key #'package-desc-archive :test #'equal)
        (car descs))))

(defun egfx-install--version-string (desc)
  "Return version string for `package-desc' DESC, or nil."
  (when (package-desc-p desc)
    (package-version-join (package-desc-version desc))))

(defun egfx-install--target-installed-p (sym)
  "Return non-nil when Emacs GFX target SYM is installed via `package.el'."
  (and (package-installed-p sym) t))

(defun egfx-install--built-in-file-p (file)
  "Return non-nil when FILE belongs to Emacs's own built-in Lisp tree."
  (and (stringp file)
       (let ((dir (or (and (boundp 'lisp-directory) lisp-directory)
                      (expand-file-name "../lisp" data-directory))))
         (file-in-directory-p file (file-name-as-directory dir)))))

(defun egfx-install--source-checkout-file (sym)
  "Return local source checkout file for SYM outside `package-user-dir', or nil."
  (let* ((library (ignore-errors (locate-library (symbol-name sym))))
         (loaded (car (cl-find-if
                       (lambda (entry) (member (cons 'provide sym) (cdr entry)))
                       load-history)))
         (installed (egfx-install--live-descs sym))
         (pdir (and (stringp package-user-dir)
                    (file-name-as-directory (expand-file-name package-user-dir)))))
    (cl-find-if
     (lambda (file)
       (and (stringp file)
            (not (egfx-install--built-in-file-p file))
            (not (and pdir (file-in-directory-p file pdir)))
            (not (cl-some (lambda (desc)
                            (let ((d (package-desc-dir desc)))
                              (and (stringp d) (file-in-directory-p file d))))
                          installed))))
     (delete-dups (delq nil (list library loaded))))))

(defun egfx-install--check-source (sym)
  "Refuse installing SYM over a preloaded local source checkout."
  (when-let* ((file (egfx-install--source-checkout-file sym)))
    (user-error "%s already comes from %s; keep that checkout or remove its load-path entry and restart before using package.el"
                sym file)))

(defun egfx-install--added-packages (before)
  "Return descriptors added to `package-alist' since snapshot BEFORE."
  (cl-loop for (_ . descs) in package-alist
           append (cl-remove-if
                   (lambda (desc)
                     (cl-find (package-desc-full-name desc) before
                              :key #'package-desc-full-name :test #'equal))
                   descs)))

(defun egfx-install--dependency-names (sym)
  "Return dependency symbols for SYM from archive, installed data, or catalog."
  (let ((desc (or (egfx-install--archive-desc sym)
                  (egfx-install--newest-installed-desc sym))))
    (if desc
        (let ((seen nil)
              (names nil)
              (pending (list desc)))
          (while pending
            (dolist (req (package-desc-reqs (pop pending)))
              (let ((name (car req)))
                (unless (or (eq name 'emacs) (memq name seen))
                  (push name seen)
                  (push name names)
                  (let ((dep (or (egfx-install--archive-desc name)
                                 (egfx-install--newest-installed-desc name))))
                    (when dep (push dep pending)))))))
          (nreverse names))
      (remq sym (egfx-install--dep-closure sym)))))

(defun egfx-install--target-choices (&optional only-installed)
  "Return grouped completion alist of `(LABEL . SYM)' candidates."
  (let ((items (cl-remove-if-not
                (lambda (entry)
                  (or (not only-installed)
                      (egfx-install--target-installed-p (car entry))))
                egfx-package-catalog))
        choices)
    (unless items
      (user-error "No installed Emacs GFX packages found"))
    (dolist (group (mapcar #'car egfx-install--group-labels))
      (dolist (entry (cl-remove-if-not
                      (lambda (e) (eq (plist-get (cdr e) :group) group))
                      items))
        (let* ((sym (car entry))
               (sp (cdr entry))
               (glabel (or (cdr (assq group egfx-install--group-labels))
                           (capitalize (symbol-name group))))
               (label (format "%s — %s (%s)"
                              (symbol-name sym)
                              (plist-get sp :summary)
                              glabel)))
          (push (cons label sym) choices))))
    (nreverse choices)))

(defun egfx-install--read-target (prompt &optional only-installed)
  "Prompt interactively for an Emacs GFX package symbol with grouped labels.
Always passes a pure list of strings to `completing-read' for full
compatibility with Ivy, Vertico, Helm, and built-in completion."
  (let* ((choices (egfx-install--target-choices only-installed))
         (labels (mapcar #'car choices))
         (default-label (or (car (cl-find 'egfx-browser choices :key #'cdr))
                            (car labels)))
         (choice (completing-read prompt labels nil t nil nil default-label)))
    (or (cdr (assoc choice choices))
        (user-error "No Emacs GFX package selected"))))

(defun egfx-install-status (&optional package)
  "Return install, archive, and native-module status for PACKAGE or all targets.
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
                    (inst-desc (egfx-install--newest-installed-desc sym))
                    (avail-desc (egfx-install--archive-desc sym))
                    (manifest-rec (egfx-install--manifest-package sym))
                    (inst-ver (egfx-install--version-string inst-desc))
                    (avail-ver (egfx-install--version-string avail-desc))
                    (updated-at (plist-get manifest-rec :updated))
                    (commit (plist-get manifest-rec :commit))
                    (installed-p (not (null inst-desc)))
                    (source-file (unless installed-p
                                   (egfx-install--source-checkout-file sym)))
                    (upgrade-p (and inst-desc avail-desc
                                    (version-list-< (package-desc-version inst-desc)
                                                    (package-desc-version avail-desc))
                                    t))
                    (needs-native (and (plist-get spec :native) t))
                    (nat-deps (cl-remove-if-not
                               (lambda (d) (assq d egfx-native-release-catalog))
                               (plist-get spec :native-deps)))
                    (nat-path (when needs-native
                                (ignore-errors (egfx-native-find-module sym))))
                    (nat-dep-states
                     (mapcar (lambda (d)
                               (let ((p (ignore-errors (egfx-native-find-module d))))
                                 (cond
                                  ((null p) 'missing)
                                  ((egfx--native-module-outdated-p d p) 'outdated)
                                  (t 'ready))))
                             nat-deps))
                    (nat-outdated (and needs-native
                                       (or (and nat-path
                                                (egfx--native-module-outdated-p sym nat-path))
                                           (memq 'outdated nat-dep-states))))
                    (nat-missing (and needs-native
                                      (or (null nat-path)
                                          (memq 'missing nat-dep-states))))
                    (nat-state (cond
                                ((not needs-native) 'n/a)
                                (nat-outdated 'outdated)
                                (nat-missing 'missing)
                                (t 'ready)))
                    (active-p (or installed-p (not (null source-file))))
                    (runtime (cond
                              ((not active-p) "—")
                              ((eq nat-state 'ready) "Ready · native")
                              ((eq nat-state 'outdated) "Update · native: n")
                              ((eq nat-state 'missing) "Ready · native: n")
                              (t "Ready")))
                    (remedy (cond
                             ((and active-p (eq nat-state 'outdated))
                              "Prebuilt native module is outdated: press `n' or run M-x egfx-install-update.")
                             ((and active-p (eq nat-state 'missing))
                              "Prebuilt native module missing: press `n' or run M-x egfx-install-native."))))
               (list :package sym
                     :group (plist-get spec :group)
                     :installed inst-ver
                     :installed-p installed-p
                     :source-path source-file
                     :available avail-ver
                     :updated updated-at
                     :commit commit
                     :upgrade-p upgrade-p
                     :update upgrade-p
                     :native nat-state
                     :native-path nat-path
                     :runtime runtime
                     :remedy remedy
                     :dependencies (egfx-install--dependency-names sym)
                     :summary (plist-get spec :summary))))
           syms)))
    (if package (car rows) rows)))

(defun egfx-install--open-package (sym)
  "Launch the configured interactive entry command for package SYM."
  (let* ((spec (cdr (assq sym egfx-package-catalog)))
         (open-fn (plist-get spec :open)))
    (when open-fn
      (when (require sym nil t)
        (if (fboundp open-fn)
            (call-interactively open-fn)
          (user-error "Entry command `%s' is not defined by %s" open-fn sym))))))

(defun egfx-install (&optional package no-open)
  "Install Emacs GFX PACKAGE from the `egfx' package archive and open it.
When `egfx-install-auto-native' is non-nil (default), automatically downloads
and verifies prebuilt native dynamic modules for PACKAGE and its dependencies.
When NO-OPEN is non-nil, skips launching PACKAGE's entry command.
Returns the installed package symbol."
  (interactive
   (list (egfx-install--read-target "Install Emacs GFX package: ")
         current-prefix-arg))
  (when egfx-install--busy
    (user-error "An Emacs GFX installation is already running in this Emacs"))
  (let* ((sym (egfx-install--validate-package (or package 'egfx-browser)))
         (egfx-install--busy t)
         (already-p nil))
    (egfx-install--register-archive)
    (if (egfx-install--target-installed-p sym)
        (setq already-p t)
      (egfx-install--check-source sym)
      (message "EGFX: checking the official package archive…")
      (egfx-install--refresh-archive)
      (let* ((desc (egfx-install--archive-desc sym))
             (before (apply #'append (mapcar #'cdr package-alist)))
             (selected (and (boundp 'package-selected-packages)
                            (copy-sequence package-selected-packages))))
        (unless desc
          (user-error "Package %s not found in archive %s"
                      sym (egfx-install--archive-location)))
        (condition-case err
            (progn
              (message "EGFX: installing %s and its dependencies…" sym)
              (package-install desc)
              (unless (package-installed-p sym)
                (error "Package installation did not activate %s" sym))
              (egfx-install--maybe-refresh-quickstart))
          ((error quit)
           (when (boundp 'package-selected-packages)
             (setq package-selected-packages selected))
           (dolist (added (egfx-install--added-packages before))
             (ignore-errors (package-delete added t t)))
           (egfx-install--reload-descriptors)
           (signal (car err) (cdr err))))))
    (let ((nat-failed nil))
      (when egfx-install-auto-native
        (let ((res (egfx-install--sync-native-for (list sym) nil)))
          (setq nat-failed (cdr res))))
      (unless no-open
        (egfx-install--open-package sym))
      (cond
       (nat-failed
        (message "EGFX: %s installed (native warning: %s)"
                 sym
                 (mapconcat (lambda (f) (format "%s: %s" (car f) (cdr f)))
                            nat-failed "; ")))
       (already-p
        (message "EGFX: %s is already installed" sym))
       (t
        (message "EGFX: %s is ready (M-x egfx-install-manage to update or remove)" sym))))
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
          (let ((desc (egfx-install--archive-desc sym)))
            (unless desc
              (user-error "Package %s not found in archive %s"
                          sym (egfx-install--archive-location)))
            (package-install desc)
            (push sym installed)))
        (when installed
          (egfx-install--maybe-refresh-quickstart))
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

(defun egfx-install--maybe-refresh-quickstart ()
  "Refresh `package-quickstart' cache when enabled or already present on disk."
  (when (and (fboundp 'package-quickstart-refresh)
             (or (bound-and-true-p package-quickstart)
                 (and (boundp 'package-quickstart-file)
                      (stringp package-quickstart-file)
                      (file-exists-p package-quickstart-file))))
    (ignore-errors
      (let ((inhibit-message t))
        (package-quickstart-refresh)))))

(defun egfx-install--format-update-summary (report)
  "Format a concise one-line status headline for `egfx-install-update' REPORT."
  (let ((updated (plist-get report :updated))
        (native-updated (mapcar #'car (plist-get report :native-installed)))
        (failed (plist-get report :failed))
        (nat-failed (plist-get report :native-failed))
        (restart (plist-get report :restart)))
    (format "EGFX: %s%s%s%s"
            (cond
             (updated
              (format "updated %s" (mapconcat #'symbol-name updated ", ")))
             (native-updated
              (format "updated native %s" (mapconcat #'symbol-name native-updated ", ")))
             (t "no updates"))
            (if failed (format "; %d failed" (length failed)) "")
            (if nat-failed (format "; %d native failed" (length nat-failed)) "")
            (if restart "; restart Emacs to reload updated packages" ""))))

(defun egfx-install-update (&optional package)
  "Refresh Emacs GFX archive and upgrade PACKAGE (or all installed targets).
Upgrades installed targets in dependency order, removes superseded old package
directories, and refreshes prebuilt native modules when
`egfx-install-auto-native' is non-nil.  Returns a plist with `:updated',
`:failed', `:native-installed', `:native-failed', and `:restart'."
  (interactive
   (list (when current-prefix-arg
           (egfx-install--read-target "Update Emacs GFX package: " t))))
  (egfx-install--register-archive)
  (let* ((sym (when package (egfx-install--validate-package package)))
         (targets (if sym
                      (progn
                        (unless (egfx-install--target-installed-p sym)
                          (user-error "%s is not installed via package.el" sym))
                        (cl-remove-if-not
                         #'egfx-install--target-installed-p
                         (egfx-install--dep-closure sym)))
                    (cl-remove-if-not
                     #'egfx-install--target-installed-p
                     (egfx-install--dep-order
                      (mapcar #'car egfx-package-catalog))))))
    (unless targets
      (user-error "No Emacs GFX packages are installed via package.el"))
    (egfx-install--refresh-archive)
    (let ((updated nil)
          (failed nil)
          (restart nil))
      (dolist (pkg targets)
        (let ((inst (egfx-install--newest-installed-desc pkg))
              (avail (egfx-install--archive-desc pkg)))
          (when (and inst avail
                     (version-list-< (package-desc-version inst)
                                     (package-desc-version avail)))
            (condition-case err
                (progn
                  (when (featurep pkg)
                    (setq restart t
                          egfx-install--restart-needed t))
                  (let ((old-dir (package-desc-dir inst)))
                    (package-install avail)
                    (when (and old-dir (file-exists-p old-dir))
                      (ignore-errors (package-delete inst t t))
                      (let ((old-lisp (expand-file-name "lisp" old-dir)))
                        (setq load-path (delete old-lisp (delete old-dir load-path)))))
                    (egfx-install--reload-descriptors)
                    (when-let* ((new-desc (egfx-install--newest-installed-desc pkg))
                                (new-dir (package-desc-dir new-desc))
                                (new-lisp (expand-file-name "lisp" new-dir)))
                      (when (file-directory-p new-lisp)
                        (add-to-list 'load-path new-lisp))))
                  (push pkg updated))
              (error
               (push (cons pkg (error-message-string err)) failed))))))
      (setq updated (nreverse updated)
            failed (nreverse failed))
      (when updated
        (egfx-install--maybe-refresh-quickstart))
      (let* ((nat (if egfx-install-auto-native
                      (egfx-install--sync-native-for targets nil t)
                    (cons nil nil)))
             (nat-restart
              (cl-some (lambda (pair)
                         (when-let* ((st (gethash (car pair) egfx--native-module-states)))
                           (plist-get st :path)))
                       (car nat)))
             (need-restart (or restart (and nat-restart t)))
             (report (list :updated updated
                           :failed failed
                           :native-installed (car nat)
                           :native-failed (cdr nat)
                           :restart need-restart)))
        (when need-restart
          (setq egfx-install--restart-needed t))
        (message "%s" (egfx-install--format-update-summary report))
        report))))

(defun egfx-install-remove (package &optional no-confirm)
  "Remove installed Emacs GFX PACKAGE while preserving user data and caches.
Refuses removal when another installed package still depends on PACKAGE.
When NO-CONFIRM is non-nil, skips interactive confirmation."
  (interactive
   (list (egfx-install--read-target "Remove Emacs GFX package: " t)
         current-prefix-arg))
  (egfx-install--register-archive)
  (let* ((sym (egfx-install--validate-package package))
         (descs (egfx-install--live-descs sym)))
    (unless descs
      (user-error "Package %s is not installed via package.el" sym))
    (let ((dependents
           (cl-loop for (other . other-descs) in package-alist
                    unless (eq other sym)
                    when (cl-some
                          (lambda (od)
                            (let ((dir (package-desc-dir od)))
                              (and (or (not (stringp dir)) (file-directory-p dir))
                                   (assq sym (package-desc-reqs od)))))
                          other-descs)
                    collect other)))
      (when dependents
        (user-error "Cannot remove %s; still required by %s"
                    sym (mapconcat #'symbol-name dependents ", "))))
    (unless (or no-confirm noninteractive
                (y-or-n-p (format "Remove %s? Package files only; user data and caches stay. " sym)))
      (user-error "Cancelled"))
    (dolist (d (copy-sequence descs))
      (when (and (package-desc-dir d) (file-exists-p (package-desc-dir d)))
        (package-delete d t t)))
    (egfx-install--reload-descriptors)
    (egfx-install--maybe-refresh-quickstart)
    (when (boundp 'package-selected-packages)
      (setq package-selected-packages (delq sym package-selected-packages)))
    (message "EGFX: %s removed. User data and caches were kept." sym)
    t))

;; ---------------------------------------------------------------------------
;; Interactive `*EGFX Packages*' Buffer (1:1 parity with `etaf-install-manage')
;; ---------------------------------------------------------------------------

(defvar egfx-install--manage-width-override nil
  "Internal test override for `*EGFX Packages*' viewport width in columns.")

(defvar-local egfx-install--manage-cache nil
  "Cached status plists for `*EGFX Packages*'.")

(defvar-local egfx-install--manage-layout nil
  "Current responsive column layout plist for `*EGFX Packages*'.")

(defvar-local egfx-install--manage-last-width nil
  "Last viewport column width applied to `*EGFX Packages*'.")

(defvar-local egfx-install--manage-last-status nil
  "Pending status headline set by a manage action for `post-command-hook'.")

(defvar-local egfx-install--manage-suppress-hints nil
  "Non-nil after quitting `*EGFX Packages*' so `post-command-hook' stays silent.")

(defun egfx-install--manage-statuses ()
  "Return cached target status plists for `*EGFX Packages*'."
  (or egfx-install--manage-cache
      (setq egfx-install--manage-cache (egfx-install-status))))

(defun egfx-install--manage-invalidate ()
  "Drop cached target status and reset responsive column widths."
  (setq egfx-install--manage-cache nil
        egfx-install--manage-last-width nil))

(defun egfx-install--manage-window-width (&optional window)
  "Return effective column width for `*EGFX Packages*' in WINDOW."
  (cond
   ((integerp egfx-install--manage-width-override)
    (max 50 egfx-install--manage-width-override))
   (noninteractive 160)
   (t
    (let ((win (or (and (window-live-p window) window)
                   (get-buffer-window (current-buffer))
                   (selected-window))))
      (max 50 (if (window-live-p win) (window-body-width win) (frame-width)))))))

(defun egfx-install--manage-with-tooltip (text tooltip)
  "Return a copy of TEXT with `help-echo' set to TOOLTIP, preserving faces."
  (if (and (stringp tooltip) (not (string-empty-p tooltip)))
      (let ((copy (copy-sequence text)))
        (add-text-properties 0 (length copy) (list 'help-echo tooltip) copy)
        copy)
    text))

(defun egfx-install--manage-fit-list (items sep max-width &optional prefix overflow-sep)
  "Join propertized ITEMS with SEP to fit inside MAX-WIDTH display columns."
  (let* ((pfx (or prefix ""))
         (ov-sep (or overflow-sep sep))
         (full (concat pfx (mapconcat #'identity items sep))))
    (if (<= (string-width full) max-width)
        full
      (let ((total (length items))
            (fitted nil))
        (if (= total 1)
            (let* ((item (car items))
                   (face (get-text-property 0 'face item))
                   (room (max 1 (- max-width (string-width pfx))))
                   (cut (truncate-string-to-width item room nil nil "…")))
              (concat pfx (if face (propertize cut 'face face) cut)))
          (cl-loop for count downfrom (1- total) to 1
                   until fitted
                   do (let* ((head (mapconcat #'identity (cl-subseq items 0 count) sep))
                             (tail (propertize (format "%s+%d" ov-sep (- total count))
                                               'face 'shadow))
                             (cand (concat pfx head tail)))
                        (when (<= (string-width cand) max-width)
                          (setq fitted cand))))
          (or fitted
              (let ((fb (concat pfx (propertize (format "+%d" total) 'face 'shadow))))
                (if (<= (string-width fb) max-width)
                    fb
                  (truncate-string-to-width fb (max 1 max-width) nil nil "…")))))))))

(defun egfx-install--manage-status-text (status mode)
  "Return plain status text for STATUS under density MODE."
  (pcase mode
    ('narrow
     (cond ((plist-get status :update) "↑")
           ((plist-get status :installed-p) "●")
           ((plist-get status :source-path) "●")
           (t "○")))
    ('compact
     (cond ((plist-get status :update) "● Update")
           ((plist-get status :installed-p) "● Installed")
           ((plist-get status :source-path) "● Source")
           (t "○ Available")))
    (_
     (cond ((plist-get status :update) "● Update")
           ((plist-get status :installed-p) "● Installed")
           ((plist-get status :source-path) "● Source")
           (t "● Not installed")))))

(defun egfx-install--manage-group-text (status mode)
  "Return plain group text for STATUS under density MODE."
  (let ((group (plist-get status :group)))
    (if (eq mode 'wide)
        (or (cdr (assq group egfx-install--group-labels))
            (capitalize (symbol-name group)))
      (or (cdr (assq group egfx-install--group-short-labels))
          (capitalize (symbol-name group))))))

(defun egfx-install--manage-version-text (version &optional update)
  "Return plain version display text for VERSION and UPDATE flag."
  (let ((ver (or version "—")))
    (if update (concat ver " ↑") ver)))

(defun egfx-install--manage-compute-layout (statuses total-width)
  "Compute a content-driven responsive column layout for STATUSES in TOTAL-WIDTH."
  (let* ((mode (cond ((>= total-width 112) 'wide)
                     ((>= total-width 86) 'compact)
                     (t 'narrow)))
         (updated-style (cond ((>= total-width 126) 'datetime)
                              ((>= total-width 112) 'date)
                              (t nil)))
         (show-updated (not (null updated-style)))
         (updated-with-time (eq updated-style 'datetime))
         (gutter (if (eq mode 'narrow) 0 1))
         (h-status (if (eq mode 'narrow) "St" "Status"))
         (h-target "Target")
         (h-group (if (eq mode 'wide) "Group" "Grp"))
         (h-inst (if (eq mode 'wide) "Installed" "Inst"))
         (h-avail (if (eq mode 'wide) "Available" "Avail"))
         (h-updated "Updated")
         (h-run (if (eq mode 'narrow) "Run" "Runtime"))
         (h-deps (if (eq mode 'narrow) "Deps" "Depends on"))
         (max-w (lambda (fn floor)
                  (cl-reduce #'max statuses :key fn :initial-value floor)))
         (status-c (funcall max-w
                            (lambda (s)
                              (string-width (egfx-install--manage-status-text s mode)))
                            (string-width h-status)))
         (group-c (funcall max-w
                           (lambda (s)
                             (string-width (egfx-install--manage-group-text s mode)))
                           (string-width h-group)))
         (inst-c (funcall max-w
                          (lambda (s)
                            (string-width (egfx-install--manage-version-text
                                           (plist-get s :installed)
                                           (plist-get s :update))))
                          (string-width h-inst)))
         (avail-c (funcall max-w
                           (lambda (s)
                             (string-width (egfx-install--manage-version-text
                                            (plist-get s :available)
                                            (plist-get s :update))))
                           (string-width h-avail)))
         (updated-c (when show-updated
                      (funcall max-w
                               (lambda (s)
                                 (string-width (egfx-install--format-updated
                                                (plist-get s :updated)
                                                updated-with-time)))
                               (string-width h-updated))))
         (run-nat (funcall max-w
                           (lambda (s) (string-width (or (plist-get s :runtime) "—")))
                           (string-width h-run)))
         (target-nat (funcall max-w
                              (lambda (s)
                                (string-width (format "%s — %s"
                                                      (plist-get s :package)
                                                      (plist-get s :summary))))
                              (string-width h-target)))
         (deps-nat (funcall max-w
                            (lambda (s)
                              (let ((deps (plist-get s :dependencies)))
                                (if deps
                                    (string-width (mapconcat #'symbol-name deps " · "))
                                  1)))
                            (string-width h-deps)))
         (headers (if show-updated
                      (list h-status h-target h-group h-inst h-avail h-updated h-run h-deps)
                    (list h-status h-target h-group h-inst h-avail h-run h-deps)))
         ;; Tabulated-list adds 1 left padding + (N - 1) inter-column spaces + 1 right safety cell.
         (budget (max 48 (- total-width (+ 1 (length headers)))))
         (status-w (+ status-c gutter))
         (group-w (+ group-c gutter))
         (inst-w (+ inst-c gutter))
         (avail-w (+ avail-c gutter))
         (updated-w (if show-updated (+ updated-c gutter) 0))
         (fixed (+ status-w group-w inst-w avail-w updated-w))
         (flex (max 28 (- budget fixed)))
         (run-want (+ run-nat gutter))
         (target-want (+ target-nat gutter))
         (deps-want deps-nat)
         (run-w (min run-want (pcase mode ('narrow 8) ('compact 14) (_ 20))))
         (target-w (min target-want (pcase mode ('narrow 18) ('compact 26) (_ 32))))
         (deps-w (min deps-want (pcase mode ('narrow 10) ('compact 16) (_ 20))))
         (used (+ run-w target-w deps-w)))
    (when (> used flex)
      (let ((over (- used flex)))
        (let ((d (min over (max 0 (- deps-w 6)))))
          (setq deps-w (- deps-w d) over (- over d)))
        (let ((d (min over (max 0 (- target-w 12)))))
          (setq target-w (- target-w d) over (- over d)))
        (let ((d (min over (max 0 (- run-w 5)))))
          (setq run-w (- run-w d) over (- over d)))))
    (let ((extra (max 0 (- flex (+ run-w target-w deps-w)))))
      (when (> extra 0)
        (let ((add (min extra (max 0 (- run-want run-w)))))
          (setq run-w (+ run-w add) extra (- extra add))))
      (when (> extra 0)
        (let* ((t-need (max 0 (- target-want target-w)))
               (t-share (min t-need (ceiling (* extra 0.65))))
               (d-rem (- extra t-share))
               (d-need (max 0 (- deps-want deps-w)))
               (d-add (min d-rem d-need))
               (leftover (- d-rem d-add))
               (t-extra (min (max 0 (- t-need t-share)) leftover)))
          (setq target-w (+ target-w t-share t-extra)
                deps-w (+ deps-w d-add (max 0 (- leftover t-extra)))))))
    (list :mode mode
          :show-updated show-updated
          :updated-style updated-style
          :width total-width
          :gutter gutter
          :headers headers
          :widths (if show-updated
                      (list status-w target-w group-w inst-w avail-w updated-w run-w deps-w)
                    (list status-w target-w group-w inst-w avail-w run-w deps-w))
          :target-max (max 8 (- target-w gutter))
          :runtime-max (max 5 (- run-w gutter))
          :deps-max (max 6 deps-w))))

(defun egfx-install--manage-apply-layout (&optional width)
  "Recompute and apply `tabulated-list-format' for WIDTH in `*EGFX Packages*'."
  (let* ((total-width (or width (egfx-install--manage-window-width)))
         (statuses (egfx-install--manage-statuses))
         (layout (egfx-install--manage-compute-layout statuses total-width))
         (headers (plist-get layout :headers))
         (widths (plist-get layout :widths)))
    (setq egfx-install--manage-layout layout
          egfx-install--manage-last-width total-width
          tabulated-list-format
          (apply #'vector
                 (cl-mapcar (lambda (title w) (list title w t)) headers widths)))
    (tabulated-list-init-header)
    layout))

(defun egfx-install--manage-on-resize (&optional frame-or-window)
  "Refit `*EGFX Packages*' columns when its window width changes."
  (let ((win (cond
              ((windowp frame-or-window) frame-or-window)
              ((framep frame-or-window)
               (get-buffer-window (current-buffer) frame-or-window))
              (t (get-buffer-window (current-buffer))))))
    (when (and (window-live-p win)
               (eq (window-buffer win) (current-buffer)))
      (let ((width (egfx-install--manage-window-width win)))
        (unless (eql width egfx-install--manage-last-width)
          (egfx-install--manage-apply-layout width)
          (tabulated-list-print t))))))

(defun egfx-install--manage-status-cell (status layout)
  "Return the status cell for STATUS under LAYOUT."
  (let* ((mode (plist-get layout :mode))
         (text (egfx-install--manage-status-text status mode))
         (face (cond ((plist-get status :update) 'font-lock-keyword-face)
                     ((plist-get status :installed-p) 'success)
                     ((plist-get status :source-path) 'font-lock-constant-face)
                     (t 'shadow)))
         (tip (cond
               ((plist-get status :update)
                (format "Update available: %s -> %s (press u to update)"
                        (plist-get status :installed)
                        (plist-get status :available)))
               ((plist-get status :installed-p)
                (format "Installed via package.el (%s)" (plist-get status :installed)))
               ((plist-get status :source-path)
                (format "Loaded from local source checkout: %s"
                        (plist-get status :source-path)))
               (t "Not installed (press i to install)"))))
    (egfx-install--manage-with-tooltip (propertize text 'face face) tip)))

(defun egfx-install--manage-target-cell (status layout)
  "Return the target cell for STATUS fitted to LAYOUT with full tooltip."
  (let* ((pkg (symbol-name (plist-get status :package)))
         (summary (or (plist-get status :summary) ""))
         (group (egfx-install--manage-group-text status 'wide))
         (max-w (plist-get layout :target-max))
         (tip (format "%s — %s (%s)" pkg summary group))
         (bold-pkg (propertize pkg 'face 'bold))
         (full (concat bold-pkg " — " (propertize summary 'face 'shadow)))
         (text
          (cond
           ((<= (string-width full) max-w) full)
           ((>= (- max-w (string-width pkg) 3) 4)
            (let ((rem (- max-w (string-width pkg) 3)))
              (concat bold-pkg " — "
                      (propertize (truncate-string-to-width summary rem nil nil "…")
                                  'face 'shadow))))
           ((<= (string-width pkg) max-w) bold-pkg)
           (t (propertize (truncate-string-to-width pkg max-w nil nil "…")
                          'face 'bold)))))
    (egfx-install--manage-with-tooltip text tip)))

(defun egfx-install--manage-group-cell (status layout)
  "Return the group cell for STATUS under LAYOUT."
  (let* ((mode (plist-get layout :mode))
         (group (plist-get status :group))
         (text (egfx-install--manage-group-text status mode))
         (full (egfx-install--manage-group-text status 'wide))
         (desc (cdr (assq group egfx-install--group-descriptions)))
         (tip (if desc
                  (format "Group: %s — %s" full desc)
                (format "Group: %s" full))))
    (egfx-install--manage-with-tooltip text tip)))

(defun egfx-install--manage-version-cell (version &optional update tooltip)
  "Return a version cell for VERSION with UPDATE highlight and TOOLTIP."
  (let* ((ver (or version "—"))
         (text (if update
                   (concat (propertize ver 'face 'font-lock-keyword-face) " ↑")
                 (propertize ver 'face 'shadow))))
    (egfx-install--manage-with-tooltip text tooltip)))

(defun egfx-install--manage-updated-cell (status layout)
  "Return the Updated cell for STATUS under LAYOUT with full tooltip."
  (let* ((stamp (plist-get status :updated))
         (commit (plist-get status :commit))
         (with-time (eq (plist-get layout :updated-style) 'datetime))
         (text (egfx-install--format-updated stamp with-time))
         (tip (or (egfx-install--format-updated-tooltip stamp commit)
                  "Press `g' to refresh archive metadata.")))
    (egfx-install--manage-with-tooltip (propertize text 'face 'shadow) tip)))

(defun egfx-install--manage-available-tooltip (status)
  "Return tooltip string for the Available column of STATUS."
  (let* ((avail (plist-get status :available))
         (updated-tip (egfx-install--format-updated-tooltip
                       (plist-get status :updated)
                       (plist-get status :commit)))
         (parts nil))
    (when avail
      (push (format "Available: %s" avail) parts))
    (when updated-tip
      (push updated-tip parts))
    (when parts
      (mapconcat #'identity (nreverse parts) "\n"))))

(defun egfx-install--manage-runtime-cell (status layout)
  "Return the runtime/native cell for STATUS fitted to LAYOUT with tooltip."
  (let* ((runtime (or (plist-get status :runtime) "—"))
         (remedy (plist-get status :remedy))
         (npath (plist-get status :native-path))
         (max-w (plist-get layout :runtime-max))
         (face (cond ((or (equal runtime "Ready")
                          (equal runtime "Ready · native")) 'success)
                     ((equal runtime "—") 'shadow)
                     (t 'warning)))
         (shown (if (<= (string-width runtime) max-w)
                    runtime
                  (truncate-string-to-width runtime max-w nil nil "…")))
         (tip (cond
               ((and remedy npath)
                (format "%s\n%s\nNative module: %s\nPress ? for full diagnostics."
                        runtime remedy npath))
               (npath (format "%s\nNative module: %s\nPress ? for full diagnostics."
                              runtime npath))
               (remedy (format "%s\n%s\nPress ? for full diagnostics."
                               runtime remedy))
               ((not (equal runtime "—"))
                (format "%s (press ? for diagnostics)" runtime)))))
    (egfx-install--manage-with-tooltip (propertize shown 'face face) tip)))

(defun egfx-install--manage-dependency-cell (status layout)
  "Return the dependency cell for STATUS fitted to LAYOUT with `+N' overflow."
  (let ((deps (plist-get status :dependencies)))
    (if (null deps)
        (propertize "—" 'face 'shadow)
      (let* ((names (mapcar #'symbol-name deps))
             (max-w (plist-get layout :deps-max))
             (tip (format "Depends on (%d): %s"
                          (length names)
                          (mapconcat #'identity names " · ")))
             (items (mapcar (lambda (n) (propertize n 'face 'shadow)) names))
             (sep (propertize " · " 'face 'shadow))
             (text (egfx-install--manage-fit-list items sep max-w nil " · ")))
        (egfx-install--manage-with-tooltip text tip)))))

(defun egfx-install--manage-entries ()
  "Build `tabulated-list-entries' for `*EGFX Packages*'."
  (let* ((layout (or egfx-install--manage-layout
                     (egfx-install--manage-apply-layout)))
         (show-updated (plist-get layout :show-updated)))
    (mapcar
     (lambda (status)
       (let ((c-status (egfx-install--manage-status-cell status layout))
             (c-target (egfx-install--manage-target-cell status layout))
             (c-group (egfx-install--manage-group-cell status layout))
             (c-inst (egfx-install--manage-version-cell (plist-get status :installed)
                                                        (plist-get status :update)))
             (c-avail (egfx-install--manage-version-cell
                       (plist-get status :available)
                       (plist-get status :update)
                       (egfx-install--manage-available-tooltip status)))
             (c-run (egfx-install--manage-runtime-cell status layout))
             (c-deps (egfx-install--manage-dependency-cell status layout)))
         (list (plist-get status :package)
               (if show-updated
                   (vector c-status c-target c-group c-inst c-avail
                           (egfx-install--manage-updated-cell status layout)
                           c-run c-deps)
                 (vector c-status c-target c-group c-inst c-avail c-run c-deps)))))
     (egfx-install--manage-statuses))))

(defconst egfx-install--manage-keys
  '(("i" . "install")
    ("n" . "native")
    ("u" . "update")
    ("U" . "update all")
    ("d" . "remove")
    ("RET" . "open")
    ("?" . "doctor")
    ("g" . "refresh")
    ("l" . "packages")
    ("q" . "quit"))
  "Key-to-action hint pairs shown in the echo area for `*EGFX Packages*'.")

(defvar egfx-install--manage-refresh-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1]
      (lambda ()
        "Refresh the Emacs GFX package archive."
        (interactive)
        (egfx-install--manage-do-refresh)))
    map)
  "Mouse map for the mode line's Refresh button.")

(defun egfx-install--manage-summaries ()
  "Return mode-line summary variants for `*EGFX Packages*', longest first."
  (let* ((statuses (egfx-install--manage-statuses))
         (total (length statuses))
         (updates (cl-count-if (lambda (s) (plist-get s :update)) statuses))
         (egfx-ver (or (egfx-install--version-string
                        (egfx-install--newest-installed-desc 'egfx))
                       "dev"))
         (change (if (> updates 0)
                     (propertize (format " · %d updates available" updates)
                                 'face 'font-lock-keyword-face)
                   " · no updates"))
         (restart (when egfx-install--restart-needed
                    (propertize " · restart required" 'face 'warning))))
    (list (concat (format " EGFX Packages · %d targets · egfx %s" total egfx-ver)
                  change restart)
          (concat (format " %d targets · egfx %s" total egfx-ver) change restart)
          (concat (format " %d targets · egfx %s" total egfx-ver) restart)
          (format " %d targets" total))))

(defun egfx-install--manage-mode-line ()
  "Return the mode line for `*EGFX Packages*' with summary and Refresh button."
  (let* ((button (propertize " Refresh " 'face 'mode-line-highlight
                             'mouse-face 'highlight
                             'keymap egfx-install--manage-refresh-map
                             'help-echo "Refresh Emacs GFX package archive (g)"))
         (summaries (egfx-install--manage-summaries))
         (room (- (window-width) (length button) 1))
         (summary (or (cl-find-if (lambda (text) (<= (length text) room))
                                  summaries)
                      (car (last summaries))))
         (padding (max 1 (- (window-width) (length summary) (length button)))))
    (concat (propertize summary 'face 'mode-line-buffer-id)
            (make-string padding ?\s)
            button)))

(defun egfx-install--manage-format-key-hints (&optional width)
  "Return the formatted keybinding hint string for the echo area."
  (let* ((sep "   ")
         (sep-width (string-width sep))
         (limit (or width (if noninteractive 120 (max 20 (- (frame-width) 2)))))
         (lines nil)
         (line "")
         (line-width 0))
    (dolist (entry egfx-install--manage-keys)
      (let* ((item (concat (propertize (car entry) 'face 'bold)
                           " "
                           (cdr entry)))
             (item-width (string-width item)))
        (cond
         ((= line-width 0)
          (setq line item line-width item-width))
         ((<= (+ line-width sep-width item-width) limit)
          (setq line (concat line sep item)
                line-width (+ line-width sep-width item-width)))
         (t
          (push line lines)
          (setq line item line-width item-width)))))
    (when (> line-width 0)
      (push line lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun egfx-install--manage-echo (&optional headline)
  "Display keybinding hints in the echo area, optionally under HEADLINE."
  (unless noninteractive
    (let ((hints (egfx-install--manage-format-key-hints))
          (message-log-max nil))
      (if (and headline (not (string-empty-p headline)))
          (message "%s\n%s" headline hints)
        (message "%s" hints)))))

(defun egfx-install--manage-post-command ()
  "Keep echo-area key hints visible after commands in `*EGFX Packages*'."
  (let ((pending egfx-install--manage-last-status)
        (suppress egfx-install--manage-suppress-hints))
    (setq egfx-install--manage-last-status nil
          egfx-install--manage-suppress-hints nil)
    (unless (or suppress (active-minibuffer-window))
      (let ((msg (or pending (current-message))))
        (cond
         ((and pending (not (string-empty-p pending)))
          (egfx-install--manage-echo (car (split-string pending "\n"))))
         ((and this-command msg (not (eq this-command 'egfx-install-manage)))
          nil)
         (t
          (egfx-install--manage-echo)))))))

(defun egfx-install--manage-current-package ()
  "Return package symbol at point in `*EGFX Packages*', or signal `user-error'."
  (or (tabulated-list-get-id)
      (user-error "No Emacs GFX package on current line")))

(defun egfx-install--manage-on-revert ()
  "Invalidate cached status and refit columns before reverting `*EGFX Packages*'."
  (egfx-install--manage-invalidate)
  (egfx-install--manage-apply-layout))

(defun egfx-install--manage-reprint (&optional headline)
  "Invalidate cache, refit columns, reprint `*EGFX Packages*', and echo HEADLINE."
  (egfx-install--manage-invalidate)
  (egfx-install--manage-apply-layout)
  (tabulated-list-revert)
  (setq egfx-install--manage-last-status headline)
  (egfx-install--manage-echo headline))

(defun egfx-install--manage-do-install ()
  "Install the Emacs GFX package at point."
  (let ((sym (egfx-install--manage-current-package)))
    (egfx-install sym t)
    (egfx-install--manage-reprint (current-message))))

(defun egfx-install--manage-do-native (&optional force)
  "Download and verify prebuilt native module for the package at point."
  (let ((sym (egfx-install--manage-current-package)))
    (unless (or (egfx-install--target-installed-p sym)
                (egfx-install--source-checkout-file sym))
      (user-error "Install %s first (press `i')" sym))
    (let* ((spec (cdr (assq sym egfx-package-catalog)))
           (has-native-deps (plist-get spec :native-deps)))
      (if (and (assq sym egfx-native-release-catalog)
               (not has-native-deps))
          (egfx-install-native sym force)
        (let ((res (egfx-install--sync-native-for (list sym) force)))
          (message "EGFX: synced %d native module(s) for %s%s"
                   (length (car res)) sym
                   (if (cdr res)
                       (format " (%d failed)" (length (cdr res)))
                     "")))))
    (egfx-install--manage-reprint (current-message))))

(defun egfx-install--manage-do-update (all-p)
  "Upgrade package at point, or all installed targets when ALL-P is non-nil."
  (if all-p
      (when (y-or-n-p "Update all installed Emacs GFX packages? ")
        (let ((report (egfx-install-update nil)))
          (egfx-install--manage-reprint
           (egfx-install--format-update-summary report))))
    (let* ((sym (egfx-install--manage-current-package))
           (report (egfx-install-update sym)))
      (egfx-install--manage-reprint
       (egfx-install--format-update-summary report)))))

(defun egfx-install--manage-do-remove ()
  "Remove the Emacs GFX package at point."
  (let ((sym (egfx-install--manage-current-package)))
    (egfx-install-remove sym)
    (egfx-install--manage-reprint (current-message))))

(defun egfx-install--manage-do-open ()
  "Launch the Emacs GFX package at point."
  (let* ((sym (egfx-install--manage-current-package))
         (open-fn (plist-get (cdr (assq sym egfx-package-catalog)) :open)))
    (unless (or (egfx-install--target-installed-p sym)
                (egfx-install--source-checkout-file sym))
      (user-error "%s is not installed (press `i' to install)" sym))
    (unless open-fn
      (user-error "%s is a library package without a standalone UI" sym))
    (egfx-install--open-package sym)))

(defun egfx-install--manage-do-doctor ()
  "Run diagnostics for the package at point, falling back to `egfx-doctor'."
  (let* ((sym (ignore-errors (egfx-install--manage-current-package)))
         (doc-fn (and sym (plist-get (cdr (assq sym egfx-package-catalog)) :doctor))))
    (cond
     ((and doc-fn (require sym nil t) (fboundp doc-fn))
      (call-interactively doc-fn))
     ((fboundp 'egfx-doctor)
      (call-interactively #'egfx-doctor))
     (t
      (user-error "No doctor command available")))))

(defun egfx-install--manage-do-refresh ()
  "Refresh the Emacs GFX archive index and redraw `*EGFX Packages*'."
  (egfx-install--refresh-archive)
  (let ((headline "EGFX: package archive refreshed"))
    (message "%s" headline)
    (egfx-install--manage-reprint headline)))

(defun egfx-install--manage-list-packages ()
  "Open `list-packages' beside `*EGFX Packages*' without replacing it."
  (let ((display-buffer-overriding-action '((display-buffer-pop-up-window))))
    (list-packages)))

(defun egfx-install--manage-quit ()
  "Quit the `*EGFX Packages*' window cleanly."
  (setq egfx-install--manage-suppress-hints t)
  (quit-window))

(defvar egfx-install--manage-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "i") (lambda () (interactive) (egfx-install--manage-do-install)))
    (define-key map (kbd "n") (lambda (&optional force) (interactive "P") (egfx-install--manage-do-native force)))
    (define-key map (kbd "u") (lambda () (interactive) (egfx-install--manage-do-update nil)))
    (define-key map (kbd "U") (lambda () (interactive) (egfx-install--manage-do-update t)))
    (define-key map (kbd "d") (lambda () (interactive) (egfx-install--manage-do-remove)))
    (define-key map (kbd "RET") (lambda () (interactive) (egfx-install--manage-do-open)))
    (define-key map (kbd "o") (lambda () (interactive) (egfx-install--manage-do-open)))
    (define-key map (kbd "?") (lambda () (interactive) (egfx-install--manage-do-doctor)))
    (define-key map (kbd "g") (lambda () (interactive) (egfx-install--manage-do-refresh)))
    (define-key map (kbd "l") (lambda () (interactive) (egfx-install--manage-list-packages)))
    (define-key map (kbd "q") (lambda () (interactive) (egfx-install--manage-quit)))
    map)
  "Keymap for `egfx-install--manage-mode'.")

(define-derived-mode egfx-install--manage-mode tabulated-list-mode "EGFX Packages"
  "Major mode for managing Emacs GFX packages and native modules.
Keys: `i' install, `n' native module (`C-u' force), `u' update, `U' update all,
`d' remove, `RET' open, `?' doctor, `g' refresh, `l' packages, `q' quit."
  :interactive nil
  :keymap egfx-install--manage-mode-map
  (setq tabulated-list-format
        [("Status" 15 t)
         ("Target" 42 t)
         ("Group" 12 t)
         ("Installed" 10 t)
         ("Available" 10 t)
         ("Updated" 17 t)
         ("Runtime" 18 t)
         ("Depends on" 24 t)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key nil)
  (setq tabulated-list-entries #'egfx-install--manage-entries)
  (add-hook 'tabulated-list-revert-hook #'egfx-install--manage-on-revert nil t)
  (add-hook 'window-size-change-functions #'egfx-install--manage-on-resize nil t)
  (add-hook 'post-command-hook #'egfx-install--manage-post-command nil t)
  (setq-local mode-line-format '(:eval (egfx-install--manage-mode-line)))
  (hl-line-mode 1)
  (tabulated-list-init-header))

(defun egfx-install--manage-maybe-sync-manifest (buf)
  "Asynchronously populate `manifest.json' for `*EGFX Packages*' BUF if stale.
Never blocks UI open; silently repaints BUF in place preserving point once
metadata arrives."
  (when (egfx-install--manifest-needs-sync-p)
    (egfx-install--sync-manifest-async
     (egfx-install--archive-location)
     (lambda (parsed)
       (when (and parsed (buffer-live-p buf))
         (with-current-buffer buf
           (when (derived-mode-p 'egfx-install--manage-mode)
             (egfx-install--manage-invalidate)
             (egfx-install--manage-apply-layout)
             (tabulated-list-print t)
             (force-mode-line-update))))))))

(defun egfx-install-manage ()
  "Open the full-frame `*EGFX Packages*' management panel.
Matches `etaf-install-manage': takes the current frame with responsive
columns, hover tooltips, mode-line summary + Refresh button, and echo-area
keybinding hints (`i' install, `n' native, `u' update, `U' update all,
`d' remove, `RET' open, `?' doctor, `g' refresh, `l' packages, `q' quit)."
  (interactive)
  (egfx-install--register-archive)
  (let ((buf (get-buffer-create "*EGFX Packages*")))
    (delete-other-windows)
    (switch-to-buffer buf)
    (with-current-buffer buf
      (egfx-install--manage-mode)
      (egfx-install--manage-invalidate)
      (egfx-install--manage-apply-layout)
      (tabulated-list-print t)
      (unless (tabulated-list-get-id)
        (goto-char (point-min))))
    (unless noninteractive
      (egfx-install--manage-maybe-sync-manifest buf))
    (egfx-install--manage-echo)
    buf))

(provide 'egfx-install)
;;; egfx-install.el ends here
