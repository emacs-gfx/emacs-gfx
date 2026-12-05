;;; egfx-arcade-tests.el --- Public API acceptance tests for egfx-arcade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-arcade)

(ert-deftest egfx-arcade-test-curated-boutique-shelf-and-covers ()
  (let* ((tmp (make-temp-file "egfx-arcade-test-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-default-backend 'mock)
         (launched nil))
    (unwind-protect
        (progn
          ;; Verify IoC hub callback was injected into L1 egfx-game
          (should (eq egfx-game-hub-function #'egfx-arcade))
          ;; Verify curated boutique 10-game shelf (zero tech demos / junk)
          (let ((base (egfx-arcade-catalog)))
            (should (= (length base) 10))
            (dolist (id '("game/pixel-platformer"
                          "doom/freedoom1"
                          "retro/celeste-gba"
                          "retro/apotris-gba"
                          "web/slowroads"
                          "web/townscaper"
                          "web/shapez"
                          "web/tetrio"
                          "web/lichess"
                          "web/2048"))
              (let ((g (egfx-arcade-find-game id)))
                (should g)
                (should (stringp (plist-get g :goal)))
                (should (stringp (plist-get g :cover)))
                (should (file-readable-p (plist-get g :cover)))))
            (should-not (egfx-arcade-find-game "bevy/ecs-sandbox"))
            (should-not (egfx-arcade-find-game "wgpu/crystal"))
            (should-not (egfx-arcade-find-game "retro/brick-breaker")))
          ;; Custom user registration + favorites & playtime persistence
          (egfx-arcade-register-game
           (list :id "custom/test-title"
                 :title "Custom Test Game"
                 :engine 'game
                 :offline t
                 :genre "Test"
                 :installed t
                 :goal "Test custom manifest launch"
                 :summary "Registered via unified manifest contract"
                 :launch-fn (lambda () (setq launched t))))
          (should (egfx-arcade-find-game "custom/test-title"))
          (should (eq (egfx-arcade-toggle-favorite "custom/test-title") t))
          (should (plist-get (egfx-arcade-game-stats "custom/test-title") :favorite))
          (let ((st (egfx-arcade-record-launch "custom/test-title" 45)))
            (should (= (plist-get st :plays) 1))
            (should (= (plist-get st :seconds) 45)))
          ;; Open cover-wall buffer, filter offline/webgame/favorites, search & launch
          (let ((buf (egfx-arcade)))
            (unwind-protect
                (with-current-buffer buf
                  (should (derived-mode-p 'egfx-arcade-mode))
                  (should (stringp (format-mode-line header-line-format)))
                  (egfx-arcade-set-filter 'offline)
                  (egfx-arcade-set-filter 'webgame)
                  (egfx-arcade-set-filter 'favorites)
                  (egfx-arcade-search "Custom Test")
                  (egfx-arcade-launch-selected)
                  (should launched)
                  (should (integerp (egfx-arcade-boss-key))))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-webgame-catalog-and-local-bundle-discovery ()
  (let* ((tmp (make-temp-file "egfx-arcade-wg-" t))
         (bundle (expand-file-name "demo-godot" tmp))
         (egfx-arcade-webgame-directory tmp))
    (unwind-protect
        (progn
          (make-directory bundle t)
          (with-temp-file (expand-file-name "index.html" bundle)
            (insert "<!doctype html><title>Demo</title>"))
          (let ((entries (egfx-arcade-webgame-catalog-entries)))
            (should (= (length entries) 7))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "local/demo-godot")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "townscaper")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "shapez")) entries))))
      (ignore-errors (delete-directory tmp t)))))

(provide 'egfx-arcade-tests)
;;; egfx-arcade-tests.el ends here
