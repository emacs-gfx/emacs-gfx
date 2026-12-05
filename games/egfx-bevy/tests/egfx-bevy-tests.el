;;; egfx-bevy-tests.el --- Public API acceptance tests for egfx-bevy -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-bevy)

(ert-deftest egfx-bevy-test-demo-spawn-and-inspect ()
  (let ((egfx-default-backend 'mock)
        (buf nil)
        (ibuf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-bevy-demo))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-bevy-mode))
            (should (stringp (format-mode-line header-line-format)))
            (should (eq (egfx-bevy-pause) t))
            (should (eq (egfx-bevy-pause) nil))
            (should (integerp (egfx-bevy-spawn-cube 0 3 0)))
            (setq ibuf (egfx-bevy-inspect))
            (should (buffer-live-p ibuf))
            (should (egfx-bevy-reset))))
      (when (buffer-live-p ibuf) (kill-buffer ibuf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'egfx-bevy-tests)
;;; egfx-bevy-tests.el ends here
