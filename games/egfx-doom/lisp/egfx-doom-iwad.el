;;; egfx-doom-iwad.el --- WAD discovery and 1-click Freedoom open-source installer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Locates DOOM / Freedoom IWAD files on disk and provides 1-click installation
;; of the official free open-source Freedoom Phase 1 IWAD (`freedoom1.wad',
;; BSD-3-Clause) with zero proprietary assets.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'egfx-doom-backend)

(defgroup egfx-doom nil
  "Hardware-accelerated 3D Doom FPS host for Emacs."
  :group 'games
  :prefix "egfx-doom-")

(defcustom egfx-doom-wads-directory
  (expand-file-name "egfx-doom/wads" user-emacs-directory)
  "Directory storing DOOM / Freedoom `.wad' IWAD files."
  :type 'directory
  :group 'egfx-doom)

(defcustom egfx-doom-saves-directory
  (expand-file-name "egfx-doom/saves" user-emacs-directory)
  "Directory storing DOOM configuration and saved game slots."
  :type 'directory
  :group 'egfx-doom)

(defcustom egfx-doom-freedoom-url
  "https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip"
  "Official open-source Freedoom release archive URL (BSD-3-Clause)."
  :type 'string
  :group 'egfx-doom)

(defun egfx-doom-discover-wads ()
  "Return a sorted list of `.wad' files found in `egfx-doom-wads-directory'."
  (let ((dir (and (stringp egfx-doom-wads-directory)
                  (expand-file-name egfx-doom-wads-directory))))
    (if (and dir (file-directory-p dir))
        (sort (directory-files dir t "\\.wad\\'" t) #'string<)
      nil)))

(defun egfx-doom--download-file (url dest)
  "Download URL to DEST via `curl' or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part")))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (if-let* ((curl (executable-find "curl")))
              (let ((rc (call-process curl nil nil nil
                                      "-fsSL" "--connect-timeout" "15"
                                      "--max-time" "180"
                                      "-o" tmp url)))
                (unless (and (integerp rc) (= rc 0))
                  (signal 'egfx-doom-error
                          (list (format "Download failed (curl exit %s): %s" rc url)))))
            (url-copy-file url tmp t))
          (unless (and (file-exists-p tmp)
                       (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-doom-error (list (format "Empty download from %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-doom--extract-wads-from-zip (zip-path dest-dir)
  "Extract all `.wad' files from ZIP-PATH into DEST-DIR."
  (let ((stage (make-temp-file "egfx-doom-unzip-" t)))
    (unwind-protect
        (let ((rc
               (cond
                ((executable-find "unzip")
                 (call-process (executable-find "unzip") nil nil nil
                               "-o" zip-path "-d" stage))
                ((executable-find "tar")
                 (call-process (executable-find "tar") nil nil nil
                               "-xf" zip-path "-C" stage))
                (t
                 (signal 'egfx-doom-error
                         '("Neither `unzip' nor `tar' found to extract Freedoom archive"))))))
          (unless (and (integerp rc) (= rc 0))
            (signal 'egfx-doom-error
                    (list (format "Failed to extract %s (exit %s)" zip-path rc))))
          (make-directory dest-dir t)
          (let ((wads (directory-files-recursively stage "\\.wad\\'"))
                (installed nil))
            (dolist (w wads)
              (let ((out (expand-file-name (downcase (file-name-nondirectory w)) dest-dir)))
                (copy-file w out t)
                (push out installed)))
            (nreverse installed)))
      (ignore-errors (delete-directory stage t)))))

(defun egfx-doom-install-freedoom (&optional force)
  "Download and install free open-source Freedoom IWADs (Phase 1 & 2).
When FORCE is non-nil (or with prefix arg), re-download even if present.
Returns path to `freedoom1.wad'."
  (interactive "P")
  (let* ((dest-dir (expand-file-name egfx-doom-wads-directory))
         (p1 (expand-file-name "freedoom1.wad" dest-dir)))
    (if (and (not force)
             (file-exists-p p1)
             (> (file-attribute-size (file-attributes p1)) 0))
        (progn
          (message "egfx-doom: Freedoom already installed at %s" p1)
          p1)
      (let ((zip (make-temp-file "egfx-freedoom-" nil ".zip")))
        (unwind-protect
            (progn
              (message "egfx-doom: downloading Freedoom open-source IWAD...")
              (egfx-doom--download-file egfx-doom-freedoom-url zip)
              (let ((wads (egfx-doom--extract-wads-from-zip zip dest-dir)))
                (unless (file-exists-p p1)
                  (setq p1 (car wads)))
                (unless (and p1 (file-exists-p p1))
                  (signal 'egfx-doom-error
                          '("Freedoom archive did not contain any .wad files")))
                (message "egfx-doom: installed %d WAD(s) into %s" (length wads) dest-dir)
                p1))
          (when (file-exists-p zip)
            (ignore-errors (delete-file zip))))))))

(provide 'egfx-doom-iwad)
;;; egfx-doom-iwad.el ends here
