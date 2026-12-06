;;; egfx-game-scaffold.el --- Project generator `egfx-new-game' for egfx-game -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Generates a clean, zero-warning, immediately playable `egfx-game' project
;; complete with 60 FPS GPU sprite batching, keyboard/gamepad action input,
;; live-coding `tuning.el' hot-reload, ERT unit tests, Makefile, and
;; `egfx-arcade' manifest registration.

;;; Code:

(require 'subr-x)

(defun egfx-game--sanitize-slug (name)
  "Normalize raw game NAME into a lowercase Lisp identifier slug."
  (let* ((s (downcase (string-trim (format "%s" name))))
         (s (replace-regexp-in-string "[^a-z0-9-]+" "-" s))
         (s (replace-regexp-in-string "\\`-+\\|-+\\'" "" s)))
    (when (string-empty-p s)
      (user-error "Game name must contain letters or digits: %S" name))
    s))

(defun egfx-new-game (name directory)
  "Scaffold a new runnable `egfx-game' project named NAME inside DIRECTORY.
Creates DIRECTORY/<slug>/ containing `<slug>.el', `assets/tuning.el',
`tests/<slug>-tests.el', `Makefile', and `README.md'.  Returns project dir."
  (interactive "sNew game name (e.g. space-runner): \nDParent directory: ")
  (let* ((slug (egfx-game--sanitize-slug name))
         (title (capitalize (replace-regexp-in-string "-" " " slug)))
         (proj (expand-file-name slug (expand-file-name directory)))
         (assets (expand-file-name "assets" proj))
         (tests (expand-file-name "tests" proj)))
    (when (file-exists-p proj)
      (user-error "Target project directory already exists: %s" proj))
    (make-directory assets t)
    (make-directory tests t)
    ;; assets/tuning.el
    (with-temp-file (expand-file-name "tuning.el" assets)
      (insert (format ";;; tuning.el --- Live-editable parameters for %s -*- lexical-binding: t; -*-\n" slug))
      (insert ";; Edit and press C-x C-s while the game runs to hot-reload live!\n")
      (insert "(:speed 130.0 :size 18.0 :postfx none)\n"))
    ;; <slug>.el
    (with-temp-file (expand-file-name (format "%s.el" slug) proj)
      (insert (format ";;; %s.el --- %s built on egfx-game -*- lexical-binding: t; -*-\n\n" slug title))
      (insert ";; SPDX-License-Identifier: GPL-3.0-or-later\n\n")
      (insert ";;; Commentary:\n")
      (insert (format ";; %s powered by `egfx-game', `egfx-wgpu', and `egfx-audio'.\n\n" title))
      (insert ";;; Code:\n\n")
      (insert "(require 'egfx-game)\n\n")
      (insert "(declare-function egfx-arcade-register-game \"egfx-arcade\" (manifest))\n\n")
      (insert (format "(defvar %s--root (file-name-directory (or load-file-name buffer-file-name default-directory)))\n\n" slug))
      (insert (format "(defun %s--read-tuning ()\n" slug))
      (insert (format "  (let ((f (expand-file-name \"assets/tuning.el\" %s--root)))\n" slug))
      (insert "    (if (file-readable-p f)\n")
      (insert "        (with-temp-buffer (insert-file-contents f) (goto-char (point-min)) (read (current-buffer)))\n")
      (insert "      '(:speed 130.0 :size 18.0 :postfx none))))\n\n")
      (insert (format ";;;###autoload\n(defun %s-play (&optional start-loop)\n" slug))
      (insert (format "  \"Launch %s in an `egfx-game' 60 FPS GPU buffer.\"\n" title))
      (insert "  (interactive (list t))\n")
      (insert "  (let ((loop-p (if (called-interactively-p 'any) t (if (null start-loop) nil t))))\n")
      (insert "    (egfx-game-start\n")
      (insert (format "     :id %S :title %S :virtual-w 320 :virtual-h 180 :fps 60 :start-loop loop-p\n" slug title))
      (insert "     :initial-scene\n")
      (insert "     (list :name 'play\n")
      (insert "           :on-enter\n")
      (insert "           (lambda (app)\n")
      (insert (format "             (setf (egfx-game-app-user-data app) (list :x 150.0 :y 80.0 :tuning (%s--read-tuning)))\n" slug))
      (insert (format "             (egfx-game-watch-file app (expand-file-name \"assets/tuning.el\" %s--root)\n" slug))
      (insert (format "                                   (lambda (a _p) (plist-put (egfx-game-app-user-data a) :tuning (%s--read-tuning)))))\n" slug))
      (insert "           :on-update\n")
      (insert "           (lambda (app dt)\n")
      (insert "             (let* ((st (egfx-game-app-user-data app))\n")
      (insert "                    (inp (egfx-game-app-input app))\n")
      (insert "                    (spd (float (or (plist-get (plist-get st :tuning) :speed) 130.0))))\n")
      (insert "               (plist-put st :x (max 0.0 (min 302.0 (+ (plist-get st :x) (* (egfx-game-axis inp 'left 'right) spd dt)))))\n")
      (insert "               (plist-put st :y (max 0.0 (min 162.0 (+ (plist-get st :y) (* (egfx-game-axis inp 'up 'down) spd dt)))))))\n")
      (insert "           :on-draw\n")
      (insert "           (lambda (app batch)\n")
      (insert "             (let* ((st (egfx-game-app-user-data app))\n")
      (insert "                    (sz (float (or (plist-get (plist-get st :tuning) :size) 18.0))))\n")
      (insert "               (egfx-game-batch-begin batch 0.05 0.08 0.16)\n")
      (insert "               (egfx-game-draw-rect batch (plist-get st :x) (plist-get st :y) sz sz 0.22 0.78 0.98 1.0)))))))\n\n")
      (insert "(with-eval-after-load 'egfx-arcade\n")
      (insert "  (egfx-arcade-register-game\n")
      (insert (format "   (list :id %S\n" (concat "game/" slug)))
      (insert (format "         :title %S\n" title))
      (insert "         :engine 'game\n")
      (insert "         :offline t\n")
      (insert "         :genre \"2D Action\"\n")
      (insert "         :installed t\n")
      (insert "         :key-profile 'game\n")
      (insert (format "         :summary %S\n" (format "%s — 60 FPS GPU 2D game powered by egfx-game" title)))
      (insert (format "         :goal %S\n" (format "Move with arrow keys and customize assets/tuning.el live in %s." title)))
      (insert (format "         :launch-fn (lambda () (%s-play t)))))\n\n" slug))
      (insert (format "(provide '%s)\n;;; %s.el ends here\n" slug slug)))
    ;; tests/<slug>-tests.el
    (with-temp-file (expand-file-name (format "%s-tests.el" slug) tests)
      (insert (format ";;; %s-tests.el --- Tests for %s -*- lexical-binding: t; -*-\n\n" slug slug))
      (insert (format "(require 'ert)\n(require '%s)\n\n" slug))
      (insert (format "(ert-deftest %s-test-smoke ()\n" slug))
      (insert "  (let ((egfx-default-backend 'mock) (app nil))\n")
      (insert "    (unwind-protect\n")
      (insert (format "        (progn (setq app (%s-play nil)) (egfx-game-step-once app (/ 1.0 60.0)) (should (>= (egfx-game-app-ticks app) 1)))\n" slug))
      (insert "      (when (and app (buffer-live-p (egfx-game-app-buffer app))) (kill-buffer (egfx-game-app-buffer app))))))\n\n")
      (insert (format "(provide '%s-tests)\n;;; %s-tests.el ends here\n" slug slug)))
    ;; Makefile & README.md
    (with-temp-file (expand-file-name "Makefile" proj)
      (insert "EMACS ?= emacs\n"
              "LOAD_PATH ?= -L . -L tests\n\n"
              ".PHONY: compile test check clean\n\n"
              (format "compile:\n\t$(EMACS) -Q --batch $(LOAD_PATH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile %s.el\n\n" slug)
              (format "test: compile\n\t$(EMACS) -Q --batch $(LOAD_PATH) -l %s.el -l tests/%s-tests.el -f ert-run-tests-batch-and-exit\n\n" slug slug)
              "check: test\n\n"
              "clean:\n\trm -f *.elc tests/*.elc\n"))
    (with-temp-file (expand-file-name "README.md" proj)
      (insert (format "# %s\n\n" title)
              "Generated with `M-x egfx-new-game` (automatically registers into `egfx-arcade` when loaded).\n\n"
              "## Play\n\n"
              "```elisp\n"
              (format "(require '%s)\n" slug)
              (format "(%s-play)\n" slug)
              "```\n\n"
              (format "Or run interactively with `M-x %s-play`.\n\n" slug)
              "## Test\n\n"
              "```sh\n"
              "make test\n"
              "```\n"))
    (message "egfx-game: created project %s in %s" slug proj)
    proj))

(provide 'egfx-game-scaffold)
;;; egfx-game-scaffold.el ends here
