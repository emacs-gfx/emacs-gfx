;;; egfx-retro-install.el --- 1-click Libretro core & legal open-source ROM installer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Platform-aware downloader for official Libretro Buildbot cores (mGBA,
;; Snes9x, FCEUmm, TIC-80, WASM-4, 2048, etc.) and curated legal free/open-source
;; homebrew ROMs, multi-file game archives, and ROM-less fantasy/arcade cores.
;; Uses system `curl' (or Emacs `url-copy-file'), direct `file://' copy for
;; offline archives, and `unzip'/`tar' with zero extra dependencies.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'egfx-game)
(require 'egfx-retro-backend)
(require 'egfx-retro-app)

(defcustom egfx-retro-buildbot-base-url
  "https://buildbot.libretro.com/nightly"
  "Base URL for official Libretro nightly core builds."
  :type 'string
  :group 'egfx-retro)

(defcustom egfx-retro-core-catalog
  '((:id "mgba"    :name "mGBA"    :system "Game Boy Advance" :exts (".gba" ".gb" ".gbc"))
    (:id "snes9x"  :name "Snes9x"  :system "Super Nintendo"   :exts (".sfc" ".smc"))
    (:id "fceumm"  :name "FCEUmm"  :system "NES / Famicom"    :exts (".nes"))
    (:id "tic80"   :name "TIC-80"  :system "TIC-80 Fantasy Console" :exts (".tic"))
    (:id "wasm4"   :name "WASM-4"  :system "WASM-4 Fantasy Console" :exts (".wasm"))
    (:id "2048"    :name "2048"    :system "Built-in Puzzle (ROM-less)" :exts ()))
  "Curated catalog of official Libretro cores available for 1-click install."
  :type '(repeat plist)
  :group 'egfx-retro)

(defcustom egfx-retro-game-catalog
  '((:id "celeste-gba"
     :title "Celeste Classic"
     :core "mgba"
     :filename "Celeste-Classic.gba"
     :url "https://github.com/JeffRuLz/Celeste-Classic-GBA/releases/download/v1.2/Celeste.Classic.v1.2.Homebrew.gba"
     :license "Open-source homebrew"
     :summary "PICO-8 原版像素攀岩动作，精准跳跃与空中冲刺攀登塞莱斯特山"
     :goal "操控 Madeline 攀登塞莱斯特山，用跳跃与八方向冲刺跨越机关、收集草莓到达山顶。"
     :controls-note "↑↓←→ 移动   Z 跳跃   X 冲刺   Enter 开始")
    (:id "apotris-gba"
     :title "Apotris"
     :core "mgba"
     :filename "Apotris.gba"
     :zip-member "Apotris.gba"
     :url "https://apotrisstorage.blob.core.windows.net/binaries/Apotris-v4.2.0GBA.zip"
     :license "Freeware / Open-source GBA Homebrew"
     :summary "面向手柄与键盘优化的现代俄罗斯方块，支持暂存、幽灵落点与多种模式"
     :goal "左右移动与旋转下落方块拼满整行消除，支持暂存、落点预览与 40 行竞速等 12 种模式。"
     :controls-note "← → 移动   ↑ 硬降   ↓ 软降   Z / X 旋转   Q / E 暂存   Enter 确认"))
  "Curated boutique catalog of high-aesthetic free/open-source retro games."
  :type '(repeat plist)
  :group 'egfx-retro)

(defun egfx-retro--install-cores-dir ()
  "Return writable directory where `egfx-retro-install-core' stores cores."
  (let ((default-dir (expand-file-name "egfx-retro/cores" user-emacs-directory)))
    (if (stringp egfx-retro-cores-directory)
        (expand-file-name egfx-retro-cores-directory)
      (or (cl-find-if (lambda (d)
                        (and (stringp d)
                             (string-match-p "egfx-retro" d)))
                      egfx-retro-cores-directory)
          default-dir))))

(defun egfx-retro--buildbot-platform-subpath (&optional sys-type sys-config)
  "Return Libretro Buildbot platform subpath for SYS-TYPE and SYS-CONFIG."
  (let ((st (or sys-type system-type))
        (cfg (downcase (or sys-config system-configuration ""))))
    (pcase st
      ('darwin
       (if (string-match-p "aarch64\\|arm64" cfg)
           "apple/osx/arm64"
         "apple/osx/x86_64"))
      ('windows-nt
       (if (string-match-p "x86_64\\|amd64\\|64" cfg)
           "windows/x86_64"
         "windows/x86"))
      (_
       (if (string-match-p "aarch64\\|arm64" cfg)
           "linux/arm64"
         "linux/x86_64")))))

(defun egfx-retro-core-download-url (core-id &optional sys-type sys-config)
  "Return official Libretro Buildbot zip URL for CORE-ID.
Optional SYS-TYPE and SYS-CONFIG override host platform detection."
  (let* ((st (or sys-type system-type))
         (ext (pcase st
                ('darwin "dylib")
                ('windows-nt "dll")
                (_ "so")))
         (subpath (egfx-retro--buildbot-platform-subpath st sys-config))
         (base (string-remove-suffix "/" egfx-retro-buildbot-base-url)))
    (format "%s/%s/latest/%s_libretro.%s.zip" base subpath core-id ext)))

(defun egfx-retro--file-url-to-path (url)
  "Convert a `file://' URL into a local filesystem path, or nil if not `file://'.
Handles standard `file:///abs/path', `file://localhost/abs/path', and Windows
drive paths (`file:///C:/...' and `file://C:/...')."
  (when (and (stringp url)
             (string-match "\\`file://\\([^/]*\\)\\(/.*\\)\\'" url))
    (let* ((host (match-string 1 url))
           (raw (url-unhex-string (match-string 2 url))))
      (cond
       ;; Windows drive encoded in host segment: file://C:/path
       ((string-match "\\`[A-Za-z]:\\'" host)
        (concat host raw))
       ;; Windows drive encoded with leading slash: file:///C:/path
       ((and (or (string-empty-p host) (string= (downcase host) "localhost"))
             (string-match "\\`/\\([A-Za-z]:/.*\\)\\'" raw))
        (match-string 1 raw))
       ((or (string-empty-p host) (string= (downcase host) "localhost"))
        raw)
       (t (concat "//" host raw))))))

(defun egfx-retro--archive-extension (url)
  "Infer archive file extension from URL, defaulting to `.zip'."
  (let ((clean (downcase (replace-regexp-in-string "[?#].*\\'" "" (or url "")))))
    (cond
     ((string-suffix-p ".tar.gz" clean) ".tar.gz")
     ((string-suffix-p ".tgz" clean) ".tgz")
     ((string-suffix-p ".tar.xz" clean) ".tar.xz")
     ((string-suffix-p ".tar.bz2" clean) ".tar.bz2")
     ((string-suffix-p ".tar" clean) ".tar")
     (t ".zip"))))

(defun egfx-retro--download-file (url dest)
  "Download URL to local path DEST using `file://', `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part"))
        (local-src (egfx-retro--file-url-to-path url)))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (cond
           (local-src
            (unless (file-exists-p local-src)
              (signal 'egfx-retro-error
                      (list (format "Local archive not found: %s" local-src))))
            (copy-file local-src tmp t))
           ((executable-find "curl")
            (let ((rc (call-process (executable-find "curl") nil nil nil
                                    "-fsSL" "--connect-timeout" "15"
                                    "--max-time" "120"
                                    "-o" tmp url)))
              (unless (and (integerp rc) (= rc 0))
                (signal 'egfx-retro-error
                        (list (format "Download failed (curl exit %s): %s" rc url))))))
           (t
            (url-copy-file url tmp t)))
          (unless (and (file-exists-p tmp) (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-retro-error (list (format "Downloaded empty file from %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-retro--extract-archive (archive-path dest-dir &optional preserve-tree)
  "Extract ARCHIVE-PATH into DEST-DIR.
Supports `.zip' (using `unzip -o' with subdirectory tree preserved when
PRESERVE-TREE is non-nil or `-j' flat extraction when nil, falling back to
`tar -xf') and `.tar.gz' / `.tgz' / `.tar.xz' / `.tar.bz2' / `.tar' (`tar -xf')."
  (make-directory dest-dir t)
  (let* ((lower (downcase archive-path))
         (is-tar (string-match-p "\\.\\(tar\\(\\.\\(gz\\|xz\\|bz2\\)\\)?\\|tgz\\)\\'" lower))
         (rc
          (cond
           (is-tar
            (let ((tar (executable-find "tar")))
              (unless tar
                (signal 'egfx-retro-error
                        '("`tar' not found to extract archive")))
              (call-process tar nil nil nil "-xf" archive-path "-C" dest-dir)))
           ((executable-find "unzip")
            (if preserve-tree
                (call-process (executable-find "unzip") nil nil nil
                              "-o" archive-path "-d" dest-dir)
              (call-process (executable-find "unzip") nil nil nil
                            "-o" "-j" archive-path "-d" dest-dir)))
           ((executable-find "tar")
            (call-process (executable-find "tar") nil nil nil
                          "-xf" archive-path "-C" dest-dir))
           (t
            (signal 'egfx-retro-error
                    '("Neither `unzip' nor `tar' found to extract archive"))))))
    (unless (and (integerp rc) (= rc 0))
      (signal 'egfx-retro-error
              (list (format "Failed to extract %s (exit %s)" archive-path rc))))))

(defun egfx-retro--extract-zip (zip-path dest-dir)
  "Extract ZIP-PATH flat into DEST-DIR."
  (egfx-retro--extract-archive zip-path dest-dir nil))

(defun egfx-retro--roms-dir ()
  "Return expanded directory storing downloaded ROMs and game data folders."
  (expand-file-name (or egfx-retro-roms-directory "egfx-retro/roms")
                    user-emacs-directory))

(defun egfx-retro--resolve-entry-file (base-dir entry-file)
  "Locate ENTRY-FILE under BASE-DIR (directly or one top-level folder deep)."
  (when (and (stringp base-dir) (stringp entry-file)
             (not (string-empty-p entry-file))
             (file-directory-p base-dir))
    (let ((direct (expand-file-name entry-file base-dir)))
      (if (and (file-regular-p direct)
               (> (file-attribute-size (file-attributes direct)) 0))
          direct
        (catch 'found
          (dolist (child (directory-files base-dir t "\\`[^.]"))
            (when (and (file-directory-p child)
                       (not (string= (file-name-nondirectory child) "__MACOSX")))
              (let ((cand (expand-file-name entry-file child)))
                (when (and (file-regular-p cand)
                           (> (file-attribute-size (file-attributes cand)) 0))
                  (throw 'found cand)))))
          nil)))))

(defun egfx-retro--game-entry-romless-p (entry)
  "Return non-nil when catalog ENTRY declares a ROM-less core."
  (and (or (plist-get entry :romless) (plist-get entry :rom-less)) t))

(defun egfx-retro--game-content-path (entry)
  "Return installed on-disk entry file path for catalog ENTRY, or nil."
  (let ((extract-dir (plist-get entry :extract-dir))
        (entry-file (plist-get entry :entry-file))
        (filename (plist-get entry :filename))
        (roms-dir (egfx-retro--roms-dir)))
    (cond
     ((and (stringp extract-dir) (not (string-empty-p extract-dir))
           (stringp entry-file) (not (string-empty-p entry-file)))
      (egfx-retro--resolve-entry-file
       (expand-file-name extract-dir roms-dir) entry-file))
     ((and (stringp filename) (not (string-empty-p filename)))
      (let ((dest (expand-file-name filename roms-dir)))
        (when (and (file-regular-p dest)
                   (> (file-attribute-size (file-attributes dest)) 0))
          dest)))
     (t nil))))

(defun egfx-retro--find-installed-core (core-id)
  "Return installed shared-library path for CORE-ID, or nil."
  (let ((target (format "%s_libretro.%s" core-id (egfx-retro--module-extension))))
    (cl-find-if (lambda (p)
                  (string= (file-name-nondirectory p) target))
                (egfx-retro-discover-cores))))

(defun egfx-retro-game-installed-path (game-id)
  "Return installed entry path for catalog GAME-ID, `t' for ROM-less cores, or nil.
Returns non-nil only when both the matching Libretro core and game content
\(when required) are present on disk."
  (when-let* ((entry (cl-find-if (lambda (g) (equal (plist-get g :id) game-id))
                                 egfx-retro-game-catalog))
              (core-id (plist-get entry :core)))
    (when (egfx-retro--find-installed-core core-id)
      (if (egfx-retro--game-entry-romless-p entry)
          t
        (egfx-retro--game-content-path entry)))))

(defun egfx-retro-install-core (core-id &optional force)
  "Download and install official Libretro core CORE-ID from Libretro Buildbot.
When FORCE is non-nil (or with prefix arg), re-download even if installed.
Returns the installed core shared library path."
  (interactive
   (let* ((choices
           (mapcar (lambda (c)
                     (cons (format "%-8s %-10s  %s"
                                   (plist-get c :id)
                                   (plist-get c :name)
                                   (plist-get c :system))
                           (plist-get c :id)))
                   egfx-retro-core-catalog))
          (pick (completing-read
                 (egfx-game-t "Install Libretro core: " "安装 Libretro 核心: ")
                 choices nil nil)))
     (list (or (cdr (assoc pick choices)) (string-trim pick))
           current-prefix-arg)))
  (let* ((id (string-trim (format "%s" core-id)))
         (existing (and (not force) (egfx-retro--find-installed-core id))))
    (if existing
        (progn
          (message "%s" (egfx-game-t
                         (format "egfx-retro: core %s already installed at %s" id existing)
                         (format "egfx-retro：核心 %s 已安装于 %s" id existing)))
          existing)
      (let* ((dest-dir (egfx-retro--install-cores-dir))
             (ext (egfx-retro--module-extension))
             (lib-path (expand-file-name (format "%s_libretro.%s" id ext) dest-dir))
             (url (egfx-retro-core-download-url id))
             (zip-file (make-temp-file (format "egfx-retro-%s-" id) nil ".zip")))
        (unwind-protect
            (progn
              (message "%s" (egfx-game-t
                             (format "egfx-retro: downloading %s..." url)
                             (format "egfx-retro：正在下载 %s..." url)))
              (egfx-retro--download-file url zip-file)
              (egfx-retro--extract-archive zip-file dest-dir nil)
              (unless (file-exists-p lib-path)
                (signal 'egfx-retro-error
                        (list (format "Core archive did not contain %s"
                                      (file-name-nondirectory lib-path)))))
              (when (and (eq system-type 'darwin) (executable-find "codesign"))
                (ignore-errors
                  (call-process "codesign" nil nil nil "--force" "--sign" "-" lib-path)))
              (message "%s" (egfx-game-t
                             (format "egfx-retro: installed %s -> %s" id lib-path)
                             (format "egfx-retro：已安装 %s -> %s" id lib-path)))
              lib-path)
          (when (file-exists-p zip-file)
            (ignore-errors (delete-file zip-file))))))))

(defun egfx-retro-install-game (game-id &optional launch)
  "Install legal open-source game GAME-ID and its matching Libretro core.
Supports single ROM entries (`:filename' with optional `:zip-member'),
multi-file archive directories (`:extract-dir' and `:entry-file'), and
ROM-less cores (`:romless t').  Any `:core-options' alist declared on the
catalog entry is applied automatically when launching.
When LAUNCH is non-nil (default when called interactively), launch the game
immediately after installation.  Returns plist `(:id ID :core PATH :rom PATH)'."
  (interactive
   (let* ((choices
           (mapcar (lambda (g)
                     (cons (format "%-30s [%s]  %s"
                                   (plist-get g :title)
                                   (plist-get g :core)
                                   (or (plist-get g :summary) ""))
                           (plist-get g :id)))
                   egfx-retro-game-catalog))
          (pick (completing-read
                 (egfx-game-t "Install & play free retro game: " "安装并游玩免费复古游戏: ")
                 choices nil t)))
     (list (cdr (assoc pick choices)) t)))
  (let ((entry (cl-find-if (lambda (g) (equal (plist-get g :id) game-id))
                           egfx-retro-game-catalog)))
    (unless entry
      (user-error "%s" (egfx-game-t
                        (format "Unknown retro catalog game: %s" game-id)
                        (format "未知复古游戏条目：%s" game-id))))
    (let* ((core-id (plist-get entry :core))
           (core-path (egfx-retro-install-core core-id))
           (romless (egfx-retro--game-entry-romless-p entry))
           (rom-path nil))
      (unless romless
        (setq rom-path (egfx-retro--game-content-path entry))
        (unless rom-path
          (let ((extract-dir (plist-get entry :extract-dir))
                (entry-file (plist-get entry :entry-file))
                (roms-dir (egfx-retro--roms-dir))
                (url (plist-get entry :url)))
            (message "%s" (egfx-game-t
                           (format "egfx-retro: downloading %s..." (plist-get entry :title))
                           (format "egfx-retro：正在下载 %s..." (plist-get entry :title))))
            (cond
             ((and (stringp extract-dir) (not (string-empty-p extract-dir))
                   (stringp entry-file) (not (string-empty-p entry-file)))
              (let* ((target-dir (expand-file-name extract-dir roms-dir))
                     (ext (egfx-retro--archive-extension url))
                     (tmp-archive (make-temp-file "egfx-retro-pkg-" nil ext)))
                (unwind-protect
                    (progn
                      (egfx-retro--download-file url tmp-archive)
                      (egfx-retro--extract-archive tmp-archive target-dir t)
                      (let ((resolved (egfx-retro--resolve-entry-file target-dir entry-file)))
                        (unless resolved
                          (signal 'egfx-retro-error
                                  (list (format "Game archive did not contain %s" entry-file))))
                        (setq rom-path resolved)))
                  (when (file-exists-p tmp-archive)
                    (ignore-errors (delete-file tmp-archive))))))
             (t
              (let* ((dest (expand-file-name (plist-get entry :filename) roms-dir))
                     (zip-member (plist-get entry :zip-member)))
                (if (and (stringp zip-member) (not (string-empty-p zip-member)))
                    (let* ((ext (egfx-retro--archive-extension url))
                           (tmp-archive (make-temp-file "egfx-retro-rom-" nil ext))
                           (tmp-dir (make-temp-file "egfx-retro-rom-dir-" t))
                           (preserve (and (string-match-p "/" zip-member) t)))
                      (unwind-protect
                          (progn
                            (egfx-retro--download-file url tmp-archive)
                            (egfx-retro--extract-archive tmp-archive tmp-dir preserve)
                            (let ((extracted (or (egfx-retro--resolve-entry-file tmp-dir zip-member)
                                                 (expand-file-name zip-member tmp-dir))))
                              (unless (file-exists-p extracted)
                                (signal 'egfx-retro-error
                                        (list (format "ROM archive did not contain %s" zip-member))))
                              (make-directory roms-dir t)
                              (copy-file extracted dest t)))
                        (when (file-exists-p tmp-archive) (ignore-errors (delete-file tmp-archive)))
                        (when (file-directory-p tmp-dir) (ignore-errors (delete-directory tmp-dir t)))))
                  (egfx-retro--download-file url dest))
                (setq rom-path dest)))))))
      (when launch
        (egfx-retro--launch-session
         core-path rom-path
         (or (plist-get entry :title) game-id)
         nil
         (plist-get entry :core-options)
         game-id))
      (list :id game-id :core core-path :rom rom-path))))

(provide 'egfx-retro-install)
;;; egfx-retro-install.el ends here
