;;; egfx-arcade-tests.el --- Public API acceptance tests for egfx-arcade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-arcade)

(ert-deftest egfx-arcade-test-catalog-store-and-custom-manifest ()
  (let* ((tmp (make-temp-file "egfx-arcade-test-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-default-backend 'mock)
         (launched nil))
    (unwind-protect
        (progn
          (egfx-arcade-register-game
           (list :id "custom/test-title"
                 :title "Custom Test Game"
                 :engine 'game
                 :genre "Test"
                 :installed t
                 :summary "Registered via unified manifest contract"
                 :launch-fn (lambda () (setq launched t))))
          (let ((cat (egfx-arcade-catalog)))
            (should (>= (length cat) 12))
            (should (egfx-arcade-find-game "custom/test-title"))
            (should (egfx-arcade-find-game "game/pixel-platformer"))
            (should (egfx-arcade-find-game "doom/freedoom1"))
            (should (egfx-arcade-find-game "bevy/ecs-sandbox")))
          ;; Favorites & play history persistence
          (should (eq (egfx-arcade-toggle-favorite "custom/test-title") t))
          (should (plist-get (egfx-arcade-game-stats "custom/test-title") :favorite))
          (let ((st (egfx-arcade-record-launch "custom/test-title" 45)))
            (should (= (plist-get st :plays) 1))
            (should (= (plist-get st :seconds) 45)))
          ;; Open cover-wall buffer, filter, search, move & launch
          (let ((buf (egfx-arcade)))
            (unwind-protect
                (with-current-buffer buf
                  (should (derived-mode-p 'egfx-arcade-mode))
                  (should (stringp (format-mode-line header-line-format)))
                  (egfx-arcade-set-filter 'favorites)
                  (egfx-arcade-search "Custom Test")
                  (egfx-arcade-launch-selected)
                  (should launched)
                  (should (integerp (egfx-arcade-boss-key))))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (ignore-errors (delete-directory tmp t)))))

(provide 'egfx-arcade-tests)
;;; egfx-arcade-tests.el ends here
