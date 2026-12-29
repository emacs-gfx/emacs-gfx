;;; egaf-nodejs.el --- Cross-platform Node.js runtime discovery & managed installer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared zero-config Node.js 18+ runtime layer for EGAF applications
;; (`egaf-market', `egaf-ncm', and third-party EGAF apps).
;;
;; Capabilities:
;; - Exhaustive, platform-correct discovery across Windows (`%USERPROFILE%',
;;   `%LOCALAPPDATA%', `%APPDATA%', `ProgramFiles', Scoop, WinGet, Volta,
;;   nvm-windows, fnm, mise, Chocolatey, MSYS2, and Registry `PATH'), macOS
;;   (Homebrew, Volta, fnm, nvm, mise, asdf), and Linux.
;; - Resilient path sanitization: accepts directory paths (auto-resolving
;;   `node.exe' / `node'), strips surrounding quotes, flags unescaped Windows
;;   backslashes (`\n') and accidental `.mjs' script paths with actionable
;;   diagnostics, and never permanently poisons a cache with negative results.
;; - One-click, non-blocking managed portable Node.js 22 LTS installer shared
;;   across all EGAF apps under `~/.cache/emacs-gfx/runtime/node/' with
;;   multi-mirror fallback, built-in SHA-256 verification, and single-binary
;;   extraction (zero `PATH' edits, zero Emacs restart).
;; - Package worker script locator supporting `package.el', monorepo dev
;;   checkouts, and `straight.el'/`elpaca' copy-mode layouts on Windows.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-parse)
(require 'egfx)

(defcustom egaf-nodejs-program nil
  "Optional global Node.js 18+ executable path shared across EGAF applications.
When nil or `\"node\"', EGAF automatically discovers a compatible Node.js 18+
installation on the system or uses its shared managed portable runtime."
  :type '(choice (const :tag "Auto-detect" nil)
                 (file :tag "Node.js executable or directory"))
  :group 'egaf)

(defcustom egaf-nodejs-runtime-dir nil
  "Optional directory storing EGAF's shared managed portable Node.js runtime.
When nil, defaults to `../runtime/node' beside `egfx-native-cache-dir'."
  :type '(choice (const :tag "Default cache directory" nil)
                 (directory :tag "Custom runtime directory"))
  :group 'egaf)

(defcustom egaf-nodejs-mirror-urls
  '("https://npmmirror.com/mirrors/node"
    "https://mirrors.tuna.tsinghua.edu.cn/nodejs-release"
    "https://nodejs.org/dist")
  "Ordered base URLs tried when downloading the official portable Node.js LTS.
Every downloaded archive is verified against pinned official SHA-256 digests
before extraction.  `file://' base URLs are also accepted for offline mirrors."
  :type '(repeat string)
  :group 'egaf)

(defvar egaf-nodejs-ready-hook nil
  "Normal hook run with `(INFO)' when a Node.js 18+ runtime becomes available.
Triggered after `egaf-nodejs-install-async' finishes or
`egaf-nodejs-select-executable' validates a local runtime so open EGAF apps
can immediately dismiss setup banners and start workers without restart.")

(defvar egaf-nodejs-state-hook nil
  "Normal hook run with `(STATE)' when managed Node.js install state changes.")

(defconst egaf-nodejs--managed-version "22.24.0"
  "Pinned official Node.js LTS version managed by `egaf-nodejs-install'.")

(defconst egaf-nodejs--release-table
  '(("darwin-arm64"
     :archive "node-v22.24.0-darwin-arm64.tar.gz"
     :entry   "node-v22.24.0-darwin-arm64/bin/node"
     :bin     "bin/node"
     :sha256  "3c50870c74752340f1413be9b5005f1b1d71dbbe8e1a890a9425568614a75b5b")
    ("darwin-x86_64"
     :archive "node-v22.24.0-darwin-x64.tar.gz"
     :entry   "node-v22.24.0-darwin-x64/bin/node"
     :bin     "bin/node"
     :sha256  "c31d8e8e0312aa534472f9bbc08745cc00df11ec32038a29a52c34a486478741")
    ("linux-arm64"
     :archive "node-v22.24.0-linux-arm64.tar.gz"
     :entry   "node-v22.24.0-linux-arm64/bin/node"
     :bin     "bin/node"
     :sha256  "c43161714546e5d65752727747aa2cec49248b03429bc26d406a8c1b097cee85")
    ("linux-x86_64"
     :archive "node-v22.24.0-linux-x64.tar.gz"
     :entry   "node-v22.24.0-linux-x64/bin/node"
     :bin     "bin/node"
     :sha256  "041b90ba23e6cdf953295aa9eb437e4eba1e161eb492d52b63c1860ae428a463")
    ("windows-x86_64"
     :archive "node-v22.24.0-win-x64.zip"
     :entry   "node-v22.24.0-win-x64/node.exe"
     :bin     "node.exe"
     :sha256  "4263b6f719b291ceec663d4416100e745429f3981e76eb97d362409e635e3366")
    ("windows-arm64"
     :archive "node-v22.24.0-win-arm64.zip"
     :entry   "node-v22.24.0-win-arm64/node.exe"
     :bin     "node.exe"
     :sha256  "05f458a6f16a9f035b1ee8e007416892b081fc3e3ce89f8f60feba99a8efae61"))
  "Pinned official Node.js LTS archive filenames, entries, and SHA-256 digests.")

(defconst egaf-nodejs--negative-ttl 3.0
  "Seconds to cache a failed probe for the exact same input key during render.")

(defvar egaf-nodejs--probe-cache (make-hash-table :test #'equal)
  "Map `(PROG GLOBAL MIN-MAJOR)' -> `(:ts FLOAT :info PLIST)'.")

(defvar egaf-nodejs--had-missing-p nil
  "Non-nil after any probe returned `:ok nil' until a valid runtime is found.
Allows background polls or buffer reveals that discover a newly installed
Node.js runtime to fire `egaf-nodejs-ready-hook' automatically.")

(defvar egaf-nodejs--install-state
  (list :busy nil :stage 'idle :message "" :error nil)
  "Live state plist for any active `egaf-nodejs-install-async' task.")

(defvar egaf-nodejs--install-waiters nil
  "List of `(CALLBACK ON-PROGRESS PROGRAM-VAR)' triples awaiting install.")

(defvar egaf-nodejs--active-proc nil
  "Currently running subprocess for `egaf-nodejs-install-async', or nil.")

;;;; Paths & Saved User Selection

(defun egaf-nodejs-cache-dir ()
  "Return directory storing EGAF's shared managed portable Node.js runtime."
  (expand-file-name
   (if (and (stringp egaf-nodejs-runtime-dir)
            (not (string-empty-p egaf-nodejs-runtime-dir)))
       egaf-nodejs-runtime-dir
     (expand-file-name "../runtime/node" (egfx-native-cache-dir)))))

(defun egaf-nodejs--saved-path-file ()
  "Return file persisting a user-picked local Node.js executable path."
  (expand-file-name "user-node.txt" (egaf-nodejs-cache-dir)))

(defun egaf-nodejs--read-saved-path ()
  "Read persisted user-picked Node.js path, or return nil."
  (let ((file (egaf-nodejs--saved-path-file)))
    (when (file-readable-p file)
      (condition-case nil
          (let ((s (string-trim
                    (with-temp-buffer
                      (let ((coding-system-for-read 'utf-8))
                        (insert-file-contents file))
                      (buffer-string)))))
            (and (not (string-empty-p s)) s))
        (error nil)))))

(defun egaf-nodejs--write-saved-path (path)
  "Persist verified user-picked Node.js PATH to disk."
  (let* ((file (egaf-nodejs--saved-path-file))
         (dir (file-name-directory file)))
    (ignore-errors
      (make-directory dir t)
      (let ((coding-system-for-write 'utf-8-unix))
        (with-temp-buffer
          (insert path "\n")
          (write-region (point-min) (point-max) file nil 'silent))))))

(defun egaf-nodejs--release-spec (&optional platform)
  "Return pinned Node.js LTS release spec plist for PLATFORM, or nil."
  (let ((plat (or platform (egfx-native-platform))))
    (cdr (assoc plat egaf-nodejs--release-table))))

(defun egaf-nodejs--managed-target-path (&optional platform)
  "Return target executable path for managed Node.js on PLATFORM, or nil."
  (when-let* ((spec (egaf-nodejs--release-spec platform)))
    (expand-file-name
     (format "v%s/%s" egaf-nodejs--managed-version (plist-get spec :bin))
     (egaf-nodejs-cache-dir))))

(defun egaf-nodejs-managed-executable (&optional platform)
  "Return path to cached managed portable Node.js if installed, or nil."
  (let ((path (egaf-nodejs--managed-target-path platform)))
    (when (and (stringp path) (file-exists-p path) (not (file-directory-p path)))
      path)))

(defun egaf-nodejs-invalidate-cache ()
  "Clear cached Node.js probe results so subsequent calls re-probe immediately."
  (clrhash egaf-nodejs--probe-cache)
  nil)

(defun egaf-nodejs-install-state ()
  "Return a copy of the current managed Node.js install state plist."
  (copy-sequence egaf-nodejs--install-state))

;;;; Input Sanitization & Platform Discovery

(defun egaf-nodejs--default-program-p (prog)
  "Return non-nil when PROG requests automatic Node.js discovery."
  (or (null prog)
      (not (stringp prog))
      (let ((s (downcase (string-trim prog))))
        (or (string-empty-p s)
            (member s '("node" "node.exe"))))))

(defun egaf-nodejs--strip-quotes (str)
  "Trim whitespace and matching outer single/double quotes from STR."
  (let ((s (string-trim str)))
    (when (and (>= (length s) 2)
               (or (and (eq (aref s 0) ?\") (eq (aref s (1- (length s))) ?\"))
                   (and (eq (aref s 0) ?')  (eq (aref s (1- (length s))) ?'))))
      (setq s (string-trim (substring s 1 (1- (length s))))))
    s))

(defun egaf-nodejs--sanitize-program (raw &optional sys-type)
  "Validate and normalize configured Node.js path RAW.
Returns `(STATUS . VALUE)' where STATUS is `ok', `unescaped-backslash',
or `script-path'."
  (let ((st (or sys-type system-type))
        (trimmed (egaf-nodejs--strip-quotes raw)))
    (cond
     ((string-match-p "[\000-\037]" trimmed)
      (cons 'unescaped-backslash trimmed))
     ((string-match-p "\\.\\(mjs\\|cjs\\|js\\)\\'" (downcase trimmed))
      (cons 'script-path trimmed))
     (t
      (let ((norm (if (or (eq st 'windows-nt)
                          (string-match-p "\\`[A-Za-z]:\\\\" trimmed))
                      (replace-regexp-in-string "\\\\" "/" trimmed)
                    trimmed)))
        (cons 'ok norm))))))

(defun egaf-nodejs--windows-p (&optional sys-type)
  "Return non-nil when SYS-TYPE (default `system-type') is Windows."
  (eq (or sys-type system-type) 'windows-nt))

(defun egaf-nodejs--executable-in-dir (dir &optional sys-type)
  "Return Node.js binary inside directory DIR if present, or nil."
  (when (and (stringp dir) (not (string-empty-p dir)) (file-directory-p dir))
    (let ((names (if (egaf-nodejs--windows-p sys-type)
                     '("node.exe" "node.cmd" "bin/node.exe" "bin/node" "node")
                   '("node" "bin/node" "node.exe"))))
      (cl-loop for name in names
               for cand = (expand-file-name name dir)
               when (and (file-exists-p cand) (not (file-directory-p cand)))
               return cand))))

(defun egaf-nodejs--resolve-explicit-path (path &optional sys-type)
  "Resolve explicit user-provided PATH (file, directory, or command) to binary."
  (let* ((win-p (egaf-nodejs--windows-p sys-type))
         (has-dir (or (file-name-directory path)
                      (string-match-p "\\`[A-Za-z]:" path)))
         (expanded (if has-dir (expand-file-name path) path)))
    (cond
     ((and has-dir (file-directory-p expanded))
      (egaf-nodejs--executable-in-dir expanded sys-type))
     (has-dir
      (or (and win-p
               (not (string-match-p "\\.\\(exe\\|cmd\\|bat\\)\\'" (downcase expanded)))
               (cl-loop for ext in '(".exe" ".cmd")
                        for cand = (concat expanded ext)
                        when (and (file-exists-p cand) (not (file-directory-p cand)))
                        return cand))
          (and (file-exists-p expanded) (not (file-directory-p expanded)) expanded)
          (executable-find expanded)))
     (t
      (executable-find path)))))

(defun egaf-nodejs--parse-semver-key (path)
  "Extract descending sort key `(MAJOR MINOR PATCH)' from versioned PATH."
  (if (string-match "v?\\([0-9]+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)" path)
      (list (string-to-number (match-string 1 path))
            (string-to-number (match-string 2 path))
            (string-to-number (match-string 3 path)))
    '(0 0 0)))

(defun egaf-nodejs--sort-versions-desc (paths)
  "Sort versioned directory PATHS from newest semver to oldest."
  (sort (copy-sequence paths)
        (lambda (a b)
          (let ((ka (egaf-nodejs--parse-semver-key a))
                (kb (egaf-nodejs--parse-semver-key b)))
            (cond
             ((/= (nth 0 ka) (nth 0 kb)) (> (nth 0 ka) (nth 0 kb)))
             ((/= (nth 1 ka) (nth 1 kb)) (> (nth 1 ka) (nth 1 kb)))
             ((/= (nth 2 ka) (nth 2 kb)) (> (nth 2 ka) (nth 2 kb)))
             (t (string> a b)))))))

(defun egaf-nodejs--env-dir (var)
  "Return normalized non-empty directory from environment variable VAR, or nil."
  (let ((val (getenv var)))
    (when (and (stringp val) (not (string-empty-p (string-trim val))))
      (replace-regexp-in-string "\\\\" "/" (string-trim val)))))

(defun egaf-nodejs--safe-wildcards (pattern)
  "Safely expand glob PATTERN, returning nil on errors."
  (when (and (stringp pattern) (not (string-empty-p pattern)))
    (ignore-errors (file-expand-wildcards pattern t))))

(defun egaf-nodejs--join-dir (base rel)
  "Join REL onto normalized directory BASE cleanly on both Windows and POSIX."
  (concat (string-remove-suffix "/" base) "/" (string-remove-prefix "/" rel)))

(defun egaf-nodejs--windows-search-dirs ()
  "Return ordered standard Node.js installation directories on Windows.
Reads `%USERPROFILE%', `%LOCALAPPDATA%', `%APPDATA%', `%ProgramFiles%',
and toolchain variables directly instead of assuming `~' equals `%USERPROFILE%'."
  (let* ((userprof (egaf-nodejs--env-dir "USERPROFILE"))
         (localapp (or (egaf-nodejs--env-dir "LOCALAPPDATA")
                       (and userprof (egaf-nodejs--join-dir userprof "AppData/Local"))))
         (appdata  (or (egaf-nodejs--env-dir "APPDATA")
                       (and userprof (egaf-nodejs--join-dir userprof "AppData/Roaming"))))
         (progfiles   (egaf-nodejs--env-dir "ProgramFiles"))
         (progfiles86 (egaf-nodejs--env-dir "ProgramFiles(x86)"))
         (progdata    (egaf-nodejs--env-dir "ProgramData"))
         (nvm-sym     (egaf-nodejs--env-dir "NVM_SYMLINK"))
         (nvm-home    (egaf-nodejs--env-dir "NVM_HOME"))
         (volta-home  (egaf-nodejs--env-dir "VOLTA_HOME"))
         (fnm-dir     (egaf-nodejs--env-dir "FNM_DIR"))
         (scoop       (or (egaf-nodejs--env-dir "SCOOP")
                          (and userprof (egaf-nodejs--join-dir userprof "scoop"))))
         (scoop-glob  (egaf-nodejs--env-dir "SCOOP_GLOBAL"))
         (mise-data   (or (egaf-nodejs--env-dir "MISE_DATA_DIR")
                          (and localapp (egaf-nodejs--join-dir localapp "mise"))))
         (nodist      (egaf-nodejs--env-dir "NODIST_PREFIX"))
         (dirs
          (delq
           nil
           (append
            (list nvm-sym
                  (and volta-home (egaf-nodejs--join-dir volta-home "bin"))
                  (and progfiles (egaf-nodejs--join-dir progfiles "nodejs"))
                  (and progfiles86 (egaf-nodejs--join-dir progfiles86 "nodejs"))
                  "C:/Program Files/nodejs"
                  "C:/Program Files (x86)/nodejs"
                  "C:/nvm4w/nodejs"
                  "D:/nvm4w/nodejs"
                  "D:/Program Files/nodejs"
                  "D:/Apps/nodejs"
                  "D:/nodejs"
                  "C:/nodejs"
                  "E:/Program Files/nodejs"
                  "E:/nodejs"
                  (and localapp (egaf-nodejs--join-dir localapp "Programs/nodejs"))
                  (and localapp (egaf-nodejs--join-dir localapp "Volta/bin"))
                  (and userprof (egaf-nodejs--join-dir userprof ".volta/bin"))
                  (and localapp (egaf-nodejs--join-dir localapp "Microsoft/WinGet/Links"))
                  (and scoop (egaf-nodejs--join-dir scoop "shims"))
                  (and scoop (egaf-nodejs--join-dir scoop "apps/nodejs/current"))
                  (and scoop (egaf-nodejs--join-dir scoop "apps/nodejs-lts/current"))
                  "C:/scoop/shims"
                  "C:/scoop/apps/nodejs/current"
                  "C:/scoop/apps/nodejs-lts/current"
                  "D:/scoop/shims"
                  "D:/scoop/apps/nodejs/current"
                  "D:/scoop/apps/nodejs-lts/current"
                  (and scoop-glob (egaf-nodejs--join-dir scoop-glob "shims"))
                  (and mise-data (egaf-nodejs--join-dir mise-data "shims"))
                  (and nodist (egaf-nodejs--join-dir nodist "bin"))
                  (and progdata (egaf-nodejs--join-dir progdata "chocolatey/bin"))
                  "C:/ProgramData/chocolatey/bin"
                  "C:/msys64/ucrt64/bin"
                  "C:/msys64/mingw64/bin"
                  "C:/msys64/usr/bin")
            (when localapp
              (append
               (egaf-nodejs--safe-wildcards
                (egaf-nodejs--join-dir localapp "fnm_multishells/*"))
               (egaf-nodejs--safe-wildcards
                (egaf-nodejs--join-dir localapp "Microsoft/WinGet/Packages/OpenJS.NodeJS*/*"))))
            (egaf-nodejs--sort-versions-desc
             (append
              (when fnm-dir
                (egaf-nodejs--safe-wildcards
                 (egaf-nodejs--join-dir fnm-dir "node-versions/*/installation")))
              (when appdata
                (egaf-nodejs--safe-wildcards
                 (egaf-nodejs--join-dir appdata "fnm/node-versions/*/installation")))
              (when localapp
                (egaf-nodejs--safe-wildcards
                 (egaf-nodejs--join-dir localapp "fnm/node-versions/*/installation")))
              (when nvm-home
                (egaf-nodejs--safe-wildcards (egaf-nodejs--join-dir nvm-home "v*")))
              (when appdata
                (egaf-nodejs--safe-wildcards (egaf-nodejs--join-dir appdata "nvm/v*")))
              (when mise-data
                (egaf-nodejs--safe-wildcards
                 (egaf-nodejs--join-dir mise-data "installs/node/*")))))))))
    (cl-delete-duplicates dirs :test #'equal :from-end t)))

(defun egaf-nodejs--unix-search-dirs ()
  "Return ordered standard Node.js installation directories on macOS/Linux."
  (let* ((nvm-sym (egaf-nodejs--env-dir "NVM_SYMLINK"))
         (volta-home (egaf-nodejs--env-dir "VOLTA_HOME"))
         (fnm-dir (egaf-nodejs--env-dir "FNM_DIR"))
         (dirs
          (delq
           nil
           (append
            (list nvm-sym
                  (and volta-home (expand-file-name "bin" volta-home))
                  "/opt/homebrew/bin"
                  "/usr/local/bin"
                  "/opt/local/bin"
                  "~/.volta/bin"
                  "~/.local/bin"
                  "~/.fnm/current/bin"
                  "~/.local/share/mise/shims"
                  "~/.asdf/shims"
                  "~/.nodenv/shims"
                  "/snap/bin")
            (egaf-nodejs--sort-versions-desc
             (append
              (egaf-nodejs--safe-wildcards "~/.nvm/versions/node/*/bin")
              (when fnm-dir
                (egaf-nodejs--safe-wildcards
                 (expand-file-name "node-versions/*/installation/bin" fnm-dir)))
              (egaf-nodejs--safe-wildcards
               "~/.local/share/fnm/node-versions/*/installation/bin")
              (egaf-nodejs--safe-wildcards
               "~/Library/Application Support/fnm/node-versions/*/installation/bin")
              (egaf-nodejs--safe-wildcards
               "~/.local/share/mise/installs/node/*/bin")))))))
    (cl-delete-duplicates (mapcar #'expand-file-name dirs)
                          :test #'equal :from-end t)))

(defun egaf-nodejs--getenv-ci (name)
  "Look up environment variable NAME case-insensitively."
  (or (getenv name)
      (let ((needle (concat (downcase name) "=")))
        (cl-loop for entry in process-environment
                 when (string-prefix-p needle (downcase entry))
                 return (substring entry (length needle))))))

(defun egaf-nodejs--expand-win-env (str)
  "Expand `%VAR%' Windows environment references in STR safely at any offset."
  (replace-regexp-in-string
   "%\\([^%]+\\)%"
   (lambda (m)
     (let ((var (substring m 1 (1- (length m)))))
       (or (egaf-nodejs--getenv-ci var) m)))
   str t t))

(defun egaf-nodejs--windows-registry-path-dirs ()
  "Read fresh User & Machine `Path' entries from Windows Registry.
Recovers newly installed Node.js without requiring an Emacs restart."
  (when (eq system-type 'windows-nt)
    (ignore-errors
      (let* ((default-directory
              (if (and (stringp temporary-file-directory)
                       (file-directory-p temporary-file-directory))
                  temporary-file-directory
                "/"))
             (sysroot (or (egaf-nodejs--env-dir "SystemRoot") "C:/Windows"))
             (reg (or (let ((p (expand-file-name "System32/reg.exe" sysroot)))
                        (and (file-exists-p p) p))
                      (executable-find "reg.exe")))
             (out nil))
        (when reg
          (dolist (key '("HKCU\\Environment"
                         "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment"))
            (when-let* ((raw
                         (ignore-errors
                           (with-temp-buffer
                             (when (zerop (call-process reg nil t nil "query" key "/v" "Path"))
                               (buffer-string))))))
              (when (string-match "REG_\\(?:EXPAND_\\)?SZ[ \t]+\\(.+\\)" raw)
                (let ((val (egaf-nodejs--expand-win-env (string-trim (match-string 1 raw)))))
                  (dolist (seg (split-string val ";" t "[ \t\r\n\"]+"))
                    (let ((d (replace-regexp-in-string "\\\\" "/" seg)))
                      (when (and (not (string-empty-p d))
                                 (file-directory-p d)
                                 (not (member d out)))
                        (push d out)))))))))
        (nreverse out)))))

(defun egaf-nodejs--install-hint (&optional sys-type)
  "Return OS-appropriate Node.js installation guidance string."
  (pcase (or sys-type system-type)
    ('windows-nt "点击「一键安装内置 Node」，或终端运行 winget install OpenJS.NodeJS.LTS")
    ('darwin     "点击「一键安装内置 Node」，或终端运行 brew install node")
    (_           "点击「一键安装内置 Node」，或通过包管理器安装 Node.js 18+")))

(defun egaf-nodejs--probe-binary (bin min-major source configured)
  "Execute `BIN --version' and return diagnostic plist against MIN-MAJOR."
  (cond
   ((not (and (stringp bin) (not (string-empty-p bin))))
    (list :ok nil :path nil :version "" :major 0 :source source
          :configured configured :reason 'not-found
          :detail "未找到 Node.js 可执行文件"
          :install-hint (egaf-nodejs--install-hint)))
   ((file-directory-p bin)
    (list :ok nil :path bin :version "" :major 0 :source source
          :configured configured :reason 'not-executable
          :detail (format "路径是目录而非可执行文件: %s" bin)
          :install-hint (egaf-nodejs--install-hint)))
   ((not (file-exists-p bin))
    (list :ok nil :path bin :version "" :major 0 :source source
          :configured configured :reason 'not-found
          :detail (format "文件不存在: %s" bin)
          :install-hint (egaf-nodejs--install-hint)))
   (t
    (let* ((bin-dir (and (stringp bin) (file-name-directory bin)))
           (default-directory
            (cond ((and bin-dir (file-directory-p bin-dir)) bin-dir)
                  ((and (stringp temporary-file-directory)
                        (file-directory-p temporary-file-directory))
                   temporary-file-directory)
                  (t "/")))
           (ver (string-trim
                 (or (ignore-errors
                       (with-temp-buffer
                         (when (zerop (call-process bin nil t nil "--version"))
                           (buffer-string))))
                     "")))
           (maj (cond
                 ((string-match "\\`v?\\([0-9]+\\)\\.[0-9]+" ver)
                  (string-to-number (match-string 1 ver)))
                 ((string-match "\\bv\\([0-9]+\\)\\.[0-9]+\\.[0-9]+" ver)
                  (string-to-number (match-string 1 ver)))
                 ((string-match "\\`v?\\([0-9]+\\)" ver)
                  (string-to-number (match-string 1 ver)))
                 (t 0)))
           (clean-ver (if (string-match "\\(v[0-9]+\\.[0-9]+\\.[0-9]+[^\r\n \t]*\\)" ver)
                          (match-string 1 ver)
                        ver)))
      (cond
       ((>= maj min-major)
        (list :ok t :path bin :version clean-ver :major maj :source source
              :configured configured :reason nil
              :detail (format "Node.js %s (%s)" clean-ver bin)
              :install-hint nil))
       ((> maj 0)
        (list :ok nil :path bin :version clean-ver :major maj :source source
              :configured configured :reason 'too-old
              :detail (format "检测到 Node.js %s (%s)，需 >= %d" clean-ver bin min-major)
              :install-hint (egaf-nodejs--install-hint)))
       (t
        (list :ok nil :path bin :version "" :major 0 :source source
              :configured configured :reason 'exec-failed
              :detail (format "无法执行或无法获取版本: %s" bin)
              :install-hint (egaf-nodejs--install-hint))))))))

(defun egaf-nodejs--probe-uncached (program min-major)
  "Perform a live multi-source probe for Node.js >= MIN-MAJOR given PROGRAM."
  (let* ((eff-prog (cond
                    ((not (egaf-nodejs--default-program-p program)) program)
                    ((not (egaf-nodejs--default-program-p egaf-nodejs-program)) egaf-nodejs-program)
                    (t nil))))
    (if eff-prog
        (pcase-let ((`(,status . ,clean) (egaf-nodejs--sanitize-program eff-prog)))
          (pcase status
            ('unescaped-backslash
             (list :ok nil :path nil :version "" :major 0 :source 'explicit
                   :configured eff-prog :reason 'unescaped-backslash
                   :detail "路径含未转义控制字符（Windows Elisp 路径请用正斜杠 /，如 C:/Program Files/nodejs/node.exe）"
                   :install-hint (egaf-nodejs--install-hint)))
            ('script-path
             (list :ok nil :path clean :version "" :major 0 :source 'explicit
                   :configured eff-prog :reason 'script-path
                   :detail (format "此处应填 Node.js 可执行文件（如 %s），不要填 .mjs 脚本路径"
                                   (if (eq system-type 'windows-nt) "node.exe" "node"))
                   :install-hint (egaf-nodejs--install-hint)))
            (_
             (let ((bin (egaf-nodejs--resolve-explicit-path clean)))
               (if bin
                   (egaf-nodejs--probe-binary bin min-major 'explicit eff-prog)
                 (list :ok nil :path clean :version "" :major 0 :source 'explicit
                       :configured eff-prog :reason 'not-found
                       :detail (format "找不到配置的 Node.js 路径: %s" clean)
                       :install-hint (egaf-nodejs--install-hint)))))))
      ;; Auto-discovery: saved selection -> exec-path -> managed -> platform dirs -> Registry PATH
      (let ((seen (make-hash-table :test #'equal))
            (best-fail nil)
            (found nil))
        (cl-labels
            ((try-cand (cand source)
               (when (and (not found) (stringp cand) (not (string-empty-p cand))
                          (file-exists-p cand) (not (file-directory-p cand)))
                 (let ((key (or (ignore-errors (file-truename cand))
                                (expand-file-name cand))))
                   (unless (gethash key seen)
                     (puthash key t seen)
                     (let ((res (egaf-nodejs--probe-binary cand min-major source nil)))
                       (if (plist-get res :ok)
                           (setq found res)
                         (when (or (null best-fail)
                                   (and (eq (plist-get res :reason) 'too-old)
                                        (not (eq (plist-get best-fail :reason) 'too-old))))
                           (setq best-fail res)))))))))
          ;; 1. User-picked persistent local node path
          (when-let* ((saved (egaf-nodejs--read-saved-path)))
            (pcase-let ((`(,st . ,clean) (egaf-nodejs--sanitize-program saved)))
              (when (eq st 'ok)
                (try-cand (egaf-nodejs--resolve-explicit-path clean) 'saved))))
          ;; 2. Active `exec-path'
          (unless found
            (try-cand (executable-find "node") 'system))
          ;; 3. Shared EGAF managed portable Node.js LTS
          (unless found
            (try-cand (egaf-nodejs-managed-executable) 'managed))
          ;; 4. Standard OS & toolchain installation directories
          (unless found
            (dolist (dir (if (eq system-type 'windows-nt)
                             (egaf-nodejs--windows-search-dirs)
                           (egaf-nodejs--unix-search-dirs)))
              (unless found
                (try-cand (egaf-nodejs--executable-in-dir dir) 'system))))
          ;; 5. Fresh Windows Registry PATH (picks up installs done after Emacs start)
          (when (and (not found) (eq system-type 'windows-nt))
            (dolist (dir (egaf-nodejs--windows-registry-path-dirs))
              (unless found
                (try-cand (egaf-nodejs--executable-in-dir dir) 'system)))))
        (or found
            best-fail
            (list :ok nil :path nil :version "" :major 0 :source nil
                  :configured nil :reason 'not-found
                  :detail (format "未检测到 Node.js %d+ 运行时" min-major)
                  :install-hint (egaf-nodejs--install-hint)))))))

(defun egaf-nodejs-info (&optional program min-major force)
  "Probe Node.js >= MIN-MAJOR (default 18) availability for PROGRAM.
Positive probes are cached while the executable still exists on disk and the
configured key is unchanged; negative probes expire automatically after a short
TTL (`egaf-nodejs--negative-ttl') and immediately whenever PROGRAM changes or
FORCE is non-nil."
  (let* ((min-v (or min-major 18))
         (key (list (if (stringp program) program "")
                    (if (stringp egaf-nodejs-program) egaf-nodejs-program "")
                    min-v))
         (cached (and (not force) (gethash key egaf-nodejs--probe-cache)))
         (now (float-time)))
    (if (and cached
             (let* ((info (plist-get cached :info))
                    (ok (plist-get info :ok))
                    (path (plist-get info :path))
                    (ts (or (plist-get cached :ts) 0.0)))
               (if ok
                   (and (stringp path) (file-exists-p path))
                 (< (- now ts) egaf-nodejs--negative-ttl))))
        (plist-get cached :info)
      (let ((res (egaf-nodejs--probe-uncached program min-v)))
        (puthash key (list :ts now :info res) egaf-nodejs--probe-cache)
        (if (plist-get res :ok)
            (when egaf-nodejs--had-missing-p
              (setq egaf-nodejs--had-missing-p nil)
              (unless noninteractive
                (run-at-time
                 0 nil
                 (lambda ()
                   (run-hook-with-args 'egaf-nodejs-ready-hook res)))))
          ;; Only arm auto-recovery notification for default auto-discovery probes
          ;; (never for synthetic explicit validation calls).
          (when (and (egaf-nodejs--default-program-p program)
                     (egaf-nodejs--default-program-p egaf-nodejs-program))
            (setq egaf-nodejs--had-missing-p t)))
        res))))

(defun egaf-nodejs-executable (&optional program min-major force)
  "Return verified Node.js >= MIN-MAJOR executable path for PROGRAM, or nil."
  (let ((info (egaf-nodejs-info program min-major force)))
    (when (plist-get info :ok)
      (plist-get info :path))))

;;;; Package Worker Script Locator

(defun egaf-nodejs-locate-script (package rel-path &optional package-root)
  "Locate bundled worker script REL-PATH belonging to PACKAGE.
Checks `locate-library', PACKAGE-ROOT, and `straight.el'/`elpaca' copy-mode
repository layouts on Windows where build directories omit `scripts/'."
  (let ((pkg-name (if (symbolp package) (symbol-name package) package))
        (roots nil))
    (cl-flet ((add-root (dir)
                (when (and (stringp dir) (not (string-empty-p dir)))
                  (let* ((raw (file-name-as-directory (expand-file-name dir)))
                         (d (if (equal (file-name-nondirectory
                                        (directory-file-name raw))
                                       "lisp")
                                (file-name-directory (directory-file-name raw))
                              raw)))
                    (unless (member d roots) (push d roots))
                    (when (string-match "\\`\\(.*/straight/\\)build/\\([^/]+\\)/\\'" d)
                      (let ((base (match-string 1 d))
                            (pdir (match-string 2 d)))
                        (dolist (sub (list (concat "repos/" pdir)
                                           (concat "repos/emacs-gfx/apps/" pdir)
                                           (concat "repos/emacs-gfx/packages/" pdir)))
                          (let ((repo (file-name-as-directory (concat base sub))))
                            (when (and (file-directory-p repo) (not (member repo roots)))
                              (push repo roots))))))
                    (when (string-match "\\`\\(.*/elpaca/\\)builds/\\([^/]+\\)/\\'" d)
                      (let ((base (match-string 1 d))
                            (pdir (match-string 2 d)))
                        (dolist (sub (list (concat "repos/" pdir)
                                           (concat "repos/emacs-gfx/apps/" pdir)
                                           (concat "repos/emacs-gfx/packages/" pdir)))
                          (let ((repo (file-name-as-directory (concat base sub))))
                            (when (and (file-directory-p repo) (not (member repo roots)))
                              (push repo roots))))))))))
      (dolist (lib (list (ignore-errors (locate-library pkg-name))
                         (ignore-errors (locate-library (concat pkg-name "-api")))))
        (when (and (stringp lib) (not (string-suffix-p ".eln" lib)))
          (add-root (file-name-directory lib))
          (add-root (file-name-directory (file-truename lib)))))
      (when (stringp package-root)
        (add-root package-root)))
    (or (cl-loop for root in (nreverse roots)
                 for script = (expand-file-name rel-path root)
                 when (file-readable-p script)
                 return script)
        (and (stringp package-root)
             (expand-file-name rel-path package-root)))))

;;;; One-Click Non-Blocking Managed Portable Node.js LTS Installer

(defun egaf-nodejs--set-install-state (busy stage msg &optional err)
  "Update managed install progress state and notify listeners."
  (setq egaf-nodejs--install-state
        (list :busy busy :stage stage :message (or msg "") :error err))
  (let ((snap (copy-sequence egaf-nodejs--install-state)))
    (dolist (w egaf-nodejs--install-waiters)
      (when (functionp (nth 1 w))
        (ignore-errors (funcall (nth 1 w) snap))))
    (run-hook-with-args 'egaf-nodejs-state-hook snap)))

(defun egaf-nodejs--reset-broken-overrides (program-vars)
  "Reset broken explicit program overrides in PROGRAM-VARS to auto-detect."
  (when (and (not (egaf-nodejs--default-program-p egaf-nodejs-program))
             (not (plist-get (egaf-nodejs--probe-uncached egaf-nodejs-program 18) :ok)))
    (setq egaf-nodejs-program nil))
  (dolist (pvar program-vars)
    (when (and (symbolp pvar) (boundp pvar)
               (let ((val (symbol-value pvar)))
                 (and (not (egaf-nodejs--default-program-p val))
                      (not (plist-get (egaf-nodejs--probe-uncached val 18) :ok)))))
      (set pvar "node"))))

(defun egaf-nodejs--finish-install (ok info err)
  "Finalize active managed Node.js install, notify waiters and hooks."
  (setq egaf-nodejs--active-proc nil)
  (let ((waiters (nreverse egaf-nodejs--install-waiters)))
    (setq egaf-nodejs--install-waiters nil)
    (if ok
        (progn
          (egaf-nodejs--reset-broken-overrides
           (delq nil (mapcar (lambda (w) (nth 2 w)) waiters)))
          (egaf-nodejs-invalidate-cache)
          (egaf-nodejs--set-install-state
           nil 'ready
           (format "内置 Node.js %s 已就绪" (or (plist-get info :version) ""))))
      (egaf-nodejs--set-install-state
       nil 'error (or err "内置 Node.js 安装失败") err))
    (dolist (w waiters)
      (when (functionp (nth 0 w))
        (ignore-errors (funcall (nth 0 w) ok info err))))
    (when ok
      (run-hook-with-args 'egaf-nodejs-ready-hook info))))

(defun egaf-nodejs--file-sha256 (file)
  "Compute lowercase hex SHA-256 digest of FILE using built-in `secure-hash'."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (downcase (secure-hash 'sha256 (current-buffer)))))

(defun egaf-nodejs--win-path (path)
  "Convert PATH to native Windows backslash form safely on all builds."
  (if (fboundp 'w32-convert-standard-filename)
      (convert-standard-filename path)
    (replace-regexp-in-string "/" "\\\\" path)))

(defun egaf-nodejs--download-commands (url dest)
  "Return ordered shell-free command lists downloading URL into DEST.
On Windows, chains `System32/curl.exe' (`--ssl-no-revoke') -> PowerShell
`Invoke-WebRequest' (`Tls12' + WinINET system proxy support) so downloads
succeed across direct, Clash/SingBox proxy, and enterprise TLS environments."
  (let* ((win-p (eq system-type 'windows-nt))
         (sysroot (and win-p (or (egaf-nodejs--env-dir "SystemRoot") "C:/Windows")))
         (sys-curl (and sysroot
                        (let ((p (expand-file-name "System32/curl.exe" sysroot)))
                          (and (file-exists-p p) p))))
         (curl (or sys-curl (executable-find "curl")))
         (out-path (if win-p (egaf-nodejs--win-path dest) dest))
         (cmds nil))
    (when curl
      (push (cons curl
                  (append (list "-fsSL" "--retry" "2" "--retry-delay" "1"
                                "--connect-timeout" "15" "--max-time" "300")
                          (when sys-curl '("--ssl-no-revoke"))
                          (list "-o" out-path url)))
            cmds))
    (when win-p
      (let ((ps (or (and sysroot
                         (let ((p (expand-file-name
                                   "System32/WindowsPowerShell/v1.0/powershell.exe"
                                   sysroot)))
                           (and (file-exists-p p) p)))
                    (executable-find "powershell.exe")
                    (executable-find "pwsh")))
            (esc (lambda (s) (replace-regexp-in-string "'" "''" s t t))))
        (when ps
          (push (list ps "-NoProfile" "-NonInteractive" "-ExecutionPolicy" "Bypass"
                      "-Command"
                      (format
                       "$ProgressPreference='SilentlyContinue'; [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12; Invoke-WebRequest -UseBasicParsing -Uri '%s' -OutFile '%s'"
                       (funcall esc url) (funcall esc out-path)))
                cmds))))
    (nreverse cmds)))

(defun egaf-nodejs--curl-command (url dest)
  "Return primary `(PROGRAM . ARGS)' command for downloading URL into DEST."
  (car (egaf-nodejs--download-commands url dest)))

(defun egaf-nodejs--compact-err (text)
  "Collapse multi-line subprocess stderr TEXT into a concise single line."
  (let ((flat (string-trim
               (replace-regexp-in-string "[ \t\r\n]+" " " (or text "")))))
    (if (> (length flat) 160)
        (concat (substring flat 0 157) "…")
      flat)))

(defun egaf-nodejs--extract-commands (archive spec stage-dir dest-bin)
  "Return ordered list of shell-free command lists extracting SPEC from ARCHIVE.
Checks `(plist-get SPEC :archive)' (never a `.part' suffix!) to detect `.zip',
and on Windows chains `System32/tar.exe' (bsdtar) -> PowerShell `ZipFile'
single-entry extraction so MSYS2/Git `/usr/bin/tar' is never invoked on ZIPs
and any failure in `tar.exe' automatically falls back to PowerShell."
  (let* ((spec-arc (or (plist-get spec :archive) archive))
         (entry (plist-get spec :entry))
         (zip-p (or (string-suffix-p ".zip" (downcase spec-arc))
                    (string-suffix-p ".zip" (downcase archive)))))
    (cond
     ((not zip-p)
      (let ((tar (executable-find "tar")))
        (when tar (list (list tar "-xzf" archive "-C" stage-dir entry)))))
     ((eq system-type 'windows-nt)
      (let* ((sysroot (or (egaf-nodejs--env-dir "SystemRoot") "C:/Windows"))
             (bsdtar (let ((p (expand-file-name "System32/tar.exe" sysroot)))
                       (and (file-exists-p p) p)))
             (ps (or (let ((p (expand-file-name
                               "System32/WindowsPowerShell/v1.0/powershell.exe" sysroot)))
                       (and (file-exists-p p) p))
                     (executable-find "powershell.exe")
                     (executable-find "pwsh")))
             (win-arc (egaf-nodejs--win-path archive))
             (win-stage (egaf-nodejs--win-path stage-dir))
             (win-dest (egaf-nodejs--win-path dest-bin))
             (cmds nil))
        (when bsdtar
          (push (list bsdtar "-xf" win-arc "-C" win-stage entry) cmds))
        (when ps
          (let ((esc (lambda (s) (replace-regexp-in-string "'" "''" s t t))))
            (push (list ps "-NoProfile" "-NonInteractive" "-ExecutionPolicy" "Bypass"
                        "-Command"
                        (format
                         "Add-Type -AssemblyName System.IO.Compression.FileSystem; $z=[System.IO.Compression.ZipFile]::OpenRead('%s'); try { $e=$z.GetEntry('%s'); if(-not $e){throw 'entry missing'}; [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e,'%s',$true) } finally { $z.Dispose() }"
                         (funcall esc win-arc) (funcall esc entry) (funcall esc win-dest)))
                  cmds)))
        (nreverse cmds)))
     (t
      (let ((unzip (executable-find "unzip")))
        (when unzip (list (list unzip "-o" "-q" archive entry "-d" stage-dir))))))))

(defun egaf-nodejs--mirror-candidate-urls (archive)
  "Build ordered download URLs for ARCHIVE from `egaf-nodejs-mirror-urls'."
  (mapcar
   (lambda (base)
     (format "%s/v%s/%s"
             (string-remove-suffix "/" (string-trim base))
             egaf-nodejs--managed-version
             archive))
   (or egaf-nodejs-mirror-urls '("https://nodejs.org/dist"))))

(defun egaf-nodejs--run-download-cmds (cmds archive on-ok on-fail last-err)
  "Try download CMDS sequentially for ARCHIVE; call ON-OK or ON-FAIL."
  (if (null cmds)
      (funcall on-fail last-err)
    (when (file-exists-p archive) (ignore-errors (delete-file archive)))
    (let ((cmd (car cmds))
          (rest (cdr cmds))
          (process-connection-type nil)
          (err-buf (generate-new-buffer " *egaf-nodejs-dl*")))
      (setq egaf-nodejs--active-proc
            (make-process
             :name "egaf-nodejs-download"
             :buffer err-buf
             :noquery t
             :command cmd
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (let ((rc (process-exit-status proc))
                       (out (when (buffer-live-p err-buf)
                              (with-current-buffer err-buf
                                (egaf-nodejs--compact-err (buffer-string))))))
                   (when (buffer-live-p err-buf) (kill-buffer err-buf))
                   (if (and (eq (process-status proc) 'exit)
                            (zerop rc)
                            (file-exists-p archive)
                            (> (or (file-attribute-size (file-attributes archive)) 0) 0))
                       (funcall on-ok)
                     (when (file-exists-p archive) (ignore-errors (delete-file archive)))
                     (egaf-nodejs--run-download-cmds
                      rest archive on-ok on-fail
                      (format "%s exit %s%s"
                              (file-name-nondirectory (car cmd))
                              rc
                              (if (and out (not (string-empty-p out)))
                                  (concat ": " out) ""))))))))))))

(defun egaf-nodejs--file-url-to-path (url)
  (let* ((raw (if (string-match-p "\\`file://[A-Za-z]:" url)
                  (url-unhex-string (substring url 7))
                (url-unhex-string
                 (or (url-filename (url-generic-parse-url url)) "")))))
    (if (and (eq system-type 'windows-nt)
             (string-match-p "\\`/[A-Za-z]:" raw))
        (substring raw 1)
      raw)))

(defun egaf-nodejs--staging-dir (cache)
  "Return a writable staging directory for `curl'/`tar' (pure-ASCII on Windows).
Windows `System32/curl.exe' uses narrow CRT `fopen' and fails with exit 23 on
non-ASCII paths (e.g. Chinese Windows usernames); falling back to `%PUBLIC%'
keeps external download/extract tools on pure-ASCII paths while Emacs wide-char
file primitives move the verified `node.exe' into CACHE."
  (if (and (eq system-type 'windows-nt)
           (string-match-p "[^\000-\177]" cache))
      (let* ((pub (or (egaf-nodejs--env-dir "PUBLIC") "C:/Users/Public"))
             (cand (expand-file-name
                    (format "egaf-nodejs-stage-%d" (emacs-pid)) pub)))
        (condition-case nil
            (progn
              (make-directory cand t)
              cand)
          (error cache)))
    cache))

(defun egaf-nodejs--atomic-install-binary (src target-bin)
  "Atomically install extracted binary SRC to TARGET-BIN across drives/encodings."
  (make-directory (file-name-directory target-bin) t)
  (let ((tmp-dest (format "%s.tmp.%d" target-bin (emacs-pid))))
    (unwind-protect
        (progn
          (copy-file src tmp-dest t)
          (unless (eq system-type 'windows-nt)
            (set-file-modes tmp-dest #o755))
          (rename-file tmp-dest target-bin t))
      (when (file-exists-p tmp-dest)
        (ignore-errors (delete-file tmp-dest))))))

(defun egaf-nodejs--run-extract-chain (cmds staged-bin direct-bin target-bin cleanup last-err)
  "Try extraction CMDS sequentially until STAGED-BIN or DIRECT-BIN exists."
  (if (null cmds)
      (progn
        (funcall cleanup)
        (egaf-nodejs--finish-install
         nil nil (or last-err "解压失败 (所有解压方式均未成功)")))
    (let ((cmd (car cmds))
          (rest (cdr cmds))
          (process-connection-type nil)
          (err-buf (generate-new-buffer " *egaf-nodejs-extract*")))
      (setq egaf-nodejs--active-proc
            (make-process
             :name "egaf-nodejs-extract"
             :buffer err-buf
             :noquery t
             :command cmd
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (let* ((rc (process-exit-status proc))
                        (raw-out (when (buffer-live-p err-buf)
                                   (with-current-buffer err-buf
                                     (buffer-string))))
                        (out (egaf-nodejs--compact-err raw-out))
                        (src (and (eq (process-status proc) 'exit)
                                  (zerop rc)
                                  (cond ((file-exists-p staged-bin) staged-bin)
                                        ((file-exists-p direct-bin) direct-bin)
                                        (t nil)))))
                   (when (buffer-live-p err-buf) (kill-buffer err-buf))
                   (if (null src)
                       (egaf-nodejs--run-extract-chain
                        rest staged-bin direct-bin target-bin cleanup
                        (format "解压失败 (exit %s)%s"
                                rc (if (string-empty-p out) "" (concat ": " out))))
                     (condition-case err
                         (progn
                           (egaf-nodejs--atomic-install-binary src target-bin)
                           (funcall cleanup)
                           (let ((info (egaf-nodejs--probe-binary
                                        target-bin 18 'managed nil)))
                             (if (plist-get info :ok)
                                 (egaf-nodejs--finish-install t info nil)
                               (ignore-errors (delete-file target-bin))
                               (egaf-nodejs--finish-install
                                nil nil
                                (or (plist-get info :detail)
                                    "内置 Node.js 自检失败")))))
                       (error
                        (funcall cleanup)
                        (egaf-nodejs--finish-install
                         nil nil (error-message-string err)))))))))))))

(defun egaf-nodejs--install-extract-and-verify (archive spec target-bin stage-dir &optional stage-root)
  "Verify ARCHIVE SHA-256, extract single Node binary into TARGET-BIN, smoke-test."
  (let ((want-sha (downcase (plist-get spec :sha256)))
        (entry (plist-get spec :entry))
        (cleanup (lambda ()
                   (when (file-exists-p archive) (ignore-errors (delete-file archive)))
                   (when (file-directory-p stage-dir)
                     (ignore-errors (delete-directory stage-dir t)))
                   (when (and stage-root (file-directory-p stage-root))
                     (ignore-errors (delete-directory stage-root t))))))
    (egaf-nodejs--set-install-state t 'verifying "正在校验内置 Node.js SHA-256 完整性…")
    (let ((actual (condition-case err
                      (egaf-nodejs--file-sha256 archive)
                    (error
                     (funcall cleanup)
                     (egaf-nodejs--finish-install
                      nil nil (format "SHA-256 校验读取失败: %s" (error-message-string err)))
                     nil))))
      (when actual
        (if (not (string= actual want-sha))
            (progn
              (funcall cleanup)
              (egaf-nodejs--finish-install
               nil nil (format "安装包 SHA-256 不匹配 (got %s)" (substring actual 0 12))))
          (make-directory stage-dir t)
          (make-directory (file-name-directory target-bin) t)
          (let* ((staged-bin (expand-file-name entry stage-dir))
                 (direct-bin (expand-file-name (file-name-nondirectory target-bin) stage-dir))
                 (cmds (egaf-nodejs--extract-commands archive spec stage-dir direct-bin)))
            (if (null cmds)
                (progn
                  (funcall cleanup)
                  (egaf-nodejs--finish-install nil nil "系统缺少解压工具 (tar / powershell / unzip)"))
              (egaf-nodejs--set-install-state
               t 'extracting (format "正在解压 %s…" (file-name-nondirectory target-bin)))
              (egaf-nodejs--run-extract-chain
               cmds staged-bin direct-bin target-bin cleanup nil))))))))

(defun egaf-nodejs--download-mirror-step (urls idx total archive spec target-bin stage-dir &optional stage-root last-err)
  "Try downloading URLS starting at IDX into ARCHIVE asynchronously."
  (if (>= idx (length urls))
      (progn
        (when (file-exists-p archive) (ignore-errors (delete-file archive)))
        (when (and stage-root (file-directory-p stage-root))
          (ignore-errors (delete-directory stage-root t)))
        (egaf-nodejs--finish-install
         nil nil (format "所有镜像下载均失败%s"
                         (if (and last-err (not (string-empty-p last-err)))
                             (concat " (" last-err ")")
                           "，请检查网络连接或稍后重试"))))
    (let* ((url (nth idx urls))
           (host (or (url-host (url-generic-parse-url url)) "local")))
      (egaf-nodejs--set-install-state
       t 'downloading
       (format "正在下载内置 Node.js v%s (镜像 %d/%d: %s)…"
               egaf-nodejs--managed-version (1+ idx) total host))
      (make-directory (file-name-directory archive) t)
      (when (file-exists-p archive) (ignore-errors (delete-file archive)))
      (cond
       ((string-prefix-p "file://" url)
        (let ((src (egaf-nodejs--file-url-to-path url)))
          (if (and (not (string-empty-p src)) (file-readable-p src))
              (progn
                (copy-file src archive t)
                (egaf-nodejs--install-extract-and-verify
                 archive spec target-bin stage-dir stage-root))
            (egaf-nodejs--download-mirror-step
             urls (1+ idx) total archive spec target-bin stage-dir
             stage-root "file not readable"))))
       ((egaf-nodejs--download-commands url archive)
        (egaf-nodejs--run-download-cmds
         (egaf-nodejs--download-commands url archive)
         archive
         (lambda ()
           (egaf-nodejs--install-extract-and-verify
            archive spec target-bin stage-dir stage-root))
         (lambda (err-msg)
           (egaf-nodejs--download-mirror-step
            urls (1+ idx) total archive spec target-bin stage-dir
            stage-root err-msg))
         nil))
       (t
        (condition-case err
            (progn
              (url-copy-file url archive t)
              (if (and (file-exists-p archive)
                       (> (or (file-attribute-size (file-attributes archive)) 0) 0))
                  (egaf-nodejs--install-extract-and-verify
                   archive spec target-bin stage-dir stage-root)
                (egaf-nodejs--download-mirror-step
                 urls (1+ idx) total archive spec target-bin stage-dir
                 stage-root "empty download")))
          (error
           (egaf-nodejs--download-mirror-step
            urls (1+ idx) total archive spec target-bin stage-dir
            stage-root (error-message-string err)))))))))

(cl-defun egaf-nodejs-install-async (&key callback on-progress force program-var)
  "Asynchronously download and verify EGAF's shared portable Node.js 22 LTS.
CALLBACK is called with `(OK INFO ERR)' on completion.
ON-PROGRESS, if supplied, is called with state plists as stages progress.
PROGRAM-VAR, if supplied, is reset to `\"node\"' when it holds a broken path
so the newly installed managed runtime activates immediately.
Single-flight: concurrent calls attach to the active download."
  (let* ((plat (egfx-native-platform))
         (spec (egaf-nodejs--release-spec plat))
         (target-bin (egaf-nodejs--managed-target-path plat)))
    (cond
     ((null spec)
      (let ((msg (format "当前平台 %s 暂不支持自动下载内置 Node.js" plat)))
        (when (functionp callback) (funcall callback nil nil msg))))
     ((and (not force) (egaf-nodejs-managed-executable plat))
      (let ((info (egaf-nodejs--probe-binary target-bin 18 'managed nil)))
        (if (plist-get info :ok)
            (progn
              (egaf-nodejs--reset-broken-overrides (and program-var (list program-var)))
              (egaf-nodejs-invalidate-cache)
              (when (functionp callback) (funcall callback t info nil))
              (run-hook-with-args 'egaf-nodejs-ready-hook info))
          (egaf-nodejs-install-async
           :callback callback :on-progress on-progress
           :force t :program-var program-var))))
     ((plist-get egaf-nodejs--install-state :busy)
      (push (list callback on-progress program-var) egaf-nodejs--install-waiters)
      (when (functionp on-progress)
        (funcall on-progress (egaf-nodejs-install-state))))
     (t
      (push (list callback on-progress program-var) egaf-nodejs--install-waiters)
      (let* ((cache (egaf-nodejs-cache-dir))
             (stage-base (egaf-nodejs--staging-dir cache))
             (ext-stage-root (unless (equal stage-base cache) stage-base))
             (archive (expand-file-name
                       (format "part-%d-%s" (emacs-pid) (plist-get spec :archive))
                       stage-base))
             (stage-dir (expand-file-name
                         (format "stage-%d" (emacs-pid)) stage-base))
             (urls (egaf-nodejs--mirror-candidate-urls (plist-get spec :archive))))
        (egaf-nodejs--download-mirror-step
         urls 0 (length urls) archive spec target-bin stage-dir ext-stage-root)))))
  nil)

(defun egaf-nodejs-install (&optional force)
  "Install EGAF's shared portable Node.js 22 LTS runtime (non-blocking in GUI).
With prefix argument FORCE, re-download even if already cached."
  (interactive "P")
  (if noninteractive
      (let ((done nil)
            (result nil))
        (egaf-nodejs-install-async
         :force force
         :callback (lambda (ok info err)
                     (setq done t result (list ok info err))))
        (while (and (not done)
                    (or (process-live-p egaf-nodejs--active-proc)
                        (plist-get egaf-nodejs--install-state :busy)))
          (accept-process-output egaf-nodejs--active-proc 0.2))
        (unless (car result)
          (error "egaf-nodejs-install failed: %s" (nth 2 result)))
        (nth 1 result))
    (egaf-nodejs-install-async
     :force force
     :on-progress (lambda (st)
                    (let ((m (plist-get st :message)))
                      (when (and (stringp m) (not (string-empty-p m)))
                        (message "[egaf-nodejs] %s" m))))
     :callback (lambda (ok info err)
                 (if ok
                     (message "[egaf-nodejs] 内置 Node.js %s 安装完成: %s"
                              (plist-get info :version) (plist-get info :path))
                   (message "[egaf-nodejs] 安装失败: %s" err))))))

(defun egaf-nodejs-select-executable (&optional program-var)
  "Prompt for a local Node.js 18+ executable (or its directory) and persist it.
When PROGRAM-VAR (a symbol) is supplied, also updates that variable in the
current session.  Validates the chosen binary immediately and runs
`egaf-nodejs-ready-hook' so open EGAF apps auto-recover without restart."
  (interactive)
  (let* ((prompt (if (eq system-type 'windows-nt)
                     "选择 node.exe 或其所在目录: "
                   "选择 node 可执行文件或其所在目录: "))
         (init-dir (if (eq system-type 'windows-nt)
                       (or (cl-find-if #'file-directory-p
                                       '("C:/Program Files/nodejs"
                                         "C:/Program Files (x86)/nodejs"))
                           default-directory)
                     (or (cl-find-if #'file-directory-p '("/opt/homebrew/bin" "/usr/local/bin"))
                         default-directory)))
         (picked (read-file-name prompt init-dir nil t))
         (info (egaf-nodejs-info picked 18 t)))
    (if (plist-get info :ok)
        (let ((bin (plist-get info :path)))
          (egaf-nodejs--write-saved-path bin)
          (when (and (symbolp program-var) (boundp program-var))
            (set program-var bin))
          (egaf-nodejs-invalidate-cache)
          (run-hook-with-args 'egaf-nodejs-ready-hook info)
          (message "[egaf-nodejs] 已启用 Node.js %s (%s)"
                   (plist-get info :version) bin)
          info)
      (user-error "无效的 Node.js 路径: %s"
                  (or (plist-get info :detail) picked)))))

(provide 'egaf-nodejs)
;;; egaf-nodejs.el ends here
