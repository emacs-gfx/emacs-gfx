;;; egfx-retro-install.el --- 1-click Libretro core & legal open-source ROM installer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Platform-aware downloader for official Libretro Buildbot cores (mGBA,
;; Snes9x, FCEUmm, TIC-80, WASM-4, 2048) and curated legal free/open-source
;; homebrew ROMs and fantasy console cartridges.  Uses system `curl' (or
;; Emacs `url-copy-file') and `unzip'/`tar' with zero extra dependencies.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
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
     :title "Celeste Classic (GBA Homebrew)"
     :core "mgba"
     :filename "Celeste-Classic.gba"
     :url "https://github.com/JeffRuLz/Celeste-Classic-GBA/releases/download/v1.2/Celeste.Classic.v1.2.Homebrew.gba"
     :license "Open-source homebrew"
     :summary "Classic mountain platformer ported natively to Game Boy Advance")
    (:id "2048"
     :title "2048"
     :core "2048"
     :rom-less t
     :license "MIT"
     :summary "ROM-less Libretro 2048 sliding-tile puzzle core")
    (:id "wasm4-antcopter"
     :title "Antcopter (WASM-4)"
     :core "wasm4"
     :filename "antcopter.wasm"
     :url "https://wasm4.org/carts/antcopter.wasm"
     :license "Open-source WASM-4 Showcase"
     :summary "Crisp 64KB WASM-4 helicopter rescue action cartridge")
    (:id "wasm4-watris"
     :title "Watris (WASM-4)"
     :core "wasm4"
     :filename "watris.wasm"
     :url "https://wasm4.org/carts/watris.wasm"
     :license "Open-source WASM-4 Showcase"
     :summary "Fast falling-block puzzle cartridge for WASM-4")
    (:id "wasm4-snake"
     :title "Snake (WASM-4)"
     :core "wasm4"
     :filename "snake.wasm"
     :url "https://wasm4.org/carts/snake.wasm"
     :license "Open-source WASM-4 Showcase"
     :summary "Classic arcade snake cartridge for WASM-4")
    (:id "wasm4-minesweeper"
     :title "Minesweeper (WASM-4)"
     :core "wasm4"
     :filename "minesweeper.wasm"
     :url "https://wasm4.org/carts/minesweeper.wasm"
     :license "Open-source WASM-4 Showcase"
     :summary "Retro pixel minesweeper cartridge for WASM-4")
    (:id "tic80-bunny"
     :title "TIC-80 Bunny Demo"
     :core "tic80"
     :filename "tic80-bunny.tic"
     :url "https://raw.githubusercontent.com/nesbox/TIC-80/main/templates/nim/demo/bunny.tic"
     :license "MIT (TIC-80)"
     :summary "Official TIC-80 fantasy console demo cartridge"))
  "Curated catalog of legal free/open-source ROMs and fantasy console carts."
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

(defun egfx-retro--download-file (url dest)
  "Download URL to local path DEST using `curl' or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (if-let* ((curl (executable-find "curl")))
              (let ((rc (call-process curl nil nil nil
                                      "-fsSL" "--connect-timeout" "15"
                                      "--max-time" "120"
                                      "-o" tmp url)))
                (unless (and (integerp rc) (= rc 0))
                  (signal 'egfx-retro-error
                          (list (format "Download failed (curl exit %s): %s" rc url)))))
            (url-copy-file url tmp t))
          (unless (and (file-exists-p tmp) (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-retro-error (list (format "Downloaded empty file from %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-retro--extract-zip (zip-path dest-dir)
  "Extract ZIP-PATH into DEST-DIR using `unzip' or `tar'."
  (make-directory dest-dir t)
  (let ((rc
         (cond
          ((executable-find "unzip")
           (call-process (executable-find "unzip") nil nil nil
                         "-o" "-j" zip-path "-d" dest-dir))
          ((executable-find "tar")
           (call-process (executable-find "tar") nil nil nil
                         "-xf" zip-path "-C" dest-dir))
          (t
           (signal 'egfx-retro-error
                   '("Neither `unzip' nor `tar' found to extract Libretro core zip"))))))
    (unless (and (integerp rc) (= rc 0))
      (signal 'egfx-retro-error
              (list (format "Failed to extract %s (exit %s)" zip-path rc))))))

(defun egfx-retro--find-installed-core (core-id)
  "Return installed shared-library path for CORE-ID, or nil."
  (let ((target (format "%s_libretro.%s" core-id (egfx-retro--module-extension))))
    (cl-find-if (lambda (p)
                  (string= (file-name-nondirectory p) target))
                (egfx-retro-discover-cores))))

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
          (pick (completing-read "Install Libretro core: " choices nil nil)))
     (list (or (cdr (assoc pick choices)) (string-trim pick))
           current-prefix-arg)))
  (let* ((id (string-trim (format "%s" core-id)))
         (existing (and (not force) (egfx-retro--find-installed-core id))))
    (if existing
        (progn
          (message "egfx-retro: core %s already installed at %s" id existing)
          existing)
      (let* ((dest-dir (egfx-retro--install-cores-dir))
             (ext (egfx-retro--module-extension))
             (lib-path (expand-file-name (format "%s_libretro.%s" id ext) dest-dir))
             (url (egfx-retro-core-download-url id))
             (zip-file (make-temp-file (format "egfx-retro-%s-" id) nil ".zip")))
        (unwind-protect
            (progn
              (message "egfx-retro: downloading %s..." url)
              (egfx-retro--download-file url zip-file)
              (egfx-retro--extract-zip zip-file dest-dir)
              (unless (file-exists-p lib-path)
                (signal 'egfx-retro-error
                        (list (format "Core archive did not contain %s"
                                      (file-name-nondirectory lib-path)))))
              (when (and (eq system-type 'darwin) (executable-find "codesign"))
                (ignore-errors
                  (call-process "codesign" nil nil nil "--force" "--sign" "-" lib-path)))
              (message "egfx-retro: installed %s -> %s" id lib-path)
              lib-path)
          (when (file-exists-p zip-file)
            (ignore-errors (delete-file zip-file))))))))

(defun egfx-retro-install-game (game-id &optional launch)
  "Install legal open-source game GAME-ID and its matching Libretro core.
When LAUNCH is non-nil (default when called interactively), launch the game
immediately after installation.  Returns plist `(:core PATH :rom PATH)'."
  (interactive
   (let* ((choices
           (mapcar (lambda (g)
                     (cons (format "%-30s [%s]  %s"
                                   (plist-get g :title)
                                   (plist-get g :core)
                                   (plist-get g :summary))
                           (plist-get g :id)))
                   egfx-retro-game-catalog))
          (pick (completing-read "Install & play free retro game: " choices nil t)))
     (list (cdr (assoc pick choices)) t)))
  (let ((entry (cl-find-if (lambda (g) (equal (plist-get g :id) game-id))
                           egfx-retro-game-catalog)))
    (unless entry
      (user-error "Unknown retro catalog game: %s" game-id))
    (let* ((core-id (plist-get entry :core))
           (core-path (egfx-retro-install-core core-id))
           (rom-path nil))
      (unless (plist-get entry :rom-less)
        (let* ((roms-dir (expand-file-name
                          (or egfx-retro-roms-directory "egfx-retro/roms")
                          user-emacs-directory))
               (dest (expand-file-name (plist-get entry :filename) roms-dir)))
          (unless (and (file-exists-p dest)
                       (> (file-attribute-size (file-attributes dest)) 0))
            (message "egfx-retro: downloading %s..." (plist-get entry :title))
            (egfx-retro--download-file (plist-get entry :url) dest))
          (setq rom-path dest)))
      (when launch
        (egfx-retro-open core-path rom-path))
      (list :id game-id :core core-path :rom rom-path))))

(provide 'egfx-retro-install)
;;; egfx-retro-install.el ends here
