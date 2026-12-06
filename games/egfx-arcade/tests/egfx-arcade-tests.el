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
                  (should (null header-line-format))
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

(ert-deftest egfx-arcade-test-webgame-fixed-port-range-encoding-and-security ()
  (let* ((tmp (make-temp-file "egfx-arcade-srv-" t))
         (game-dir (expand-file-name "Star Runner" tmp))
         (outside-file (expand-file-name "secret.txt" tmp))
         (egfx-arcade-webgame-server-port 47920)
         (egfx-default-backend 'mock)
         (http-get
          (lambda (port path &optional extra-headers)
            (let* ((chunks nil)
                   (done nil)
                   (proc (make-network-process
                          :name "egfx-arcade-test-http"
                          :host "127.0.0.1"
                          :service port
                          :family 'ipv4
                          :coding 'binary
                          :noquery t
                          :filter (lambda (_p chunk) (push chunk chunks))
                          :sentinel (lambda (_p ev)
                                      (when (string-match-p
                                             "closed\\|finished\\|deleted\\|broken" ev)
                                        (setq done t))))))
              (unwind-protect
                  (progn
                    (process-send-string
                     proc
                     (concat (format "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n" path port)
                             (or extra-headers "")
                             "Connection: close\r\n\r\n"))
                    (let ((deadline (+ (float-time) 3.0)))
                      (while (and (not done) (< (float-time) deadline))
                        (accept-process-output nil 0.02)))
                    (let* ((raw (apply #'concat (nreverse chunks)))
                           (sep (string-match "\r\n\r\n" raw)))
                      (cons (if sep (substring raw 0 sep) raw)
                            (if sep (substring raw (+ sep 4)) ""))))
                (when (process-live-p proc)
                  (ignore-errors (delete-process proc)))))))
         (gzip-payload (concat (unibyte-string #x1f #x8b #x08 #x00) "FAKE-GZIP-WASM"))
         (root1 nil)
         (root2 nil)
         (blocker nil))
    (unwind-protect
        (progn
          (make-directory game-dir t)
          (with-temp-file outside-file (insert "TOP-SECRET"))
          (with-temp-file (expand-file-name "index.html" game-dir)
            (insert "<!doctype html><h1>Star Runner</h1>"))
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file (expand-file-name "range.bin" game-dir)
              (set-buffer-multibyte nil)
              (insert "0123456789ABCDEF"))
            (with-temp-file (expand-file-name "engine.wasm.gz" game-dir)
              (set-buffer-multibyte nil)
              (insert gzip-payload))
            (with-temp-file (expand-file-name "bundle.js.br" game-dir)
              (set-buffer-multibyte nil)
              (insert "FAKE-BROTLI-JS"))
            ;; 600 KiB file (> 256 KiB chunk size) to verify multi-chunk streaming.
            (with-temp-file (expand-file-name "big.pck" game-dir)
              (set-buffer-multibyte nil)
              (let ((block (make-string 1024 ?A)))
                (dotimes (_ 600) (insert block)))))
          ;; Deterministic fixed-port URL & /games/<slug>/ prefix across re-registrations.
          (let* ((acq1 (egfx-arcade--webgame-server-acquire game-dir "index.html"))
                 (url1 (cdr acq1)))
            (setq root1 (car acq1))
            (should (equal url1 "http://127.0.0.1:47920/games/star-runner/index.html"))
            (egfx-arcade--webgame-server-release root1)
            (setq root1 nil)
            (let* ((acq2 (egfx-arcade--webgame-server-acquire game-dir "index.html"))
                   (url2 (cdr acq2)))
              (setq root2 (car acq2))
              (should (equal url2 url1))))
          ;; 200 OK + COOP/COEP/CORP + Accept-Ranges headers.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/index.html"))
                 (hdrs (car resp))
                 (body (cdr resp)))
            (should (string-match-p "\\`HTTP/1\\.1 200 OK" hdrs))
            (should (string-match-p "Cross-Origin-Opener-Policy: same-origin" hdrs))
            (should (string-match-p "Cross-Origin-Embedder-Policy: require-corp" hdrs))
            (should (string-match-p "Cross-Origin-Resource-Policy: same-origin" hdrs))
            (should (string-match-p "Accept-Ranges: bytes" hdrs))
            (should (equal body "<!doctype html><h1>Star Runner</h1>")))
          ;; HTTP Range: bytes=0-3 -> 206 Partial Content.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/range.bin"
                                "Range: bytes=0-3\r\n"))
                 (hdrs (car resp))
                 (body (cdr resp)))
            (should (string-match-p "\\`HTTP/1\\.1 206 Partial Content" hdrs))
            (should (string-match-p "Content-Range: bytes 0-3/16" hdrs))
            (should (string-match-p "Content-Length: 4" hdrs))
            (should (equal body "0123")))
          ;; Unsatisfiable Range -> 416 Range Not Satisfiable.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/range.bin"
                                "Range: bytes=999-1000\r\n"))
                 (hdrs (car resp)))
            (should (string-match-p "\\`HTTP/1\\.1 416 Range Not Satisfiable" hdrs))
            (should (string-match-p "Content-Range: bytes \\*/16" hdrs)))
          ;; Precompressed .wasm.gz -> Content-Encoding: gzip + application/wasm.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/engine.wasm.gz"))
                 (hdrs (car resp))
                 (body (cdr resp)))
            (should (string-match-p "\\`HTTP/1\\.1 200 OK" hdrs))
            (should (string-match-p "Content-Encoding: gzip" hdrs))
            (should (string-match-p "Content-Type: application/wasm" hdrs))
            (should (equal body gzip-payload)))
          ;; Precompressed .js.br -> Content-Encoding: br + application/javascript.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/bundle.js.br"))
                 (hdrs (car resp))
                 (body (cdr resp)))
            (should (string-match-p "\\`HTTP/1\\.1 200 OK" hdrs))
            (should (string-match-p "Content-Encoding: br" hdrs))
            (should (string-match-p "Content-Type: application/javascript; charset=utf-8" hdrs))
            (should (equal body "FAKE-BROTLI-JS")))
          ;; Multi-chunk streaming (> 256 KiB) delivers exact 600 KiB payload.
          (let* ((resp (funcall http-get 47920 "/games/star-runner/big.pck"))
                 (hdrs (car resp))
                 (body (cdr resp)))
            (should (string-match-p "\\`HTTP/1\\.1 200 OK" hdrs))
            (should (= (length body) (* 600 1024))))
          ;; Strict path-traversal rejection (raw & URL-encoded '..' and null byte).
          (dolist (bad '("/games/star-runner/../../etc/passwd"
                         "/games/star-runner/%2e%2e/secret.txt"
                         "/games/star-runner/index.html%00.png"))
            (let* ((resp (funcall http-get 47920 bad))
                   (hdrs (car resp)))
              (should (string-match-p "\\`HTTP/1\\.1 \\(403\\|404\\) " hdrs))))
          ;; Busy preferred port falls back cleanly to port+1.
          (egfx-arcade--webgame-server-release root2)
          (setq root2 nil)
          (setq blocker (make-network-process
                         :name "egfx-arcade-test-port-blocker"
                         :server t :host "127.0.0.1" :service 47920
                         :family 'ipv4 :noquery t))
          (let* ((acq3 (egfx-arcade--webgame-server-acquire game-dir "index.html"))
                 (url3 (cdr acq3)))
            (setq root1 (car acq3))
            (should (equal url3 "http://127.0.0.1:47921/games/star-runner/index.html"))))
      (when root1 (ignore-errors (egfx-arcade--webgame-server-release root1)))
      (when root2 (ignore-errors (egfx-arcade--webgame-server-release root2)))
      (when (and blocker (process-live-p blocker))
        (ignore-errors (delete-process blocker)))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-gamepad-nav-and-cached-catalog ()
  (let* ((tmp (make-temp-file "egfx-arcade-gp-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-arcade--store-cache nil)
         (egfx-default-backend 'mock)
         (orig-catalog (symbol-function 'egfx-arcade-catalog))
         (orig-canvas (symbol-function 'egfx-canvas))
         (catalog-calls 0)
         (captured-gp nil)
         (captured-hover nil)
         (captured-wheel nil)
         (launched nil)
         (buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-arcade-catalog)
                   (lambda ()
                     (setq catalog-calls (1+ catalog-calls))
                     (funcall orig-catalog)))
                  ((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq captured-gp (plist-get args :on-gamepad)
                           captured-hover (plist-get args :on-hover)
                           captured-wheel (plist-get args :on-wheel))
                     (apply orig-canvas args))))
          (egfx-arcade-register-game
           (list :id "custom/gp-test"
                 :title "Gamepad Test Title"
                 :engine 'game
                 :offline t
                 :genre "Test"
                 :installed t
                 :goal "Test L0 gamepad navigation"
                 :summary "Registered for gamepad and cache verification"
                 :launch-fn (lambda () (setq launched t))))
          (setq buf (egfx-arcade))
          (should (functionp captured-gp))
          (should (functionp captured-hover))
          (should (functionp captured-wheel))
          ;; Initial render scanned catalog exactly once.
          (should (= catalog-calls 1))
          (with-current-buffer buf
            ;; Cached filter counts match catalog without rescanning disk.
            (let ((counts (egfx-arcade--filter-counts)))
              (should (= (cdr (assq 'all counts)) (length egfx-arcade--cached-catalog)))
              (should (= catalog-calls 1)))
            ;; Hover, wheel scroll, cursor move, filter, and search trigger ZERO catalog scans.
            (funcall captured-hover '(:x 100 :y 150))
            (funcall captured-hover '(:x 260 :y 150))
            (funcall captured-wheel '(:dy 1.0))
            (egfx-arcade-move 1)
            (egfx-arcade-set-filter 'webgame)
            (egfx-arcade-set-filter 'all)
            (egfx-arcade-search "Gamepad")
            (should (= catalog-calls 1))
            ;; L0 Gamepad East clears active search back to full list.
            (funcall captured-gp '(:type gamepad-button-down :button east :code 1 :pad 0 :value 1.0))
            (should (string-empty-p egfx-arcade--query))
            ;; L0 Gamepad D-Pad navigation moves selection deterministically.
            (setq egfx-arcade--selected 0)
            (funcall captured-gp '(:type gamepad-button-down :button dpad-right :code 15 :pad 0 :value 1.0))
            (should (= egfx-arcade--selected 1))
            (funcall captured-gp '(:type gamepad-button-down :button dpad-left :code 14 :pad 0 :value 1.0))
            (should (= egfx-arcade--selected 0))
            (funcall captured-gp '(:type gamepad-button-down :button dpad-down :code 13 :pad 0 :value 1.0))
            (should (= egfx-arcade--selected egfx-arcade--cols))
            (funcall captured-gp '(:type gamepad-button-down :button dpad-up :code 12 :pad 0 :value 1.0))
            (should (= egfx-arcade--selected 0))
            ;; L0 left-stick axis with deadzone & cooldown.
            (funcall captured-gp '(:type gamepad-axis :axis left-x :code 0 :pad 0 :value 0.2))
            (should (= egfx-arcade--selected 0))
            (funcall captured-gp '(:type gamepad-axis :axis left-x :code 0 :pad 0 :value 0.85))
            (should (= egfx-arcade--selected 1))
            ;; Repeated event within cooldown does not double-step.
            (funcall captured-gp '(:type gamepad-axis :axis left-x :code 0 :pad 0 :value 0.85))
            (should (= egfx-arcade--selected 1))
            ;; Re-center clears direction, then opposite tilt steps back immediately.
            (funcall captured-gp '(:type gamepad-axis :axis left-x :code 0 :pad 0 :value 0.0))
            (funcall captured-gp '(:type gamepad-axis :axis left-x :code 0 :pad 0 :value -0.85))
            (should (= egfx-arcade--selected 0))
            ;; Still zero extra catalog scans during all hover/scroll/gamepad navigation.
            (should (= catalog-calls 1))
            ;; L0 Gamepad South launches selected game (index 0 is our registered custom game).
            (funcall captured-gp '(:type gamepad-button-down :button south :code 0 :pad 0 :value 1.0))
            (should launched)
            ;; Launch refreshed catalog once; explicit refresh (`g') refreshes once more.
            (should (= catalog-calls 2))
            (egfx-arcade--refresh t)
            (should (= catalog-calls 3))))
      (setq egfx-arcade--custom-games
            (cl-remove "custom/gp-test" egfx-arcade--custom-games
                       :key (lambda (m) (plist-get m :id)) :test #'equal))
      (when (and buf (buffer-live-p buf)) (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(provide 'egfx-arcade-tests)
;;; egfx-arcade-tests.el ends here
