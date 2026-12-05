;;; egfx-platformer-tests.el --- ERT acceptance tests for egfx-platformer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-platformer)

(ert-deftest egfx-platformer-test-boot-simulation-and-live-tune ()
  (let ((egfx-default-backend 'mock)
        (app nil))
    (unwind-protect
        (progn
          (setq app (egfx-platformer-play nil))
          (should (egfx-game-app-p app))
          (should (buffer-live-p (egfx-game-app-buffer app)))
          ;; Simulate walking right & jumping over 20 fixed ticks
          (egfx-game-input-feed-event (egfx-game-app-input app) '(:type key :code 7 :down t))
          (egfx-game-input-feed-event (egfx-game-app-input app) '(:type key :code 44 :down t))
          (dotimes (_ 20)
            (egfx-game-step-once app (/ 1.0 60.0)))
          (should (>= (egfx-game-app-ticks app) 20))
          (with-current-buffer (egfx-game-app-buffer app)
            (should (derived-mode-p 'egfx-game-mode))
            (should (eq (egfx-game-cycle-postfx) 'crt))))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app))))))

(provide 'egfx-platformer-tests)
;;; egfx-platformer-tests.el ends here
