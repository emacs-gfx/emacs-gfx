;;; egfx-webgame-tests.el --- ERT acceptance tests for egfx-webgame -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-browser)
(require 'egfx-webgame)

(defmacro egfx-webgame-test--with-mock (&rest body)
  "Run BODY with isolated temp profile and mock egfx backend."
  (declare (indent 0))
  `(let* ((tmp-root (make-temp-file "egfx-wg-test-" t))
          (egfx-default-backend 'mock)
          (egfx-browser-auto-save-session nil)
          (egfx-browser-profiles-root (expand-file-name "profiles" tmp-root))
          (egfx-browser-profile-directory (expand-file-name "default" tmp-root))
          (egfx-webgame-directory (expand-file-name "games" tmp-root)))
     (unwind-protect
         (progn ,@body)
       (dolist (b (buffer-list))
         (when (buffer-live-p b)
           (with-current-buffer b
             (when (or egfx-webgame-mode (derived-mode-p 'egfx-browser-mode))
               (ignore-errors (egfx-browser-close))))))
       (ignore-errors (delete-directory tmp-root t)))))

(ert-deftest egfx-webgame-test-catalog-and-local-discovery ()
  (egfx-webgame-test--with-mock
    (let ((entries (egfx-webgame-catalog-entries)))
      (should (>= (length entries) 6))
      (should (cl-some (lambda (e) (equal (plist-get e :id) "hexgl")) entries))
      (should (cl-some (lambda (e) (equal (plist-get e :id) "celeste-pico8")) entries)))
    (let ((gdir (expand-file-name "my-godot-game" egfx-webgame-directory)))
      (make-directory gdir t)
      (with-temp-file (expand-file-name "index.html" gdir)
        (insert "<!doctype html><title>My Godot Game</title>"))
      (let ((local (egfx-webgame-discover-local)))
        (should (= (length local) 1))
        (should (equal (plist-get (car local) :id) "local/my-godot-game"))))))

(ert-deftest egfx-webgame-test-local-coop-coep-server-and-runner ()
  (egfx-webgame-test--with-mock
    (let ((gdir (expand-file-name "wasm-bundle" egfx-webgame-directory)))
      (make-directory gdir t)
      (with-temp-file (expand-file-name "index.html" gdir)
        (insert "<h1>WASM OK</h1>"))
      (with-temp-file (expand-file-name "game.wasm" gdir)
        (set-buffer-multibyte nil)
        (insert "\0asm\1\0\0\0"))
      (let* ((buf (egfx-webgame-open-dir gdir "WASM Test"))
             (st (egfx-webgame-status buf)))
        (should (buffer-live-p buf))
        (should (plist-get st :mode))
        (should (equal (plist-get st :title) "WASM Test"))
        (should (plist-get st :local-server))
        ;; Verify real localhost TCP HTTP response includes COOP/COEP + wasm MIME
        (let* ((url (plist-get (plist-get st :browser) :url))
               (port (and (string-match "127\\.0\\.0\\.1:\\([0-9]+\\)/" url)
                          (string-to-number (match-string 1 url))))
               (resp "")
               (cli (open-network-stream
                     "wg-test-cli" nil "127.0.0.1" port :type 'plain)))
          (should (integerp port))
          (set-process-coding-system cli 'binary 'binary)
          (set-process-filter cli (lambda (_p s) (setq resp (concat resp s))))
          (process-send-string cli "GET /game.wasm HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
          (let ((deadline (+ (float-time) 2.0)))
            (while (and (< (float-time) deadline)
                        (not (string-match-p "\r\n\r\n" resp)))
              (accept-process-output nil 0.02)))
          (when (process-live-p cli) (delete-process cli))
          (should (string-match-p "HTTP/1\\.1 200 OK" resp))
          (should (string-match-p "Content-Type: application/wasm" resp))
          (should (string-match-p "Cross-Origin-Opener-Policy: same-origin" resp))
          (should (string-match-p "Cross-Origin-Embedder-Policy: require-corp" resp)))
        ;; Verify Boss Key mutes and hides cleanly, and close stops server
        (with-current-buffer buf
          (should (egfx-webgame-boss-key)))
        (should (plist-get (egfx-webgame-status buf) :muted))
        (with-current-buffer buf
          (egfx-webgame-close))
        (should-not (buffer-live-p buf))
        ;; Verify the localhost HTTP port is actually shut down after close
        (let* ((url (plist-get (plist-get st :browser) :url))
               (port (and (string-match "127\\.0\\.0\\.1:\\([0-9]+\\)/" url)
                          (string-to-number (match-string 1 url)))))
          (should-error
           (let ((p (open-network-stream "wg-closed" nil "127.0.0.1" port :type 'plain)))
             (delete-process p))))))))

(ert-deftest egfx-webgame-test-play-and-errors ()
  (egfx-webgame-test--with-mock
    (let ((buf (egfx-webgame-play "hexgl")))
      (should (buffer-live-p buf))
      (should (equal (plist-get (egfx-webgame-status buf) :title) "HexGL"))
      (with-current-buffer buf (egfx-webgame-close)))
    (should-error (egfx-webgame-play "no-such-game") :type 'user-error)
    (should-error (egfx-webgame-open-dir "/nonexistent/webgame/dir")
                  :type 'egfx-webgame-error)))

(provide 'egfx-webgame-tests)
;;; egfx-webgame-tests.el ends here
