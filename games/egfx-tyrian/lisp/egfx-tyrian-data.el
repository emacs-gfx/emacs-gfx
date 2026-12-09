;;; egfx-tyrian-data.el --- Tyrian 2.1 freeware data discovery & 1-click installer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Locates Tyrian 2.1 data files on disk and provides 1-click download and
;; lowercase-normalized extraction of the official freeware Tyrian 2.1 archive
;; (`tyrian21.zip') released by Jason Emery.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'egfx-game)
(require 'egfx-tyrian-backend)

(defgroup egfx-tyrian nil
  "Hardware-accelerated native OpenTyrian arcade shoot-'em-up host for Emacs."
  :group 'games
  :prefix "egfx-tyrian-")

(defcustom egfx-tyrian-data-directory
  (expand-file-name "egfx-tyrian/data" user-emacs-directory)
  "Directory storing Tyrian 2.1 game data files (`tyrian1.lvl', `music.mus', ...)."
  :type 'directory
  :group 'egfx-tyrian)

(defcustom egfx-tyrian-saves-directory
  (expand-file-name "egfx-tyrian/saves" user-emacs-directory)
  "Directory storing OpenTyrian configuration and saved campaigns."
  :type 'directory
  :group 'egfx-tyrian)

(defcustom egfx-tyrian-data-url
  "https://camanis.net/tyrian/tyrian21.zip"
  "Official freeware Tyrian 2.1 data archive URL."
  :type 'string
  :group 'egfx-tyrian)

(defconst egfx-tyrian--required-files
  '("tyrian1.lvl" "tyrian.shp" "palette.dat" "music.mus" "tyrian.snd")
  "Core lowercase data files expected inside a valid Tyrian 2.1 data directory.")

(defun egfx-tyrian--nonempty-file-p (path)
  "Return non-nil when PATH exists and has non-zero byte size."
  (and (stringp path)
       (file-exists-p path)
       (> (or (file-attribute-size (file-attributes path)) 0) 0)))

(defun egfx-tyrian-data-ready-p (&optional dir)
  "Return non-nil when DIR (or `egfx-tyrian-data-directory') has Tyrian 2.1 data."
  (let ((root (expand-file-name (or dir egfx-tyrian-data-directory))))
    (and (file-directory-p root)
         (cl-every (lambda (f)
                     (egfx-tyrian--nonempty-file-p (expand-file-name f root)))
                   egfx-tyrian--required-files))))

(defun egfx-tyrian--find-extractor ()
  "Return `(KIND . PROGRAM)' for extracting ZIP archives across OSes."
  (let ((win-tar (and (eq system-type 'windows-nt)
                      (let ((sys (or (getenv "SystemRoot") "C:/Windows")))
                        (let ((cand (expand-file-name "System32/tar.exe" sys)))
                          (and (file-executable-p cand) cand))))))
    (cond
     (win-tar (cons 'tar win-tar))
     ((executable-find "unzip") (cons 'unzip (executable-find "unzip")))
     ((executable-find "tar") (cons 'tar (executable-find "tar")))
     (t nil))))

(defun egfx-tyrian--download-file (url dest)
  "Download URL to DEST via `file://', `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (cond
           ((string-prefix-p "file://" url)
            (let ((src (url-unhex-string (substring url 7))))
              (unless (file-readable-p src)
                (signal 'egfx-tyrian-error (list (format "Archive not readable: %s" src))))
              (copy-file src tmp t)))
           ((executable-find "curl")
            (let ((rc (call-process (executable-find "curl") nil nil nil
                                    "-fsSL" "--retry" "2" "--connect-timeout" "15"
                                    "--max-time" "180" "-o" tmp url)))
              (unless (and (integerp rc) (= rc 0))
                (signal 'egfx-tyrian-error
                        (list (format "Download failed (curl exit %s): %s" rc url))))))
           (t
            (url-copy-file url tmp t)))
          (unless (egfx-tyrian--nonempty-file-p tmp)
            (signal 'egfx-tyrian-error (list (format "Empty download from %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-tyrian--extract-data-from-zip (zip-path dest-dir)
  "Extract Tyrian 2.1 files from ZIP-PATH into DEST-DIR with lowercase names."
  (let ((ext (egfx-tyrian--find-extractor))
        (stage (make-temp-file "egfx-tyrian-unzip-" t)))
    (unless ext
      (signal 'egfx-tyrian-error
              '("Neither `unzip' nor `tar' found to extract Tyrian 2.1 archive")))
    (unwind-protect
        (let ((rc (if (eq (car ext) 'unzip)
                      (call-process (cdr ext) nil nil nil "-oq" zip-path "-d" stage)
                    (call-process (cdr ext) nil nil nil "-xf" zip-path "-C" stage))))
          (unless (and (integerp rc) (= rc 0))
            (signal 'egfx-tyrian-error
                    (list (format "Failed to extract %s (exit %s)" zip-path rc))))
          (make-directory dest-dir t)
          (let* ((all-files (directory-files-recursively stage "." nil))
                 (installed 0))
            (dolist (src all-files)
              (when (file-regular-p src)
                (let* ((base (downcase (file-name-nondirectory src)))
                       (out (expand-file-name base dest-dir)))
                  (unless (string-prefix-p "." base)
                    (copy-file src out t)
                    (setq installed (1+ installed))))))
            (unless (egfx-tyrian-data-ready-p dest-dir)
              (signal 'egfx-tyrian-error
                      (list (format "Archive %s did not contain Tyrian 2.1 data files"
                                    zip-path))))
            installed))
      (ignore-errors (delete-directory stage t)))))

(defun egfx-tyrian-install-data (&optional force)
  "Download and install freeware Tyrian 2.1 data into `egfx-tyrian-data-directory'.
When FORCE is non-nil (or with prefix arg), re-download even if installed.
Returns the installed data directory path."
  (interactive "P")
  (let ((dest-dir (expand-file-name egfx-tyrian-data-directory)))
    (if (and (not force) (egfx-tyrian-data-ready-p dest-dir))
        (progn
          (message "%s"
                   (format (egfx-game-t
                            "egfx-tyrian: Tyrian 2.1 data already installed at %s"
                            "egfx-tyrian: Tyrian 2.1 数据包已安装于 %s")
                           dest-dir))
          dest-dir)
      (let ((zip (make-temp-file "egfx-tyrian21-" nil ".zip")))
        (unwind-protect
            (progn
              (message "%s"
                       (egfx-game-t
                        "egfx-tyrian: downloading freeware Tyrian 2.1 data (~4.6 MB)..."
                        "egfx-tyrian: 正在下载免费开源版 Tyrian 2.1 数据包（约 4.6 MB）..."))
              (egfx-tyrian--download-file egfx-tyrian-data-url zip)
              (let ((count (egfx-tyrian--extract-data-from-zip zip dest-dir)))
                (message "%s"
                         (format (egfx-game-t
                                  "egfx-tyrian: installed %d data file(s) into %s"
                                  "egfx-tyrian: 已安装 %d 个数据文件到 %s")
                                 count dest-dir))
                dest-dir))
          (when (file-exists-p zip)
            (ignore-errors (delete-file zip))))))))

(provide 'egfx-tyrian-data)
;;; egfx-tyrian-data.el ends here
