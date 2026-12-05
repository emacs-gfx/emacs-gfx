;;; egfx-doom-tests.el --- Public API acceptance tests for egfx-doom -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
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
