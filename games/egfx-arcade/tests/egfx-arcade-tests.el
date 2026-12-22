;;; egfx-arcade-tests.el --- Public API acceptance tests for egfx-arcade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egaf)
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
          ;; Verify expanded 24-game curated catalog across all engines (zero junk/dupes)
          (let* ((base (egfx-arcade-catalog))
                 (ids (mapcar (lambda (g) (plist-get g :id)) base))
                 (expected-ids '("game/pixel-platformer"
                                 "game/neon-survivors"
                                 "doom/freedoom1"
                                 "doom/freedoom2"
                                 "tyrian/opentyrian"
                                 "bevy/prism-orbit"
                                 "retro/celeste-gba"
                                 "retro/apotris-gba"
                                 "retro/cave-story"
                                 "retro/librequake"
                                 "retro/celeste2-pico8"
                                 "retro/beneath-a-steel-sky"
                                 "retro/tobu-tobu-girl-dx"
                                 "retro/ucity-gbc"
                                 "retro/mrboom"
                                 "web/slowroads"
                                 "web/townscaper"
                                 "web/polytrack"
                                 "web/sandspiel"
                                 "web/spelunky-hd"
                                 "web/shapez"
                                 "web/tetrio"
                                 "web/lichess"
                                 "web/adarkroom"
                                 "web/hexgl"
                                 "web/2048"))
                 (png-dims
                  (lambda (file)
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally file nil 0 24)
                      (when (and (>= (buffer-size) 24)
                                 (string= (buffer-substring-no-properties 1 9)
                                          "\x89PNG\r\n\x1a\n")
                                 (string= (buffer-substring-no-properties 13 17)
                                          "IHDR"))
                        (let ((u32 (lambda (pos)
                                     (+ (ash (char-after pos) 24)
                                        (ash (char-after (+ pos 1)) 16)
                                        (ash (char-after (+ pos 2)) 8)
                                        (char-after (+ pos 3))))))
                          (cons (funcall u32 17) (funcall u32 21))))))))
            (should (= (length base) 26))
            (should (= (length (cl-remove-duplicates ids :test #'equal)) (length ids)))
            (dolist (id expected-ids)
              (let ((g (egfx-arcade-find-game id)))
                (should g)
                (should (stringp (plist-get g :title)))
                (should (memq (plist-get g :engine) '(game doom tyrian bevy retro webgame)))
                (should (functionp (plist-get g :launch-fn)))
                (dolist (lang '(en zh-cn))
                  (let ((egfx-game-language lang))
                    (dolist (field '(:genre :badge :summary :goal))
                      (let ((val (egfx-game-t (plist-get g field))))
                        (should (and (stringp val) (not (string-empty-p val))))))))
                (let ((cov (plist-get g :cover)))
                  (should (stringp cov))
                  (should (file-readable-p cov))
                  (should (equal (funcall png-dims cov) '(960 . 540))))))
            (should-not (egfx-arcade-find-game "bevy/ecs-sandbox"))
            (should-not (egfx-arcade-find-game "wgpu/crystal"))
            (should-not (egfx-arcade-find-game "retro/brick-breaker"))
            ;; Official web demos (Townscaper & shapez) are explicitly marked
            (dolist (demo-id '("web/townscaper" "web/shapez"))
              (let ((g (egfx-arcade-find-game demo-id)))
                (should (plist-get g :demo))
                (let ((egfx-game-language 'en))
                  (should (string-match-p "Web Demo" (egfx-game-t (plist-get g :badge))))
                  (should (string-match-p "demo" (downcase (egfx-game-t (plist-get g :summary))))))
                (let ((egfx-game-language 'zh-cn))
                  (should (string-match-p "网页试玩" (egfx-game-t (plist-get g :badge))))
                  (should (string-match-p "试玩" (egfx-game-t (plist-get g :summary)))))))
            (should-not (plist-get (egfx-arcade-find-game "web/slowroads") :demo))
            (should-not (plist-get (egfx-arcade-find-game "web/sandspiel") :demo)))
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
            (should (= (length entries) 12))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "local/demo-godot")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "townscaper")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "polytrack")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "sandspiel")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "spelunky-hd")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "shapez")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "adarkroom")) entries))
            (should (cl-some (lambda (g) (equal (plist-get g :id) "hexgl")) entries))))
      (ignore-errors (delete-directory tmp t)))))

(defun egfx-arcade-test--find-python ()
  "Return a usable Python 3 executable, skipping Windows Store stubs."
  (cl-find-if
   (lambda (cand)
     (and cand
          (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
          (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
   (list (executable-find "python3") (executable-find "python"))))

(ert-deftest egfx-arcade-test-webgame-fixed-port-range-encoding-and-security ()
  (let* ((tmp (make-temp-file "egfx-arcade-srv-" t))
         (game-dir (expand-file-name "Star Runner" tmp))
         (outside-file (expand-file-name "secret.txt" tmp))
         (egfx-arcade-webgame-server-port 47920)
         (egfx-default-backend 'mock)
         (http-get
          (lambda (port path &optional extra-headers)
            (let* ((py (egfx-arcade-test--find-python))
                   (out-buf (generate-new-buffer " *egfx-arcade-test-http*"))
                   (req (concat (format "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n" path port)
                                (or extra-headers "")
                                "Connection: close\r\n\r\n"))
                   (script
                    "import base64, socket, sys
port = int(sys.argv[1])
req = base64.b64decode(sys.argv[2])
s = socket.create_connection(('127.0.0.1', port), timeout=5.0)
s.settimeout(5.0)
s.sendall(req)
chunks = []
while True:
    try:
        data = s.recv(65536)
    except socket.timeout:
        break
    if not data:
        break
    chunks.append(data)
s.close()
sys.stdout.buffer.write(b''.join(chunks))
sys.stdout.buffer.flush()")
                   (proc nil))
              (unless py
                (ert-skip "python3 required for cross-process HTTP client test"))
              (unwind-protect
                  (progn
                    (with-current-buffer out-buf
                      (set-buffer-multibyte nil))
                    (let ((coding-system-for-read 'binary)
                          (coding-system-for-write 'binary))
                      (setq proc (make-process
                                  :name "egfx-arcade-test-http"
                                  :buffer out-buf
                                  :command (list py "-c" script
                                                 (number-to-string port)
                                                 (base64-encode-string req t))
                                  :coding 'binary
                                  :connection-type 'pipe
                                  :noquery t
                                  :sentinel #'ignore))
                      (let ((deadline (+ (float-time) 8.0)))
                        (while (and (process-live-p proc) (< (float-time) deadline))
                          (accept-process-output nil 0.02)))
                      (when (process-live-p proc)
                        (ignore-errors (delete-process proc))))
                    (let* ((raw (with-current-buffer out-buf (buffer-string)))
                           (sep (string-match "\r\n\r\n" raw)))
                      (cons (if sep (substring raw 0 sep) raw)
                            (if sep (substring raw (+ sep 4)) ""))))
                (when (and proc (process-live-p proc))
                  (ignore-errors (delete-process proc)))
                (when (buffer-live-p out-buf)
                  (kill-buffer out-buf))))))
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
                         :family 'ipv4
                         :reuseaddr (not (eq system-type 'windows-nt))
                         :noquery t))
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
         (egfx-game-gamepad-confirm-style 'xbox)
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
            ;; L0 Gamepad L1/R1 cycles category filter tabs cleanly.
            (funcall captured-gp '(:type gamepad-button-down :button r1 :code 5 :pad 0 :value 1.0))
            (should (eq egfx-arcade--filter 'offline))
            (funcall captured-gp '(:type gamepad-button-down :button l1 :code 4 :pad 0 :value 1.0))
            (should (eq egfx-arcade--filter 'all))
            ;; L0 Gamepad West opens controls guide and East closes it via guide router.
            (funcall captured-gp '(:type gamepad-button-down :button west :code 2 :pad 0 :value 1.0))
            (should (egfx-game-guide-visible-p))
            (funcall captured-gp '(:type gamepad-button-down :button east :code 1 :pad 0 :value 1.0))
            (should-not (egfx-game-guide-visible-p))
            ;; Still zero extra catalog scans during all hover/scroll/gamepad navigation.
            (should (= catalog-calls 1))
            ;; L0 Gamepad South launches selected game (index 0 is our registered custom game).
            (funcall captured-gp '(:type gamepad-button-down :button south :code 0 :pad 0 :value 1.0))
            (should launched)
            ;; With Nintendo Joy-Con auto-detected, East(A) confirms/launches and South(B) backs out.
            (setq launched nil)
            (let ((egfx-game-gamepad-confirm-style 'auto))
              (cl-letf (((symbol-function 'egfx-gamepads)
                         (lambda () '((:id 0 :name "Joy-Con (L/R)" :buttons nil :axes nil)))))
                (egfx-arcade-set-filter 'offline)
                (should (eq egfx-arcade--filter 'offline))
                (funcall captured-gp '(:type gamepad-button-down :button south :code 0 :pad 0 :value 1.0))
                (should (eq egfx-arcade--filter 'all))
                (should-not launched)
                (setq egfx-arcade--selected 0)
                (funcall captured-gp '(:type gamepad-button-down :button east :code 1 :pad 0 :value 1.0))
                (should launched)))
            ;; Launch refreshed catalog once; explicit refresh (`g') refreshes once more.
            (should (= catalog-calls 3))
            (egfx-arcade--refresh t)
            (should (= catalog-calls 4))))
      (setq egfx-arcade--custom-games
            (cl-remove "custom/gp-test" egfx-arcade--custom-games
                       :key (lambda (m) (plist-get m :id)) :test #'equal))
      (when (and buf (buffer-live-p buf)) (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-playtime-hook-bilingual-and-boss-key ()
  (let* ((tmp (make-temp-file "egfx-arcade-i18n-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-arcade--store-cache nil)
         (egfx-default-backend 'mock)
         (buf nil)
         (custom-buf nil)
         (custom-paused nil)
         (custom-muted nil))
    (unwind-protect
        (progn
          ;; Playtime hook accumulates seconds without incrementing :plays
          (egfx-arcade-record-launch "game/pixel-platformer")
          (let ((st1 (egfx-arcade-game-stats "game/pixel-platformer")))
            (should (= (plist-get st1 :plays) 1))
            (should (= (plist-get st1 :seconds) 0)))
          (run-hook-with-args 'egfx-game-playtime-hook "game/pixel-platformer" 2520)
          (let ((st2 (egfx-arcade-game-stats "game/pixel-platformer")))
            (should (= (plist-get st2 :plays) 1))
            (should (= (plist-get st2 :seconds) 2520)))
          (egfx-arcade-record-playtime "game/pixel-platformer" 60)
          (let ((st3 (egfx-arcade-game-stats "game/pixel-platformer")))
            (should (= (plist-get st3 :plays) 1))
            (should (= (plist-get st3 :seconds) 2580)))
          ;; Bilingual retained GPU UI rendering under 'en and 'zh-cn via egaf
          (cl-letf (((symbol-function 'egfx-canvas-size)
                     (lambda (_cv) '(1200 . 720))))
            (let ((egfx-game-language 'en))
              (setq buf (egfx-arcade))
              (with-current-buffer buf
                (egfx-arcade-search "Starlight")
                (let ((texts (plist-get (egaf-app-stats (egaf-buffer-app buf)) :texts)))
                  (should (member "All" texts))
                  (should (member "Local" texts))
                  (should (member "Web" texts))
                  (should (member "Fav" texts))
                  (should (member "Keys" texts))
                  (should (member "Hide" texts))
                  (should (member "Quit" texts))
                  (should (member "Play" texts))
                  (should (member "Keybindings" texts))
                  (should (cl-some (lambda (s) (and (stringp s) (string-match-p "1 play · 43m" s)))
                                   texts)))))
            (let ((egfx-game-language 'zh-cn))
              (with-current-buffer buf
                (egfx-arcade-search "Starlight")
                (let ((texts (plist-get (egaf-app-stats (egaf-buffer-app buf)) :texts)))
                  (should (member "全部" texts))
                  (should (member "本地" texts))
                  (should (member "网页" texts))
                  (should (member "收藏" texts))
                  (should (member "按键" texts))
                  (should (member "隐藏" texts))
                  (should (member "退出" texts))
                  (should (member "开始游戏" texts))
                  (should (member "按键设置" texts))
                  (should (cl-some (lambda (s) (and (stringp s) (string-match-p "1 次 · 43 分钟" s)))
                                   texts))))))
          ;; Decoupled Boss Key pauses/mutes arbitrary registered sessions with zero hardcoded modes
          (setq custom-buf (generate-new-buffer "*egfx-custom-session*"))
          (egfx-game-shell-register-session
           :buffer custom-buf
           :game-id "custom/third-party"
           :title "Third Party Engine"
           :pause-fn (lambda () (setq custom-paused t))
           :mute-fn (lambda (m) (setq custom-muted m)))
          (with-current-buffer buf
            (let ((count (egfx-arcade-boss-key)))
              (should (>= count 1))
              (should custom-paused)
              (should custom-muted)
              (should-not (derived-mode-p 'egfx-arcade-mode)))))
      (when (and custom-buf (buffer-live-p custom-buf)) (kill-buffer custom-buf))
      (when (and buf (buffer-live-p buf)) (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-webgame-offline-installer-and-sanitizers ()
  (let* ((py (egfx-arcade-test--find-python))
         (tmp (make-temp-file "egfx-arcade-inst-" t))
         (egfx-arcade-webgame-directory (expand-file-name "bundles" tmp))
         (egfx-arcade-webgame-prefer-offline t)
         (sand-zip (expand-file-name "sandspiel.zip" tmp))
         (adr-zip (expand-file-name "adarkroom.zip" tmp))
         (hex-zip (expand-file-name "hexgl.zip" tmp))
         (make-file-url
          (lambda (p)
            (if (eq system-type 'windows-nt)
                (concat "file:///" (replace-regexp-in-string "\\\\" "/" p))
              (concat "file://" p)))))
    (unless py
      (ert-skip "python3 required to create test zip archives"))
    (unwind-protect
        (progn
          ;; Build realistic GitHub-style single-root archives for offline install tests.
          (should
           (= 0
              (call-process
               py nil nil nil "-c"
               "import sys, zipfile
z1, z2, z3 = sys.argv[1:4]
with zipfile.ZipFile(z1, 'w') as zf:
    zf.writestr('sandspiel-gh-pages/index.html',
                '<html><head><link rel=\"stylesheet\" href=\"/styles.css\"/>'
                '<script async src=\"https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js\"></script>'
                '<script defer src=\"/main.test.js\"></script></head>'
                '<body><ins class=\"adsbygoogle\"></ins><canvas id=\"sand-canvas\"></canvas></body></html>')
    zf.writestr('sandspiel-gh-pages/styles.css', 'body{margin:0}')
    zf.writestr('sandspiel-gh-pages/main.test.js', 'var l={};l.p=\"/\";fetch(l.p+\"x.module.wasm\");')
with zipfile.ZipFile(z2, 'w') as zf:
    zf.writestr('adarkroom-main/index.html',
                '<html><script src=\"https://ajax.googleapis.com/ajax/libs/jquery/1.10.1/jquery.min.js\"></script>'
                '<script>if(!window.jQuery){document.write(\"local\");}</script></html>')
with zipfile.ZipFile(z3, 'w') as zf:
    zf.writestr('HexGL-master/index.html',
                '<html><link rel=\"icon\" href=\"http://hexgl.bkcore.com/favicon.png\">'
                '<script>var x=\"google-analytics.com\";</script><body>HexGL</body></html>')
"
               sand-zip adr-zip hex-zip)))
          (let ((egfx-arcade-webgame-catalog
                 (mapcar
                  (lambda (g)
                    (let ((copy (copy-sequence g)))
                      (pcase (plist-get copy :id)
                        ("sandspiel" (plist-put copy :archive-url (funcall make-file-url sand-zip)))
                        ("adarkroom" (plist-put copy :archive-url (funcall make-file-url adr-zip)))
                        ("hexgl"     (plist-put copy :archive-url (funcall make-file-url hex-zip))))
                      copy))
                  egfx-arcade-webgame-catalog)))
            ;; Before installation, offline-capable catalog entry is marked not installed yet.
            (should-not (egfx-arcade-webgame-installed-dir "sandspiel"))
            (let ((before (egfx-arcade-find-game "web/sandspiel")))
              (should before)
              (should (plist-get before :offline))
              (should-not (plist-get before :installed))
              (should (functionp (plist-get before :install-fn))))
            ;; Install Sandspiel offline bundle via file:// archive.
            (let ((dir (egfx-arcade-webgame-install "sandspiel" nil)))
              (should (stringp dir))
              (should (equal dir (egfx-arcade-webgame-installed-dir "sandspiel")))
              (let ((html (with-temp-buffer
                            (insert-file-contents (expand-file-name "index.html" dir))
                            (buffer-string)))
                    (js (with-temp-buffer
                          (insert-file-contents (expand-file-name "main.test.js" dir))
                          (buffer-string))))
                (should-not (string-match-p "adsbygoogle" html))
                (should (string-match-p "href=\"\\./styles\\.css\"" html))
                (should (string-match-p "src=\"\\./main\\.test\\.js\"" html))
                (should (string-match-p "l\\.p=\"\\./\"" js))))
            ;; Installed curated bundle upgrades its entry without duplicating `local/sandspiel'.
            (let ((entries (egfx-arcade-webgame-catalog-entries))
                  (after (egfx-arcade-find-game "web/sandspiel")))
              (should-not (cl-some (lambda (g) (equal (plist-get g :id) "local/sandspiel")) entries))
              (should (plist-get after :installed))
              (should (plist-get after :offline)))
            ;; Verify A Dark Room & HexGL offline sanitizers too.
            (let ((adr-dir (egfx-arcade-webgame-install "adarkroom" nil))
                  (hex-dir (egfx-arcade-webgame-install "hexgl" nil)))
              (let ((adr-html (with-temp-buffer
                                (insert-file-contents (expand-file-name "index.html" adr-dir))
                                (buffer-string)))
                    (hex-html (with-temp-buffer
                                (insert-file-contents (expand-file-name "index.html" hex-dir))
                                (buffer-string))))
                (should-not (string-match-p "ajax\\.googleapis\\.com" adr-html))
                (should (string-match-p "if(true){" adr-html))
                (should-not (string-match-p "google-analytics\\.com" hex-html))
                (should (string-match-p "href=\"favicon\\.png\"" hex-html))))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-egaf-pointer-clicks-and-retained-scroll ()
  (let* ((tmp (make-temp-file "egfx-arcade-ui-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-arcade--store-cache nil)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-click nil)
         (cap-wheel nil)
         (buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-click (plist-get args :on-click)
                           cap-wheel (plist-get args :on-wheel))
                     (apply orig-canvas args)))
                  ((symbol-function 'egfx-canvas-size)
                   (lambda (_cv) '(1200 . 720))))
          (setq buf (egfx-arcade))
          (with-current-buffer buf
            (let* ((app (egaf-buffer-app buf))
                   (card1-rect (egaf-layout-rect app '(card . 1)))
                   (fav-rect (egaf-layout-rect app 'arcade-fav))
                   (web-tab (egaf-layout-rect app '(seg . webgame)))
                   (sc-rect (egaf-layout-rect app 'arcade-scroll)))
              (should (egaf-live-p app))
              (should (= egfx-arcade--cols 5))
              (should card1-rect)
              (should fav-rect)
              (should web-tab)
              (should sc-rect)
              ;; Click card 1 -> selects card 1.
              (funcall cap-click (list :type 'click
                                       :x (+ (nth 0 card1-rect) 20.0)
                                       :y (+ (nth 1 card1-rect) 20.0)
                                       :button 'left :clicks 1))
              (should (= egfx-arcade--selected 1))
              ;; Click dock favorite button -> toggles favorite on card 1.
              (let* ((gid (plist-get (nth 1 egfx-arcade--items) :id))
                     (was-fav (and (plist-get (egfx-arcade-game-stats gid) :favorite) t)))
                (funcall cap-click (list :type 'click
                                         :x (+ (nth 0 fav-rect) 10.0)
                                         :y (+ (nth 1 fav-rect) 10.0)
                                         :button 'left :clicks 1))
                (should (eq (and (plist-get (egfx-arcade-game-stats gid) :favorite) t)
                            (not was-fav))))
              ;; Wheel over gallery hits O(1) GPU group transform scroll path.
              (funcall cap-wheel (list :type 'wheel
                                       :x (+ (nth 0 sc-rect) 100.0)
                                       :y (+ (nth 1 sc-rect) 100.0)
                                       :dy -4.0))
              (let ((st (egaf-app-stats app)))
                (should (plist-get st :last-scroll-only))
                (should (<= (plist-get st :last-ops) 2)))
              ;; Click segmented Web tab -> switches filter to `webgame'.
              (funcall cap-click (list :type 'click
                                       :x (+ (nth 0 web-tab) 15.0)
                                       :y (+ (nth 1 web-tab) 10.0)
                                       :button 'left :clicks 1))
              (should (eq egfx-arcade--filter 'webgame)))))
      (when (and buf (buffer-live-p buf)) (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-arcade-test-hub-state-preservation-and-clean-exit ()
  (let* ((tmp (make-temp-file "egfx-arcade-exit-" t))
         (egfx-arcade-data-file (expand-file-name "library.json" tmp))
         (egfx-default-backend 'mock)
         (egfx-game-gamepad-confirm-style 'nintendo)
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-gp nil)
         (code-buf (generate-new-buffer "arcade-user-code.el"))
         (game-buf1 nil)
         (game-buf2 nil)
         (arcade-buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-gp (plist-get args :on-gamepad))
                     (apply orig-canvas args))))
          (switch-to-buffer code-buf)
          (setq arcade-buf (egfx-arcade))
          (with-current-buffer arcade-buf
            (should (eq egfx-arcade--return-buf code-buf))
            (egfx-arcade-set-filter 'offline)
            (egfx-arcade-move 2)
            (should (eq egfx-arcade--filter 'offline))
            (should (= egfx-arcade--selected 2)))
          ;; Simulate launching a game buffer from Arcade.
          (setq game-buf1 (generate-new-buffer "*egfx-game: Test Session 1*"))
          (switch-to-buffer game-buf1)
          (egfx-game-shell-register-session
           :buffer game-buf1 :game-id "game/pixel-platformer" :title "Test 1")
          ;; `egfx-game-shell-quit' (`q') truly kills game-buf1 and returns to
          ;; `*egfx-arcade*' preserving `:filter', `:selected', and `:return-buf'.
          (egfx-game-shell-quit)
          (should-not (buffer-live-p game-buf1))
          (should (null (egfx-game-shell-active-sessions)))
          (should (eq (current-buffer) arcade-buf))
          (with-current-buffer arcade-buf
            (should (eq egfx-arcade--filter 'offline))
            (should (= egfx-arcade--selected 2))
            (should (eq egfx-arcade--return-buf code-buf)))
          ;; Launch a second game and call `egfx-game-shell-quit t' (`Q' / Exit All)
          ;; -> kills both game and `*egfx-arcade*', returning directly to code-buf.
          (setq game-buf2 (generate-new-buffer "*egfx-doom: Test Session 2*"))
          (switch-to-buffer game-buf2)
          (egfx-game-shell-register-session
           :buffer game-buf2 :game-id "doom/freedoom1" :title "Test 2")
          (egfx-game-shell-quit t)
          (should-not (buffer-live-p game-buf2))
          (should-not (buffer-live-p arcade-buf))
          (should (null (egfx-game-shell-active-sessions)))
          (should (eq (current-buffer) code-buf))
          ;; Reopen Arcade from code-buf; Joy-Con B (`south' under Nintendo style)
          ;; on `all' tab cleanly quits Arcade back to code-buf.
          (setq arcade-buf (egfx-arcade))
          (should (functionp cap-gp))
          (funcall cap-gp '(:type gamepad-button-down :button south :code 0 :pad 0 :value 1.0))
          (should-not (buffer-live-p arcade-buf))
          (should (eq (current-buffer) code-buf)))
      (dolist (b (list game-buf1 game-buf2 arcade-buf code-buf))
        (when (and b (buffer-live-p b)) (kill-buffer b)))
      (ignore-errors (delete-directory tmp t)))))

(provide 'egfx-arcade-tests)
;;; egfx-arcade-tests.el ends here
