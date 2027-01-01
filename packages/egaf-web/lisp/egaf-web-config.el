;;; egaf-web-config.el --- Config directory, custom.el persistence & WebFonts -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manages two-tier configuration and persistence for `egaf-web':
;; 1. Server Config Directory Tier (`egaf-web-config-dir', default `~/.config/egaf'):
;;    - Safely loads optional `<config-dir>/init.el' in headless `emacs -nw -Q'
;;      daemons without booting interactive editor plugins or scanning `~/.emacs.d'.
;;    - Binds `custom-file' to `<config-dir>/custom.el' and installs automatic
;;      `add-variable-watcher' persistence on `egaf-*' / `egfx-*' `defcustom's
;;      so interactive Web UI preference edits persist atomically across restarts.
;;    - When an explicit `--config-dir' is supplied for self-hosted deployments,
;;      redirects `user-emacs-directory' into `<config-dir>' so application
;;      databases (`locate-user-emacs-file') live alongside `init.el' & `custom.el'.
;; 2. Device Browser Tier (`localStorage'):
;;    - Classifies screen-bound appearance `defcustom's (`*-theme',
;;      `*-font-preset', `*-ui-scale') so per-device display changes store in
;;      each browser's `localStorage' without overwriting other devices.
;; 3. Open-Source WebFont Discovery:
;;    - Locates local open-source SIL OFL font files (`LXGW WenKai', `Sarasa',
;;      `JetBrains Mono', `Inter') for `@font-face' serving while strictly
;;      blocking commercial `PragmataPro' distribution.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf)

(defcustom egaf-web-config-dir "~/.config/egaf"
  "Directory storing optional `init.el' and Web-persisted `custom.el'."
  :type 'directory
  :group 'egaf-web)

(defvar egaf-web--managed-custom-file nil
  "Absolute path to `<config-dir>/custom.el' when managed by `egaf-web'.")

(defvar egaf-web--watched-defcustoms (make-hash-table :test #'eq)
  "Set of `defcustom' symbols currently watched for automatic persistence.")

(defvar egaf-web--server-device-baseline (make-hash-table :test #'eq)
  "Baseline server values for device-scoped appearance `defcustom' variables.")

(defvar egaf-web--custom-save-timer nil
  "Debounced timer flushing modified `egaf-*' `defcustom's to disk.")

(defvar egaf-web--loading-config-p nil
  "Non-nil while loading startup `init.el' / `custom.el' files.")

(defvar egaf-web--in-client-turn-p nil
  "Non-nil while executing an interactive browser client turn.")

(defconst egaf-web--device-var-regexp
  (concat "\\`egaf-\\(?:[a-z0-9-]+-\\)?"
          "\\(?:default-theme\\|default-palette\\|theme\\|palette"
          "\\|font-preset\\|typography\\|ui-scale\\)\\'")
  "Regexp matching device/screen-scoped appearance `defcustom' variable names.")

(defconst egaf-web--commercial-font-deny-regexp "pragmata"
  "Case-insensitive regexp of commercial fonts never served over HTTP.")

(defun egaf-web--device-scoped-var-p (sym)
  "Return non-nil when symbol SYM is a per-device appearance `defcustom'."
  (and (symbolp sym)
       (let ((case-fold-search nil))
         (string-match-p egaf-web--device-var-regexp (symbol-name sym)))))

(defun egaf-web--eligible-defcustom-p (sym)
  "Return non-nil when SYM is an `egaf-*' or `egfx-*' `defcustom' variable."
  (and (symbolp sym)
       (boundp sym)
       (get sym 'standard-value)
       (let ((nm (symbol-name sym)))
         (and (or (string-prefix-p "egaf-" nm)
                  (string-prefix-p "egfx-" nm))
              (not (string-match-p "--" nm))))))

(defun egaf-web--defcustom-standard-value (sym)
  "Evaluate and return declared standard value of `defcustom' SYM."
  (let ((sv (get sym 'standard-value)))
    (if (consp sv)
        (condition-case nil
            (eval (car sv) t)
          (error (symbol-value sym)))
      (symbol-value sym))))

(defun egaf-web-save-custom-now ()
  "Atomically write all customized `egaf-*' / `egfx-*' variables to disk."
  (when (timerp egaf-web--custom-save-timer)
    (ignore-errors (cancel-timer egaf-web--custom-save-timer))
    (setq egaf-web--custom-save-timer nil))
  (when (and (stringp egaf-web--managed-custom-file)
             (not (string-empty-p egaf-web--managed-custom-file)))
    (let* ((target (expand-file-name egaf-web--managed-custom-file))
           (dir (file-name-directory target))
           (tmp (format "%s.tmp.%d" target (emacs-pid)))
           (entries nil))
      (mapatoms
       (lambda (sym)
         (when (and (egaf-web--eligible-defcustom-p sym)
                    (not (eq sym 'egaf-web-config-dir))
                    (not (and (boundp 'egaf-web--saved-mpv-vars)
                              (assq sym egaf-web--saved-mpv-vars))))
           (let ((cur (if (egaf-web--device-scoped-var-p sym)
                          (gethash sym egaf-web--server-device-baseline
                                   (symbol-value sym))
                        (symbol-value sym)))
                 (std (egaf-web--defcustom-standard-value sym)))
             (unless (equal cur std)
               (push (cons sym cur) entries))))))
      (setq entries (sort entries
                          (lambda (a b)
                            (string< (symbol-name (car a))
                                     (symbol-name (car b))))))
      (condition-case nil
          (progn
            (when dir
              (make-directory dir t)
              (ignore-errors (set-file-modes dir #o700)))
            (let ((coding-system-for-write 'utf-8-unix)
                  (print-length nil)
                  (print-level nil))
              (with-temp-buffer
                (insert ";;; custom.el --- EGAF Web persisted workspace settings"
                        " -*- lexical-binding: t; -*-\n\n")
                (insert "(custom-set-variables\n")
                (dolist (pair entries)
                  (insert (format " '(%S %S)\n"
                                  (car pair)
                                  (list 'quote (cdr pair)))))
                (insert " )\n")
                (write-region (point-min) (point-max) tmp nil 'silent)))
            (ignore-errors (set-file-modes tmp #o600))
            (rename-file tmp target t)
            t)
        (error
         (ignore-errors (delete-file tmp))
         nil)))))

(defun egaf-web--schedule-custom-save ()
  "Debounce atomic persistence of workspace `defcustom' changes."
  (when (and egaf-web--managed-custom-file
             (not egaf-web--loading-config-p))
    (when (timerp egaf-web--custom-save-timer)
      (ignore-errors (cancel-timer egaf-web--custom-save-timer)))
    (if noninteractive
        (egaf-web-save-custom-now)
      (setq egaf-web--custom-save-timer
            (run-at-time 0.25 nil #'egaf-web-save-custom-now)))))

(defun egaf-web--defcustom-watcher (sym newval operation where)
  "Watch top-level `set' mutations on `defcustom' SYM for Web persistence."
  (when (and (eq operation 'set)
             (null where)
             (not egaf-web--loading-config-p))
    (unless (and egaf-web--in-client-turn-p
                 (egaf-web--device-scoped-var-p sym))
      (when (egaf-web--device-scoped-var-p sym)
        (puthash sym newval egaf-web--server-device-baseline))
      (egaf-web--schedule-custom-save))))

(defun egaf-web--refresh-defcustom-watchers ()
  "Attach persistence watchers to any newly loaded `egaf-*' `defcustom's."
  (mapatoms
   (lambda (sym)
     (when (egaf-web--eligible-defcustom-p sym)
       (when (and (egaf-web--device-scoped-var-p sym)
                  (eq (gethash sym egaf-web--server-device-baseline 'egaf-web--none)
                      'egaf-web--none))
         (puthash sym (symbol-value sym) egaf-web--server-device-baseline))
       (when (and egaf-web--managed-custom-file
                  (not (gethash sym egaf-web--watched-defcustoms)))
         (puthash sym t egaf-web--watched-defcustoms)
         (add-variable-watcher sym #'egaf-web--defcustom-watcher))))))

(defun egaf-web--restore-device-baseline-vars ()
  "Restore global device-scoped appearance vars mutated during a client turn."
  (maphash
   (lambda (sym base-val)
     (when (and (boundp sym) (not (equal (symbol-value sym) base-val)))
       (let ((egaf-web--loading-config-p t))
         (set sym base-val))))
   egaf-web--server-device-baseline))

(defun egaf-web--snapshot-device-baseline ()
  "Record current values of all device-scoped appearance `defcustom's."
  (clrhash egaf-web--server-device-baseline)
  (mapatoms
   (lambda (sym)
     (when (and (boundp sym) (egaf-web--device-scoped-var-p sym))
       (puthash sym (symbol-value sym) egaf-web--server-device-baseline)))))

(defun egaf-web--eval-file-safely (file)
  "Evaluate top-level forms in FILE safely, isolating optional missing packages."
  (when (and (stringp file) (file-readable-p file))
    (require 'use-package nil t)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (let ((done nil))
        (while (not done)
          (let ((form (condition-case nil
                          (read (current-buffer))
                        (end-of-file (setq done t) nil)
                        (error nil))))
            (when (and (not done) form)
              (unless (and (consp form)
                           (memq (car form) '(provide my-egfx-refresh-autoloads)))
                (condition-case nil
                    (eval form t)
                  (error nil)))))))
      t)))

(defun egaf-web-load-config (&optional config-dir redirect-user-dir)
  "Initialize `egaf-web' CONFIG-DIR (`init.el' + `custom.el').
When REDIRECT-USER-DIR is non-nil (for self-hosted `--config-dir' servers),
binds `user-emacs-directory' to CONFIG-DIR so application state directories
resolved via `locate-user-emacs-file' are stored inside CONFIG-DIR too."
  (let* ((env-dir (let ((env (getenv "EGAF_CONFIG_DIR")))
                    (and (stringp env) (not (string-empty-p env)) env)))
         (eff-dir (expand-file-name
                   (or (and (stringp config-dir)
                            (not (string-empty-p config-dir))
                            config-dir)
                       env-dir
                       egaf-web-config-dir
                       "~/.config/egaf")))
         (init-el (expand-file-name "init.el" eff-dir))
         (cust-el (expand-file-name "custom.el" eff-dir))
         (egaf-web--loading-config-p t))
    (setq egaf-web-config-dir eff-dir
          egaf-web--managed-custom-file cust-el
          custom-file cust-el)
    (make-directory eff-dir t)
    (ignore-errors (set-file-modes eff-dir #o700))
    (when redirect-user-dir
      (setq user-emacs-directory (file-name-as-directory eff-dir)
            egaf-appearance-file (locate-user-emacs-file "egaf/appearance.eld")))
    ;; 1. Load optional hand-written `<config-dir>/init.el'
    (when (file-readable-p init-el)
      (egaf-web--eval-file-safely init-el))
    ;; 2. Load `<config-dir>/custom.el' last so Web UI persisted edits win
    (when (file-readable-p cust-el)
      (egaf-web--eval-file-safely cust-el))
    (egaf-web--snapshot-device-baseline)
    (egaf-web--refresh-defcustom-watchers)
    eff-dir))

;;;; Open-Source WebFont Discovery (Commercial `PragmataPro' Strictly Excluded)

(defconst egaf-web--open-font-specs
  '(("w_wenkai" "LXGW WenKai" "normal"
     ("LXGWWenKai-Regular.ttf" "LXGWWenKaiLite-Regular.ttf"))
    ("w_wenkai_b" "LXGW WenKai" "bold"
     ("LXGWWenKai-Bold.ttf" "LXGWWenKai-Medium.ttf"))
    ("w_wenkai_mono" "LXGW WenKai Mono" "normal"
     ("LXGWWenKaiMono-Regular.ttf" "LXGWWenKaiMonoLite-Regular.ttf"))
    ("w_sarasa" "Sarasa UI SC" "normal"
     ("SarasaUiSC-Regular.ttf" "sarasa-ui-sc-regular.ttf"))
    ("w_sarasa_mono" "Sarasa Term SC" "normal"
     ("SarasaTermSC-Regular.ttf" "SarasaMonoSC-Regular.ttf"
      "sarasa-term-sc-regular.ttf" "sarasa-mono-sc-regular.ttf"))
    ("w_jbmono" "JetBrains Mono" "normal"
     ("JetBrainsMono-Regular.woff2" "JetBrainsMono-Regular.ttf"))
    ("w_inter" "Inter" "normal"
     ("Inter-Regular.woff2" "Inter-Regular.ttf" "InterVariable.woff2")))
  "Whitelisted SIL OFL open-source fonts eligible for Web `@font-face' serving.")

(defun egaf-web--font-search-dirs ()
  "Return existing local directories searched for open-source font files."
  (let ((cands '("~/Library/Fonts"
                 "/Library/Fonts"
                 "~/.local/share/fonts"
                 "~/.fonts"
                 "/usr/local/share/fonts"
                 "/usr/share/fonts"
                 "C:/Windows/Fonts"))
        (out nil))
    (dolist (d cands)
      (let ((abs (expand-file-name d)))
        (when (file-directory-p abs)
          (push abs out))))
    (nreverse out)))

(defun egaf-web--locate-font-file (dirs filenames)
  "Find first readable font file in FILENAMES across DIRS (up to depth 2)."
  (catch 'found
    (dolist (dir dirs)
      (dolist (fn filenames)
        (let ((direct (expand-file-name fn dir)))
          (when (file-readable-p direct)
            (throw 'found direct))))
      (dolist (sub (ignore-errors
                     (directory-files dir t "\\`[^.]")))
        (when (file-directory-p sub)
          (dolist (fn filenames)
            (let ((nested (expand-file-name fn sub)))
              (when (file-readable-p nested)
                (throw 'found nested)))))))
    nil))

(defun egaf-web--discover-open-source-fonts ()
  "Return vector of open-source font alists for the Node gateway."
  (let ((dirs (egaf-web--font-search-dirs))
        (case-fold-search t)
        (out nil))
    (dolist (spec egaf-web--open-font-specs)
      (let* ((id (nth 0 spec))
             (family (nth 1 spec))
             (weight (nth 2 spec))
             (files (nth 3 spec))
             (hit (and (not (string-match-p egaf-web--commercial-font-deny-regexp
                                            family))
                       (egaf-web--locate-font-file dirs files))))
        (when (and hit
                   (not (string-match-p egaf-web--commercial-font-deny-regexp
                                        hit)))
          (let* ((ext (downcase (or (file-name-extension hit) "ttf")))
                 (fmt (cond ((string= ext "woff2") "woff2")
                            ((string= ext "woff") "woff")
                            ((string= ext "otf") "opentype")
                            (t "truetype"))))
            (push `((id . ,id)
                    (family . ,family)
                    (weight . ,weight)
                    (style . "normal")
                    (format . ,fmt)
                    (path . ,hit))
                  out)))))
    (vconcat (nreverse out))))

(add-hook 'kill-emacs-hook #'egaf-web-save-custom-now)

(provide 'egaf-web-config)
;;; egaf-web-config.el ends here
