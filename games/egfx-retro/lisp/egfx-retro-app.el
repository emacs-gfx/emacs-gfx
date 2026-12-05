;;; egfx-retro-app.el --- Libretro core discovery, session launcher and doctor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Libretro-specific discovery and session orchestration built atop the generic
;; `egfx-retro-shell' buffer host: locates installed RetroArch/Libretro cores,
;; launches ROMs via `egfx-retro-open' or the built-in zero-ROM arcade demo via
;; `egfx-retro-demo', and provides `egfx-retro-doctor'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-retro-backend)
(require 'egfx-retro-shell)

(defcustom egfx-retro-cores-directory
  (pcase system-type
    ('darwin
     (list (expand-file-name "~/Library/Application Support/RetroArch/cores")
           "/opt/homebrew/lib/libretro"
           "/usr/local/lib/libretro"
           (expand-file-name "egfx-retro/cores" user-emacs-directory)))
    ('windows-nt
     (list (expand-file-name "RetroArch/cores" (or (getenv "APPDATA") "~"))
           "C:/RetroArch-Win64/cores"
           (expand-file-name "egfx-retro/cores" user-emacs-directory)))
    (_
     (list (expand-file-name "~/.config/retroarch/cores")
           "/usr/lib/libretro"
           "/usr/lib64/libretro"
           "/usr/local/lib/libretro"
           (expand-file-name "egfx-retro/cores" user-emacs-directory))))
  "Directory or list of directories searched for installed Libretro cores."
  :type '(choice directory (repeat directory))
  :group 'egfx-retro)

(defcustom egfx-retro-roms-directory
  (expand-file-name "egfx-retro/roms" user-emacs-directory)
  "Optional default directory used when prompting for a ROM in `egfx-retro-open'."
  :type '(choice (const :tag "Current directory" nil) directory)
  :group 'egfx-retro)

(defun egfx-retro-discover-cores ()
  "Return a sorted list of installed Libretro core paths found on disk."
  (let* ((dirs (if (listp egfx-retro-cores-directory)
                   egfx-retro-cores-directory
                 (list egfx-retro-cores-directory)))
         (ext (egfx-retro--module-extension))
         (rx (format "_libretro\\.%s\\'" (regexp-quote ext)))
         (found nil))
    (dolist (dir dirs)
      (when (and (stringp dir) (file-directory-p dir))
        (dolist (f (directory-files dir t rx))
          (when (file-regular-p f)
            (push f found)))))
    (sort (cl-remove-duplicates found :test #'equal) #'string<)))

(defun egfx-retro--launch-session (core-path rom-path title &optional filter-override)
  "Create an `egfx-retro' buffer for CORE-PATH and ROM-PATH titled TITLE."
  (let* ((buf-name (generate-new-buffer-name (format "*egfx-retro: %s*" title)))
         (buf (get-buffer-create buf-name))
         (win (progn
                (pop-to-buffer-same-window buf)
                (selected-window)))
         (fit egfx-retro-default-fit)
         (flt (or filter-override egfx-retro-default-filter)))
    (with-current-buffer buf
      (egfx-retro-mode)
      (setq egfx-retro--core-path core-path
            egfx-retro--rom-path rom-path
            egfx-retro--title title
            egfx-retro--fit fit
            egfx-retro--filter flt
            egfx-retro--speed 1.0
            egfx-retro--paused nil
            egfx-retro--muted nil
            egfx-retro--slot 1)
      (let ((cv (condition-case err
                    (egfx-retro--mount-canvas
                     win fit flt
                     (lambda (ev) (egfx-retro--handle-native-event buf ev)))
                  (error
                   (kill-buffer buf)
                   (signal (car err) (cdr err))))))
        (setq egfx-retro--canvas cv)
        (unless (eq (plist-get (egfx-canvas-info cv) :backend) 'mock)
          (make-directory egfx-retro-saves-directory t)
          (make-directory egfx-retro-system-directory t))
        (condition-case err
            (progn
              (egfx-retro--call cv 'set-keymap (egfx-retro--encode-keymap (egfx-retro--effective-keymap)))
              (ignore-errors (egfx-retro--call cv 'set-fit (symbol-name fit)))
              (egfx-retro--call cv 'set-volume (float egfx-retro-default-volume))
              (egfx-retro--call cv 'load
                                core-path
                                (or rom-path "")
                                (expand-file-name egfx-retro-system-directory)
                                (expand-file-name egfx-retro-saves-directory))
              (when-let* ((raw (egfx-retro--call cv 'stats))
                          (st (and (stringp raw) (egfx-retro--parse-stats raw))))
                (setq egfx-retro--frame-w (or (plist-get st :width) 0)
                      egfx-retro--frame-h (or (plist-get st :height) 0))))
          (error
           (egfx-close cv)
           (setq egfx-retro--canvas nil)
           (kill-buffer buf)
           (signal (car err) (cdr err))))
        (egfx-retro--refresh-hud buf)
        (unless (or noninteractive (eq (plist-get (egfx-canvas-info cv) :backend) 'mock))
          (if egfx-game-guide-auto-open
              (egfx-game-guide-show (egfx-retro--guide-spec))
            (run-at-time 0.06 nil
                         (lambda (b)
                           (when (and (buffer-live-p b) (eq (current-buffer) b))
                             (with-current-buffer b (egfx-retro--focus-canvas))))
                         buf)))))
    buf))

(defun egfx-retro-demo ()
  "Launch the built-in HD 960x600 60 FPS Retro Brick Breaker arcade demo.
Works out of the box with zero external Libretro cores or ROM files."
  (interactive)
  (egfx-retro--launch-session
   egfx-retro--builtin-demo-core nil "Retro Brick Breaker" 'linear))

(defun egfx-retro-open (core &optional rom)
  "Launch Libretro CORE with optional ROM file in a new `egfx-retro' buffer.
When called interactively, discovers installed Libretro cores automatically
and falls back to prompting for a core shared library path.  Leave ROM empty
for ROM-less Libretro cores (such as 2048)."
  (interactive
   (let* ((cores (egfx-retro-discover-cores))
          (chosen-core
           (if cores
               (let* ((alist (mapcar (lambda (p) (cons (file-name-nondirectory p) p)) cores))
                      (pick (completing-read "Libretro core: " (mapcar #'car alist) nil nil)))
                 (or (cdr (assoc pick alist)) (expand-file-name pick)))
             (read-file-name "Libretro core library: " nil nil t)))
          (rom-dir (and (stringp egfx-retro-roms-directory)
                        (file-directory-p egfx-retro-roms-directory)
                        (file-name-as-directory egfx-retro-roms-directory)))
          (raw-rom (read-file-name "ROM file (empty for none): " rom-dir ""))
          (chosen-rom (and (stringp raw-rom)
                           (not (string-empty-p raw-rom))
                           (not (file-directory-p raw-rom))
                           raw-rom)))
     (list chosen-core chosen-rom)))
  (let* ((core-abs (if (equal core egfx-retro--builtin-demo-core)
                       core
                     (expand-file-name core)))
         (rom-abs (and (stringp rom) (not (string-empty-p rom))
                       (expand-file-name rom)))
         (title (if rom-abs (file-name-base rom-abs) (file-name-base core-abs))))
    (unless (or (equal core-abs egfx-retro--builtin-demo-core)
                (eq egfx-default-backend 'mock)
                (file-exists-p core-abs))
      (user-error "Libretro core not found: %s" core-abs))
    (when (and rom-abs
               (not (eq egfx-default-backend 'mock))
               (not (file-exists-p rom-abs)))
      (user-error "ROM file not found: %s" rom-abs))
    (egfx-retro--launch-session core-abs rom-abs title)))

(defun egfx-retro-doctor ()
  "Display an interactive diagnostic report for `egfx-retro'."
  (interactive)
  (let* ((egfx-caps (egfx-capabilities))
         (mod-path (egfx-retro--load-module))
         (cores (egfx-retro-discover-cores))
         (report
          (list :gpu (plist-get egfx-caps :gpu)
                :gpu-api (plist-get egfx-caps :gpu-api)
                :native-module (and mod-path t)
                :native-module-path (and (stringp mod-path) mod-path)
                :native-module-error (and (not mod-path) egfx-retro--module-last-error)
                :provider-registered (and egfx-retro--egfx-registered t)
                :cores-count (length cores)
                :cores cores
                :saves-directory egfx-retro-saves-directory))
         (lines
          (list
           "egfx-retro Diagnostic Report"
           "============================"
           (format "egfx GPU backend:     %s%s"
                   (if (plist-get report :gpu) "ready" "unavailable")
                   (if-let* ((api (plist-get report :gpu-api)))
                       (format " (%s)" api) ""))
           (format "Native module:        %s"
                   (cond
                    ((plist-get report :native-module-path)
                     (plist-get report :native-module-path))
                    ((plist-get report :native-module) "loaded")
                    ((plist-get report :native-module-error)
                     (format "unavailable (%s)" (plist-get report :native-module-error)))
                    (t "unavailable")))
           (format "egfx ABI registered:  %s"
                   (if (plist-get report :provider-registered) "yes" "no"))
           (format "Built-in demo core:   ready (M-x egfx-retro-demo)")
           (format "Installed cores:      %d" (length cores))
           (format "Saves directory:      %s" egfx-retro-saves-directory)
           (format "Default fit / filter: %s / %s"
                   egfx-retro-default-fit egfx-retro-default-filter))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-retro-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n")
            (when cores
              (insert "\nDiscovered Libretro Cores:\n")
              (dolist (c cores)
                (insert "  - " c "\n"))))
          (special-mode)
          (goto-char (point-min))
          (display-buffer (current-buffer)))))
    report))

(provide 'egfx-retro-app)
;;; egfx-retro-app.el ends here
