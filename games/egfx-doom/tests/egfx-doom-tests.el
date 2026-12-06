;;; egfx-doom-tests.el --- Public API acceptance tests for egfx-doom -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-doom)

(ert-deftest egfx-doom-test-wad-discovery-and-play-controls ()
  (let* ((tmp (make-temp-file "egfx-doom-test-" t))
         (egfx-default-backend 'mock)
         (egfx-doom-wads-directory (expand-file-name "wads" tmp))
         (egfx-doom-saves-directory (expand-file-name "saves" tmp))
         (buf nil))
    (unwind-protect
        (progn
          (make-directory egfx-doom-wads-directory t)
          (should (null (egfx-doom-discover-wads)))
          (let ((w (expand-file-name "freedoom1.wad" egfx-doom-wads-directory)))
            (write-region "IWAD" nil w)
            (should (equal (egfx-doom-discover-wads) (list w)))
            (setq buf (egfx-doom-play w))
            (should (buffer-live-p buf))
            (with-current-buffer buf
              (should (derived-mode-p 'egfx-doom-mode))
              (should (stringp (format-mode-line header-line-format)))
              (should (eq (egfx-doom-pause) t))
              (should (eq (egfx-doom-pause) nil))
              (should (eq (egfx-doom-toggle-mute) t))
              (should (eq (egfx-doom-toggle-mute) nil))
              (should (eq (egfx-doom-toggle-pointer-lock) nil))
              (should (eq (egfx-doom-toggle-pointer-lock) t))
              (should (eq (egfx-doom-cycle-fit) 'integer))
              (should (eq (egfx-doom-cycle-fit) 'fill))
              (should (eq (egfx-doom-cycle-fit) 'contain))
              (should (eq (egfx-doom-cycle-filter) 'linear))
              (should (eq (egfx-doom-cycle-filter) 'nearest))
              (should (egfx-doom-in-game-menu)))))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-doom-test-freedoom-phase1-and-phase2-discovery ()
  (let* ((tmp (make-temp-file "egfx-doom-p2-" t))
         (egfx-doom-wads-directory (expand-file-name "wads" tmp))
         (p1 (expand-file-name "freedoom1.wad" egfx-doom-wads-directory))
         (p2 (expand-file-name "freedoom2.wad" egfx-doom-wads-directory))
         (custom (expand-file-name "doom2.wad" egfx-doom-wads-directory)))
    (unwind-protect
        (progn
          (make-directory egfx-doom-wads-directory t)
          (write-region "IWAD-P1" nil p1)
          (write-region "IWAD-P2" nil p2)
          (write-region "IWAD-D2" nil custom)
          (let ((found (egfx-doom-discover-wads)))
            (should (= (length found) 3))
            (should (member p1 found))
            (should (member p2 found))
            (should (member custom found)))
          ;; Existing Phase 1 & Phase 2 return requested WAD without re-downloading.
          (should (equal (egfx-doom-install-freedoom) p1))
          (should (equal (egfx-doom-install-freedoom nil 1) p1))
          (should (equal (egfx-doom-install-freedoom nil 2) p2)))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-doom-test-pwad-encoding-and-bilingual-hud ()
  (let* ((tmp (make-temp-file "egfx-doom-pwad-" t))
         (egfx-default-backend 'mock)
         (egfx-doom-wads-directory (expand-file-name "wads" tmp))
         (egfx-doom-saves-directory (expand-file-name "saves" tmp))
         (p1 (expand-file-name "freedoom1.wad" egfx-doom-wads-directory))
         (p2 (expand-file-name "freedoom2.wad" egfx-doom-wads-directory))
         (pw1 (expand-file-name "sigil.wad" tmp))
         (pw2 (expand-file-name "music.wad" tmp))
         (orig-canvas (symbol-function 'egfx-canvas))
         (captured-args nil)
         (buf1 nil)
         (buf2 nil))
    (unwind-protect
        (progn
          (make-directory egfx-doom-wads-directory t)
          (write-region "IWAD1" nil p1)
          (write-region "IWAD2" nil p2)
          (write-region "PWAD1" nil pw1)
          (write-region "PWAD2" nil pw2)
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (setq captured-args (plist-get args :native-args))
                       (apply orig-canvas args))))
            ;; Single PWAD via `egfx-doom-play-pwad' prefers freedoom2.wad & encodes pwad=...
            (setq buf1 (egfx-doom-play-pwad pw1))
            (should (buffer-live-p buf1))
            (should (equal captured-args (concat "pwad=" (expand-file-name pw1))))
            (should (string-match-p "Phase 2" (buffer-name buf1)))
            (should (string-match-p "SIGIL" (buffer-name buf1)))
            ;; Bilingual HUD rendering under 'en and 'zh-cn
            (with-current-buffer buf1
              (should (eq (car-safe header-line-format) :eval))
              (let ((egfx-game-language 'en))
                (let ((hl (eval (cadr header-line-format))))
                  (should (string-match-p "Pause" hl))
                  (should (string-match-p "Menu" hl))
                  (should (string-match-p "Keys" hl))))
              (let ((egfx-game-language 'zh-cn))
                (let ((hl (eval (cadr header-line-format))))
                  (should (string-match-p "暂停" hl))
                  (should (string-match-p "菜单" hl))
                  (should (string-match-p "按键" hl)))))
            ;; Multiple PWADs via `egfx-doom-play' encodes pwads=p1;p2
            (setq buf2 (egfx-doom-play p1 (list pw1 pw2)))
            (should (buffer-live-p buf2))
            (should (equal captured-args
                           (concat "pwads="
                                   (expand-file-name pw1) ";"
                                   (expand-file-name pw2))))
            ;; Registered with egfx-game-shell: Boss Key pauses live Doom sessions
            (should (>= (egfx-game-shell-boss-key nil) 1))))
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-doom-test-doctor-and-errors ()
  (let ((rep (egfx-doom-doctor)))
    (should (plist-member rep :gpu))
    (should (plist-member rep :pointer-lock))
    (should (plist-member rep :gamepad))
    (should (plist-member rep :native-module))
    (should (integerp (plist-get rep :wads-count))))
  (with-temp-buffer
    (should-error (egfx-doom-pause) :type 'user-error)
    (should-error (egfx-doom-toggle-pointer-lock) :type 'user-error)))

(provide 'egfx-doom-tests)
;;; egfx-doom-tests.el ends here
