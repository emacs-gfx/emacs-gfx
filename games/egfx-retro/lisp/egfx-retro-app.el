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
(require 'egfx-game)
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

(defun egfx-retro--launch-session (core-path rom-path title
                                             &optional filter-override core-options game-id)
  "Create an `egfx-retro' buffer for CORE-PATH and ROM-PATH titled TITLE.
Optional FILTER-OVERRIDE overrides `egfx-retro-default-filter'.
Optional CORE-OPTIONS is an alist of `(KEY . VALUE)' core options applied
before loading the core.  Optional GAME-ID identifies the catalog entry."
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
            egfx-retro--game-id game-id
            egfx-retro--title title
            egfx-retro--fit fit
            egfx-retro--filter flt
            egfx-retro--shader 'none
            egfx-retro--core-options nil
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
              (dolist (opt core-options)
                (when (and (consp opt) (car opt) (cdr opt))
                  (let ((k (format "%s" (car opt)))
                        (v (format "%s" (cdr opt))))
                    (egfx-retro--call cv 'set-option k v)
                    (setq egfx-retro--core-options
                          (cons (cons k v) (assoc-delete-all k egfx-retro--core-options))))))
              (egfx-retro--call cv 'load
                                core-path
                                (or rom-path "")
                                (expand-file-name egfx-retro-system-directory)
                                (expand-file-name egfx-retro-saves-directory))
              (when-let* ((raw (egfx-retro--call cv 'stats))
                          (st (and (stringp raw) (egfx-retro--parse-stats raw))))
                (setq egfx-retro--frame-w (or (plist-get st :width) 0)
                      egfx-retro--frame-h (or (plist-get st :height) 0))
                (when-let* ((sh (plist-get st :shader)))
                  (setq egfx-retro--shader sh))))
          (error
           (egfx-close cv)
           (setq egfx-retro--canvas nil)
           (kill-buffer buf)
           (signal (car err) (cdr err))))
        (egfx-game-shell-register-session
         :buffer buf
         :game-id (cond
                   ((and (stringp game-id) (not (string-empty-p game-id)))
                    (if (string-prefix-p "retro/" game-id)
                        game-id
                      (concat "retro/" game-id)))
                   ((equal core-path egfx-retro--builtin-demo-core)
                    "retro/builtin-demo")
                   (t
                    (concat "retro/" (downcase (replace-regexp-in-string
                                                "[^A-Za-z0-9._-]+" "-" title)))))
         :title title
         :pause-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
                           (egfx-retro-pause t)))))
         :resume-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
                            (egfx-retro-pause nil)))))
         :mute-fn (lambda (&optional state)
                    (when (buffer-live-p buf)
                      (with-current-buffer buf
                        (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
                          (if (null state)
                              (egfx-retro-toggle-mute)
                            (let ((m (and state t)))
                              (egfx-retro--call egfx-retro--canvas 'set-mute m)
                              (setq egfx-retro--muted m)
                              (egfx-retro--refresh-hud)
                              m))))))
         :focus-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (egfx-retro--focus-canvas)))))
        (egfx-retro--refresh-hud buf)
        (unless (or noninteractive (eq (plist-get (egfx-canvas-info cv) :backend) 'mock))
          (if egfx-game-guide-auto-open
              (egfx-game-guide-show (egfx-retro--guide-spec))
            (egfx-refresh cv)
            (egfx-retro--focus-canvas)))))
    buf))

(defun egfx-retro-demo ()
  "Launch the built-in HD 960x600 60 FPS Retro Brick Breaker arcade demo.
Works out of the box with zero external Libretro cores or ROM files."
  (interactive)
  (egfx-retro--launch-session
   egfx-retro--builtin-demo-core nil "Retro Brick Breaker" 'linear))

(defun egfx-retro--match-catalog-for-open (core-abs rom-abs)
  "Find matching `egfx-retro-game-catalog' entry for CORE-ABS and ROM-ABS, or nil."
  (when (boundp 'egfx-retro-game-catalog)
    (let ((rom-base (and rom-abs (file-name-nondirectory rom-abs)))
          (core-name (and core-abs (file-name-nondirectory core-abs))))
      (cl-find-if
       (lambda (g)
         (let ((cid (plist-get g :core))
               (fname (plist-get g :filename))
               (efile (plist-get g :entry-file)))
           (cond
            ((and rom-abs (stringp fname) (equal rom-base fname)) t)
            ((and rom-abs (stringp efile) (string-suffix-p efile rom-abs)) t)
            ((and (null rom-abs)
                  (or (plist-get g :romless) (plist-get g :rom-less))
                  (stringp cid) (stringp core-name)
                  (string-prefix-p (concat cid "_libretro") core-name))
             t)
            (t nil))))
       egfx-retro-game-catalog))))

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
                      (pick (completing-read
                             (egfx-game-t "Libretro core: " "选择 Libretro 核心: ")
                             (mapcar #'car alist) nil nil)))
                 (or (cdr (assoc pick alist)) (expand-file-name pick)))
             (read-file-name
              (egfx-game-t "Libretro core library: " "选择 Libretro 核心动态库: ")
              nil nil t)))
          (rom-dir (and (stringp egfx-retro-roms-directory)
                        (file-directory-p egfx-retro-roms-directory)
                        (file-name-as-directory egfx-retro-roms-directory)))
          (raw-rom (read-file-name
                    (egfx-game-t "ROM file (empty for none): " "ROM 文件（无 ROM 核心可留空）: ")
                    rom-dir ""))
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
         (meta (egfx-retro--match-catalog-for-open core-abs rom-abs))
         (title (if rom-abs (file-name-base rom-abs) (file-name-base core-abs))))
    (unless (or (equal core-abs egfx-retro--builtin-demo-core)
                (eq egfx-default-backend 'mock)
                (file-exists-p core-abs))
      (user-error "%s" (egfx-game-t
                        (format "Libretro core not found: %s" core-abs)
                        (format "未找到 Libretro 核心：%s" core-abs))))
    (when (and rom-abs
               (not (eq egfx-default-backend 'mock))
               (not (file-exists-p rom-abs)))
      (user-error "%s" (egfx-game-t
                        (format "ROM file not found: %s" rom-abs)
                        (format "未找到 ROM 文件：%s" rom-abs))))
    (egfx-retro--launch-session
     core-abs rom-abs title nil
     (and meta (plist-get meta :core-options))
     (and meta (plist-get meta :id)))))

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
