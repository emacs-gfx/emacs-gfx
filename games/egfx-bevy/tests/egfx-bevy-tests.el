;;; egfx-bevy-tests.el --- Public API acceptance tests for egfx-bevy -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-game)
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
            (should (eq (car-safe header-line-format) :eval))
            (let ((egfx-game-language 'en))
              (let ((hl (eval (cadr header-line-format))))
                (should (string-match-p "Pause" hl))
                (should (string-match-p "\\+Spawn Cube" hl))))
            (let ((egfx-game-language 'zh-cn))
              (let ((hl (eval (cadr header-line-format))))
                (should (string-match-p "暂停" hl))
                (should (string-match-p "\\+生成方块" hl))))
            (should (eq (egfx-bevy-pause) t))
            (should (eq (egfx-bevy-pause) nil))
            (should (>= (egfx-game-shell-boss-key nil) 1))
            (should (eq (egfx-bevy-pause nil) nil))
            (should (integerp (egfx-bevy-spawn-cube 0 3 0)))
            (setq ibuf (egfx-bevy-inspect))
            (should (buffer-live-p ibuf))
            (should (egfx-bevy-reset))))
      (when (buffer-live-p ibuf) (kill-buffer ibuf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'egfx-bevy-tests)
;;; egfx-bevy-tests.el ends here
