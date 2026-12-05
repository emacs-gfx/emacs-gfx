;;; egfx-retro-tests.el --- Public API acceptance tests for egfx-retro -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-behavior-only ERT acceptance tests for `egfx-retro' running against
;; `egfx''s deterministic `mock' backend.

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-retro)

(ert-deftest egfx-retro-test-demo-lifecycle-and-controls ()
  (let ((egfx-default-backend 'mock)
        (egfx-retro-saves-directory (make-temp-file "egfx-retro-saves-" t))
        (buf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-retro-demo))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (stringp (format-mode-line header-line-format)))
            ;; Pause / resume / reset
            (should (eq (egfx-retro-pause) t))
            (should (eq (egfx-retro-pause) nil))
            (should (eq (egfx-retro-pause t) t))
            (should (eq (egfx-retro-reset) t))
            ;; Mute & speed controls
            (should (eq (egfx-retro-toggle-mute) t))
            (should (eq (egfx-retro-toggle-mute) nil))
            (should (= (egfx-retro-set-speed 2.0) 2.0))
            (should (= (egfx-retro-toggle-fast-forward) 1.0))
            (should (= (egfx-retro-toggle-fast-forward) 2.0))
            (should-error (egfx-retro-set-speed 12.0) :type 'user-error)
            ;; Fit & filter cycling
            (should (eq (egfx-retro-cycle-fit) 'integer))
            (should (eq (egfx-retro-cycle-fit) 'fill))
            (should (eq (egfx-retro-cycle-fit) 'contain))
            (should (eq (egfx-retro-cycle-filter) 'nearest))
            (should (eq (egfx-retro-cycle-filter) 'linear))
            ;; Save / load state slot selection
            (should (= (egfx-retro-select-slot 3) 3))
            (should-error (egfx-retro-select-slot 12) :type 'user-error)
            (let ((saved (egfx-retro-save-state)))
              (should (string-suffix-p "builtin-demo.state3" saved))
              (should (equal (egfx-retro-load-state) saved)))
            (let ((slots (egfx-retro-state-slots)))
              (should (= (length slots) 10))
              (should (equal (plist-get (nth 3 slots) :slot) 3)))
            ;; Rewind dispatches cleanly to backend
            (egfx-retro-rewind 1)))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory egfx-retro-saves-directory t)))))

(ert-deftest egfx-retro-test-installer-urls-and-catalog ()
  (should (string= (egfx-retro-core-download-url "wasm4" 'darwin "aarch64-apple-darwin")
                   "https://buildbot.libretro.com/nightly/apple/osx/arm64/latest/wasm4_libretro.dylib.zip"))
  (should (string= (egfx-retro-core-download-url "tic80" 'windows-nt "x86_64-w64-mingw32")
                   "https://buildbot.libretro.com/nightly/windows/x86_64/latest/tic80_libretro.dll.zip"))
  (should (string= (egfx-retro-core-download-url "mgba" 'gnu/linux "x86_64-pc-linux-gnu")
                   "https://buildbot.libretro.com/nightly/linux/x86_64/latest/mgba_libretro.so.zip"))
  (should (cl-some (lambda (c) (equal (plist-get c :id) "tic80")) egfx-retro-core-catalog))
  (should (cl-some (lambda (c) (equal (plist-get c :id) "wasm4")) egfx-retro-core-catalog))
  (should (cl-some (lambda (g) (equal (plist-get g :id) "celeste-gba")) egfx-retro-game-catalog))
  (should-error (egfx-retro-install-game "nonexistent-rom") :type 'user-error))

(ert-deftest egfx-retro-test-core-discovery-and-open ()
  (let* ((tmp (make-temp-file "egfx-retro-cores-" t))
         (ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so")))
         (core1 (expand-file-name (format "fceumm_libretro.%s" ext) tmp))
         (core2 (expand-file-name (format "mgba_libretro.%s" ext) tmp))
         (other (expand-file-name "README.txt" tmp))
         (rom (expand-file-name "tetris.nes" tmp))
         (egfx-retro-cores-directory (list tmp))
         (egfx-default-backend 'mock)
         (buf nil))
    (unwind-protect
        (progn
          (write-region "" nil core1)
          (write-region "" nil core2)
          (write-region "" nil other)
          (write-region "" nil rom)
          (let ((found (egfx-retro-discover-cores)))
            (should (= (length found) 2))
            (should (member core1 found))
            (should (member core2 found)))
          (setq buf (egfx-retro-open core1 rom))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (string-match-p "tetris" (buffer-name buf))))
          (kill-buffer buf)
          ;; ROM-less Libretro core launches cleanly with nil ROM.
          (setq buf (egfx-retro-open core2))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (string-match-p "mgba_libretro" (buffer-name buf)))))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-retro-test-doctor-and-unavailable-error ()
  (let ((report (egfx-retro-doctor)))
    (should (plist-member report :gpu))
    (should (plist-member report :native-module))
    (should (plist-member report :cores-count))
    (should (stringp (plist-get report :saves-directory))))
  ;; Outside a game buffer, session commands signal a clean user-error.
  (with-temp-buffer
    (should-error (egfx-retro-pause) :type 'user-error)
    (should-error (egfx-retro-save-state) :type 'user-error)
    (should-error (egfx-retro-cycle-fit) :type 'user-error)))

(provide 'egfx-retro-tests)
;;; egfx-retro-tests.el ends here
