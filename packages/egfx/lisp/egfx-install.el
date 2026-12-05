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

(defun egfx-native-cache-dir ()
  "Return user cache root for prebuilt `emacs-gfx' native modules."
  (let ((xdg (getenv "XDG_CACHE_HOME")))
    (expand-file-name
     "emacs-gfx/native"
     (if (and xdg (not (string-empty-p xdg))) xdg (expand-file-name "~/.cache")))))

(defun egfx-native-module-url (package &optional platform)
  "Return official prebuilt release download URL for PACKAGE on PLATFORM."
  (let* ((sym (if (stringp package) (intern package) package))
         (spec (cdr (assq sym egfx-native-release-catalog))))
    (unless spec
      (user-error "Unknown native module package: %S" package))
    (let* ((plat (or platform (egfx-native-platform)))
           (ext (cond
                 ((string-prefix-p "darwin-" plat) ".dylib")
                 ((string-prefix-p "windows-" plat) ".dll")
                 (t ".so")))
           (mod (plist-get spec :module))
           (ver (plist-get spec :version))
           (repo (plist-get spec :repo))
           (fname (format "%s-v%s-%s%s" mod ver plat ext)))
      (format "https://github.com/%s/releases/download/native-v%s/%s" repo ver fname))))

(defun egfx--download-binary (url dest)
  "Download binary URL to DEST using `curl' or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (if-let* ((curl (executable-find "curl")))
              (let ((rc (call-process curl nil nil nil
                                      "-fsSL" "--connect-timeout" "15" "--max-time" "180"
                                      "-o" tmp url)))
                (unless (and (integerp rc) (= rc 0))
                  (signal 'egfx-error (list (format "Download failed (curl %s): %s" rc url)))))
            (url-copy-file url tmp t))
          (unless (and (file-exists-p tmp)
                       (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-error (list (format "Empty native module download: %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp) (delete-file tmp)))))

(defun egfx--verify-sha256 (file expected)
  "Verify FILE matches EXPECTED hex SHA-256 digest when EXPECTED is non-nil."
  (when (and (stringp expected) (not (string-empty-p expected)))
    (let ((actual (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (secure-hash 'sha256 (current-buffer)))))
      (unless (string= (downcase actual) (downcase expected))
        (delete-file file)
        (signal 'egfx-error
                (list (format "SHA-256 mismatch for %s (got %s, want %s)"
                              file actual expected)))))))

(defun egfx--manifest-sha256 (package platform)
  "Look up bundled manifest SHA-256 for PACKAGE on PLATFORM, or nil."
  (let* ((lib (locate-library (symbol-name package)))
         (dir (and lib (not (string-suffix-p ".eln" lib)) (file-name-directory lib)))
         (mpath (and dir (expand-file-name "native/manifest.json" dir))))
    (when (and mpath (file-exists-p mpath))
      (let* ((json-object-type 'alist)
             (json-array-type 'list)
             (json-key-type 'string)
             (data (json-read-file mpath))
             (mods (cdr (assoc "modules" data)))
             (plats (and mods (cdr (assoc "platforms" (car mods)))))
             (entry (and plats (cdr (assoc platform plats)))))
        (and entry (cdr (assoc "sha256" entry)))))))

(defun egfx-install-native (package &optional force expected-sha256)
  "Download and install the prebuilt native dynamic module for PACKAGE.
When FORCE is non-nil (or with prefix arg), re-download even if cached.
Optional EXPECTED-SHA256 overrides any digest found in PACKAGE's bundled
`native/manifest.json'.  Returns installed module file path."
  (interactive
   (list (intern (completing-read
                  "Install prebuilt native module: "
                  (mapcar (lambda (e) (symbol-name (car e))) egfx-native-release-catalog)
                  nil t))
         current-prefix-arg))
  (let* ((sym (if (stringp package) (intern package) package))
         (spec (cdr (assq sym egfx-native-release-catalog))))
    (unless spec
      (user-error "Unknown native package: %S" package))
    (let* ((plat (egfx-native-platform))
           (ext (pcase system-type ('darwin ".dylib") ('windows-nt ".dll") (_ ".so")))
           (mod (plist-get spec :module))
           (ver (plist-get spec :version))
           (dest (expand-file-name
                  (format "%s/%s/%s%s" sym ver mod ext)
                  (egfx-native-cache-dir))))
      (if (and (not force) (file-exists-p dest))
          (progn
            (message "egfx: %s already cached at %s" sym dest)
            dest)
        (let ((url (egfx-native-module-url sym plat))
              (want-sha (or expected-sha256 (egfx--manifest-sha256 sym plat))))
          (message "egfx: downloading prebuilt %s from %s..." sym url)
          (egfx--download-binary url dest)
          (egfx--verify-sha256 dest want-sha)
          (set-file-modes dest #o755)
          (when (and (eq system-type 'darwin) (executable-find "codesign"))
            (call-process "codesign" nil nil nil "--force" "--sign" "-" dest))
          (message "egfx: installed %s -> %s" sym dest)
          dest)))))

(provide 'egfx-install)
;;; egfx-install.el ends here
