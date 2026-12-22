;;; egfx-tyrian-tests.el --- Public API acceptance tests for egfx-tyrian -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-tyrian)

(defun egfx-tyrian-test--make-zip (zip-path entries)
  "Create a minimal ZIP archive at ZIP-PATH from `(RELPATH . CONTENT)' ENTRIES."
  (let ((py (cl-find-if
             (lambda (cand)
               (and cand
                    (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
                    (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
             (list (executable-find "python3") (executable-find "python")))))
    (unless py
      (ert-skip "python3 not found for synthetic ZIP fixture"))
    (let* ((script
            (concat
             "import sys, zipfile, json\n"
             "zp, spec = sys.argv[1], json.loads(sys.argv[2])\n"
             "with zipfile.ZipFile(zp, 'w', zipfile.ZIP_DEFLATED) as zf:\n"
             "    for k, v in spec.items():\n"
             "        zf.writestr(k, v)\n"))
           (json-payload
            (concat "{"
                    (mapconcat (lambda (kv)
                                 (format "%S:%S" (car kv) (cdr kv)))
                               entries ",")
                    "}"))
           (rc (call-process py nil nil nil "-c" script zip-path json-payload)))
      (should (= rc 0)))))

(ert-deftest egfx-tyrian-test-data-discovery-and-zip-install ()
  (let* ((tmp (make-temp-file "egfx-tyrian-data-" t))
         (zip (expand-file-name "tyrian21.zip" tmp))
         (egfx-tyrian-data-directory (expand-file-name "data" tmp))
         (egfx-tyrian-data-url (concat "file://" zip)))
    (unwind-protect
        (progn
          (should-not (egfx-tyrian-data-ready-p))
          (egfx-tyrian-test--make-zip
           zip
           '(("TYRIAN21/TYRIAN1.LVL" . "LVL1")
             ("TYRIAN21/TYRIAN.SHP"  . "SHP1")
             ("TYRIAN21/PALETTE.DAT" . "PAL1")
             ("TYRIAN21/MUSIC.MUS"   . "MUS1")
             ("TYRIAN21/TYRIAN.SND"  . "SND1")))
          (let ((installed (egfx-tyrian-install-data)))
            (should (equal (expand-file-name installed)
                           (expand-file-name egfx-tyrian-data-directory)))
            (should (egfx-tyrian-data-ready-p))
            (should (file-exists-p (expand-file-name "tyrian1.lvl" installed)))
            (should (file-exists-p (expand-file-name "music.mus" installed)))
            ;; Idempotent call succeeds even if archive URL is removed.
            (let ((egfx-tyrian-data-url "file:///nonexistent-tyrian.zip"))
              (should (equal (egfx-tyrian-install-data) installed)))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-tyrian-test-play-controls-bilingual-hud-and-boss-key ()
  (let* ((tmp (make-temp-file "egfx-tyrian-play-" t))
         (egfx-default-backend 'mock)
         (egfx-tyrian-data-directory (expand-file-name "data" tmp))
         (egfx-tyrian-saves-directory (expand-file-name "saves" tmp))
         (buf nil))
    (unwind-protect
        (progn
          (should (memq 'tyrian (egfx-game-keys-profiles)))
          (setq buf (egfx-tyrian-play))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-tyrian-mode))
            (should (eq (car-safe header-line-format) :eval))
            (let ((egfx-game-language 'en))
              (let ((hl (eval (cadr header-line-format))))
                (should (string-match-p "OpenTyrian" hl))
                (should (string-match-p "Pause" hl))
                (should (string-match-p "Menu" hl))))
            (let ((egfx-game-language 'zh-cn))
              (let ((hl (eval (cadr header-line-format))))
                (should (string-match-p "暂停" hl))
                (should (string-match-p "菜单" hl))
                (should (string-match-p "按键" hl))))
            (should (eq (egfx-tyrian-pause) t))
            (should (eq (egfx-tyrian-pause) nil))
            (should (eq (egfx-tyrian-toggle-mute) t))
            (should (eq (egfx-tyrian-toggle-mute) nil))
            (should (eq (egfx-tyrian-cycle-fit) 'integer))
            (should (eq (egfx-tyrian-cycle-fit) 'fill))
            (should (eq (egfx-tyrian-cycle-fit) 'contain))
            (should (eq (egfx-tyrian-cycle-filter) 'linear))
            (should (eq (egfx-tyrian-cycle-filter) 'nearest))
            (should (egfx-tyrian-in-game-menu))
            (should (>= (egfx-game-shell-boss-key nil) 1))))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-tyrian-test-doctor-and-errors ()
  (let ((rep (egfx-tyrian-doctor)))
    (should (plist-member rep :gpu))
    (should (plist-member rep :gamepad))
    (should (plist-member rep :native-module))
    (should (plist-member rep :data-ready)))
  (with-temp-buffer
    (should-error (egfx-tyrian-pause) :type 'user-error)
    (should-error (egfx-tyrian-toggle-mute) :type 'user-error)))

(provide 'egfx-tyrian-tests)
;;; egfx-tyrian-tests.el ends here
