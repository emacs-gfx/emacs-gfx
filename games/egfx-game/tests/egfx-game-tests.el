;;; egfx-game-tests.el --- Public API acceptance tests for egfx-game -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'bytecomp)
(require 'ert)
(require 'json)
(require 'egfx)
(require 'egfx-wgpu)
(require 'egfx-audio)
(require 'egfx-game)

(ert-deftest egfx-game-test-input-edges-and-gamepad ()
  (let ((inp (egfx-game-input-make)))
    ;; Press space (HID 44 -> jump)
    (egfx-game-input-feed-event inp '(:type key :code 44 :down t))
    (egfx-game-input-step inp)
    (should (egfx-game-action-held-p inp 'jump))
    (should (egfx-game-action-pressed-p inp 'jump))
    (should-not (egfx-game-action-released-p inp 'jump))
    ;; Next tick still held: pressed edge clears
    (egfx-game-input-step inp)
    (should (egfx-game-action-held-p inp 'jump))
    (should-not (egfx-game-action-pressed-p inp 'jump))
    ;; Release space: released edge fires
    (egfx-game-input-feed-event inp '(:type key :code 44 :down nil))
    (egfx-game-input-step inp)
    (should-not (egfx-game-action-held-p inp 'jump))
    (should (egfx-game-action-released-p inp 'jump))
    ;; Standard L0 egfx :on-key events (:type key-down / key-up with :scancode)
    (egfx-game-input-feed-event inp '(:type key-down :scancode 79 :key-sym right))
    (egfx-game-input-step inp)
    (should (egfx-game-action-held-p inp 'right))
    (should (> (egfx-game-axis inp 'left 'right) 0.9))
    (egfx-game-input-feed-event inp '(:type key-up :scancode 79 :key-sym right))
    (egfx-game-input-step inp)
    (should-not (egfx-game-action-held-p inp 'right))
    ;; Analog stick right triggers `right' action & axis > 0
    (egfx-game-input-feed-event inp '(:type gamepad-axis :code 0 :value 0.8))
    (egfx-game-input-step inp)
    (should (egfx-game-action-held-p inp 'right))
    (should (> (egfx-game-axis inp 'left 'right) 0.7))))

(ert-deftest egfx-game-test-tilemap-collision-camera-and-particles ()
  (let* ((tmp (make-temp-file "egfx-game-tmj-" nil ".tmj"))
         (map-obj
          '(:width 4 :height 3 :tilewidth 16 :tileheight 16
            :layers [(:name "solid" :type "tilelayer" :visible t
                      :data [0 0 0 0
                             0 0 0 0
                             1 1 1 1])
                     (:name "objects" :type "objectgroup"
                      :objects [(:name "hero" :type "spawn" :x 16 :y 8 :width 12 :height 14)])])))
    (unwind-protect
        (progn
          (with-temp-file tmp (insert (json-encode map-obj)))
          (let ((tm (egfx-game-tilemap-load tmp)))
            (should-not (egfx-game-tilemap-solid-p tm 1 0))
            (should (egfx-game-tilemap-solid-p tm 1 2))
            ;; Fall onto solid row y=32
            (let ((res (egfx-game-move-and-collide tm 16.0 16.0 12.0 14.0 0.0 120.0 0.1)))
              (should (plist-get res :grounded))
              (should (= (plist-get res :y) 18.0))))
          (should (egfx-game-aabb-overlap-p 0 0 10 10 5 5 10 10))
          (should-not (egfx-game-aabb-overlap-p 0 0 10 10 20 20 10 10))
          (should (egfx-game-circle-aabb-overlap-p 12 5 4 0 0 10 10))
          (let ((cam (egfx-game-camera-make 320 180 640 360)))
            (egfx-game-camera-shake cam 0.5)
            (egfx-game-camera-follow cam 400 200 0.016)
            (should (>= (egfx-game-camera-x cam) 0.0)))
          (let ((pool (egfx-game-particles-make)))
            (egfx-game-particles-burst pool 10 10 :count 8 :life 0.2)
            (should (= (egfx-game-particles-update pool 0.05) 8))
            (should (= (egfx-game-particles-update pool 0.5) 0))))
      (ignore-errors (delete-file tmp)))))

(ert-deftest egfx-game-test-host-scenes-saves-and-hot-reload ()
  (let* ((tmp-dir (make-temp-file "egfx-game-home-" t))
         (user-emacs-directory tmp-dir)
         (egfx-default-backend 'mock)
         (entered nil)
         (updated 0)
         (drawn 0)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egfx-game-start
                 :id "unit-test-game"
                 :title "Unit Test Game"
                 :virtual-w 320 :virtual-h 180
                 :start-loop nil
                 :initial-scene
                 (list :name 'play
                       :on-enter (lambda (_a) (setq entered t))
                       :on-update (lambda (_a _dt) (setq updated (1+ updated)))
                       :on-draw (lambda (_a b)
                                  (setq drawn (1+ drawn))
                                  (egfx-game-draw-rect b 10 10 16 16 1 0 0 1)))))
          (should entered)
          (should (>= updated 1))
          (should (>= drawn 1))
          (egfx-game-step-once app (/ 1.0 60.0))
          (should (>= updated 2))
          (with-current-buffer (egfx-game-app-buffer app)
            (should (derived-mode-p 'egfx-game-mode))
            (should (stringp (format-mode-line header-line-format)))
            (should (eq (egfx-game-toggle-pause) t))
            (should (eq (egfx-game-toggle-pause) nil))
            (should (eq (egfx-game-cycle-postfx) 'crt))
            (should (eq (egfx-game-cycle-postfx) 'bloom))
            (should (eq (egfx-game-toggle-mute) t))
            (should (eq (egfx-game-toggle-mute) nil)))
          ;; Save / load JSON persistence
          (egfx-game-save-data "unit-test-game" '(:score 420 :level 3) 1)
          (let ((loaded (egfx-game-load-data "unit-test-game" 1)))
            (should (= (plist-get loaded :score) 420))
            (should (= (plist-get loaded :level) 3)))
          ;; Project scaffold generates runnable files cleanly
          (let ((proj (egfx-new-game "star-hopper" tmp-dir)))
            (should (file-readable-p (expand-file-name "star-hopper.el" proj)))
            (should (file-readable-p (expand-file-name "assets/tuning.el" proj)))
            (should (file-readable-p (expand-file-name "tests/star-hopper-tests.el" proj)))))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app)))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egfx-game-test-centered-guide-and-ioc-keybindings ()
  ;; Guide popup renders data-driven specs and respects injectable hub callback.
  (let* ((hub-called nil)
         (egfx-game-hub-function (lambda () (setq hub-called t)))
         (buf (egfx-game-guide-show
               '(:title "Test Game"
                 :goal "Reach the summit."
                 :controls (("←/→" . "Move") ("Space" . "Jump"))
                 :emacs-keys (("p" . "Pause") ("?" . "Guide"))
                 :gamepad "D-Pad move · A jump"
                 :key-profile game))))
    (should (buffer-live-p buf))
    (with-current-buffer buf
      (let ((txt (buffer-string)))
        (should (string-match-p "Test Game" txt))
        (should (string-match-p "Reach the summit" txt))
        (should (string-match-p "Space" txt))))
    (egfx-game-open-hub)
    (should hub-called))
  ;; IoC keybinding registry persists custom rebinds, fires hooks, and resets.
  (let* ((tmp (make-temp-file "egfx-game-keys-" nil ".json"))
         (egfx-game-keys-file tmp)
         (egfx-game-keys--overrides nil)
         (egfx-game-keys--loaded t)
         (notified nil)
         (egfx-game-keys-change-hook (list (lambda (p) (push p notified)))))
    (unwind-protect
        (progn
          (egfx-game-keys-register
           'test-engine
           :title "Test Engine"
           :actions '((move-up "Move Up" up)
                      (action-a "Action A" space)))
          (should (memq 'game (egfx-game-keys-profiles)))
          (should (memq 'test-engine (egfx-game-keys-profiles)))
          (should (eq (cdr (assq 'left (egfx-game-keys-get 'game))) 'left))
          (should (eq (cdr (assq 'move-up (egfx-game-keys-get 'test-engine))) 'up))
          (should (equal (egfx-game-keys-key-label 'up) "↑"))
          (egfx-game-keys-set 'test-engine 'action-a 'j)
          (should (eq (cdr (assq 'action-a (egfx-game-keys-get 'test-engine))) 'j))
          (should (equal notified '(test-engine)))
          ;; Reload from disk in fresh cache state
          (setq egfx-game-keys--overrides nil egfx-game-keys--loaded nil)
          (should (eq (cdr (assq 'action-a (egfx-game-keys-get 'test-engine))) 'j))
          (egfx-game-keys-reset 'test-engine)
          (should (eq (cdr (assq 'action-a (egfx-game-keys-get 'test-engine))) 'space)))
      (setq egfx-game-keys--registry (assq-delete-all 'test-engine egfx-game-keys--registry))
      (when (file-exists-p tmp) (delete-file tmp)))))

(ert-deftest egfx-game-test-starlight-meadow-builtin-boot ()
  ;; Built-in 3-world Starlight Meadow boots cleanly, responds to arrow/space
  ;; movement, and reuses a single batch vector with zero per-frame reallocs.
  (let ((egfx-default-backend 'mock)
        (app nil))
    (unwind-protect
        (progn
          (setq app (egfx-game-starlight-play nil))
          (should (egfx-game-app-p app))
          (should (buffer-live-p (egfx-game-app-buffer app)))
          (let* ((batch (egfx-game-app-batch app))
                 (buf0 (egfx-game-batch-buf batch))
                 (inp (egfx-game-app-input app)))
            (egfx-game-step-once app (/ 1.0 60.0))
            (egfx-game-step-once app (/ 1.0 60.0))
            (should (eq buf0 (egfx-game-batch-buf batch)))
            (should (>= (egfx-game-app-ticks app) 2))
            ;; Real right-arrow & jump input advances hero cleanly
            (egfx-game-input-feed-event inp '(:type key-down :scancode 79))
            (dotimes (_ 12) (egfx-game-step-once app (/ 1.0 60.0)))
            (egfx-game-input-feed-event inp '(:type key-down :scancode 44))
            (dotimes (_ 4) (egfx-game-step-once app (/ 1.0 60.0)))
            (egfx-game-input-feed-event inp '(:type key-up :scancode 79))
            (egfx-game-input-feed-event inp '(:type key-up :scancode 44))
            (egfx-game-step-once app (/ 1.0 60.0))
            (should (eq buf0 (egfx-game-batch-buf batch)))))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app))))))

(ert-deftest egfx-game-test-anim-frame-loop-and-clamp ()
  ;; Default (omitted) and explicit :loop t wrap cyclically; :loop nil clamps.
  (let ((frames '(f0 f1 f2)))
    (should (eq (egfx-game-anim-frame frames 2.0 0.0) 'f0))
    (should (eq (egfx-game-anim-frame frames 2.0 0.6) 'f1))
    (should (eq (egfx-game-anim-frame frames 2.0 1.6) 'f0))
    (should (eq (egfx-game-anim-frame frames 2.0 2.1 :loop t) 'f1))
    (should (eq (egfx-game-anim-frame frames 2.0 0.0 :loop nil) 'f0))
    (should (eq (egfx-game-anim-frame frames 2.0 0.6 :loop nil) 'f1))
    (should (eq (egfx-game-anim-frame frames 2.0 1.1 :loop nil) 'f2))
    (should (eq (egfx-game-anim-frame frames 2.0 10.0 :loop nil) 'f2))
    ;; Positional nil also clamps cleanly for backwards compatibility.
    (should (eq (egfx-game-anim-frame frames 2.0 10.0 nil) 'f2))
    (should (eq (egfx-game-anim-frame frames 2.0 2.1 t) 'f1))))

(ert-deftest egfx-game-test-raw-pause-toggle-no-lockout ()
  ;; Pressing the raw pause key pauses the loop, and pressing it again while
  ;; paused unpauses cleanly without getting stuck in a paused lockout.
  (let ((egfx-default-backend 'mock)
        (updates 0)
        (app nil))
    (unwind-protect
        (progn
          (setq app
                (egfx-game-start
                 :id "pause-test"
                 :title "Pause Test"
                 :start-loop nil
                 :initial-scene
                 (list :name 'play
                       :on-update (lambda (_a _dt) (setq updates (1+ updates)))
                       :on-draw (lambda (_a b)
                                  (egfx-game-draw-rect b 0 0 8 8 1 1 1 1)))))
          (let ((inp (egfx-game-app-input app)))
            (should-not (egfx-game-app-paused app))
            (let ((u0 updates))
              ;; Press raw 'p' (HID 19 -> pause) and step via timer tick.
              (egfx-game-input-feed-event inp '(:type key-down :scancode 19))
              (setf (egfx-game-app-last-time app) (- (float-time) 0.03))
              (egfx-game--timer-tick app)
              (egfx-game--stop-timer app)
              (should (egfx-game-app-paused app))
              (should (= updates u0))
              ;; Release 'p' while paused: remains paused and does not advance.
              (egfx-game-input-feed-event inp '(:type key-up :scancode 19))
              (egfx-game--timer-tick app)
              (egfx-game--stop-timer app)
              (should (egfx-game-app-paused app))
              (should (= updates u0))
              ;; Press raw 'p' again while paused: must unpause cleanly.
              (egfx-game-input-feed-event inp '(:type key-down :scancode 19))
              (egfx-game--timer-tick app)
              (egfx-game--stop-timer app)
              (should-not (egfx-game-app-paused app))
              ;; Release 'p' and advance one frame: simulation resumes.
              (egfx-game-input-feed-event inp '(:type key-up :scancode 19))
              (egfx-game-step-once app (/ 1.0 60.0))
              (should (> updates u0)))))
      (when app
        (egfx-game--stop-timer app)
        (when (buffer-live-p (egfx-game-app-buffer app))
          (kill-buffer (egfx-game-app-buffer app)))))))

(ert-deftest egfx-game-test-i18n-detection-and-formatting ()
  ;; Explicit `en' / `zh-cn' overrides.
  (let ((egfx-game-language 'en))
    (should (eq (egfx-game-current-language) 'en))
    (should-not (egfx-game-zh-p))
    (should (equal (egfx-game-t "Play" "开始") "Play"))
    (should (equal (egfx-game-t '(:en "Resume" :zh "继续")) "Resume"))
    (should (equal (egfx-game-t '(:zh "仅中文")) "仅中文"))
    (should (equal (egfx-game-t "Plain") "Plain"))
    (should (null (egfx-game-t nil)))
    (should (equal (egfx-game-format-duration 0) ""))
    (should (equal (egfx-game-format-duration -5) ""))
    (should (equal (egfx-game-format-duration 42) "<1m"))
    (should (equal (egfx-game-format-duration 125) "2m"))
    (should (equal (egfx-game-format-duration 3600) "1h"))
    (should (equal (egfx-game-format-duration 5400) "1h 30m")))
  (let ((egfx-game-language 'zh-cn))
    (should (eq (egfx-game-current-language) 'zh-cn))
    (should (egfx-game-zh-p))
    (should (equal (egfx-game-t "Play" "开始") "开始"))
    (should (equal (egfx-game-t '(:en "Resume" :zh "继续")) "继续"))
    (should (equal (egfx-game-t '(:en "EN Only")) "EN Only"))
    (should (equal (egfx-game-format-duration 0) ""))
    (should (equal (egfx-game-format-duration 30) "<1 分钟"))
    (should (equal (egfx-game-format-duration 180) "3 分钟"))
    (should (equal (egfx-game-format-duration 7200) "2 小时"))
    (should (equal (egfx-game-format-duration 5460) "1 小时 31 分")))
  ;; Auto-detection from `current-language-environment' and locale env vars.
  (let ((egfx-game-language 'auto)
        (current-language-environment "Chinese-GB")
        (process-environment '("LANG=C")))
    (should (eq (egfx-game-current-language) 'zh-cn)))
  (let ((egfx-game-language 'auto)
        (current-language-environment "English")
        (process-environment '("LC_ALL=zh_CN.UTF-8")))
    (should (eq (egfx-game-current-language) 'zh-cn)))
  (let ((egfx-game-language 'auto)
        (current-language-environment "English")
        (process-environment '("LANG=en_US.UTF-8")))
    (should (eq (egfx-game-current-language) 'en))))

(ert-deftest egfx-game-test-shell-sessions-playtime-and-boss-key ()
  (let ((egfx-game-shell--sessions nil)
        (egfx-game-playtime-hook nil)
        (egfx-audio--backend 'mock)
        (now 1000.0)
        (recorded nil)
        (b1-paused nil)
        (b1-muted nil)
        (b2-paused nil)
        (b2-muted nil)
        (buf1 (generate-new-buffer " *test-shell-game-1*"))
        (buf2 (generate-new-buffer " *test-shell-game-2*")))
    (add-hook 'egfx-game-playtime-hook
              (lambda (gid secs) (push (cons gid secs) recorded)))
    (unwind-protect
        (cl-letf (((symbol-function 'float-time) (lambda (&optional _t) now)))
          (egfx-game-shell-register-session
           :buffer buf1 :game-id "game/alpha" :title "Alpha"
           :pause-fn (lambda () (setq b1-paused t))
           :mute-fn (lambda (m) (setq b1-muted m)))
          (egfx-game-shell-register-session
           :buffer buf2 :game-id "game/beta" :title "Beta"
           :pause-fn (lambda () (setq b2-paused t))
           :mute-fn (lambda (m) (setq b2-muted m)))
          (should (= (length (egfx-game-shell-active-sessions)) 2))
          ;; Run active for 12s, pause for 30s (must be excluded!), run 5s more -> 17s total.
          (setq now 1012.0)
          (egfx-game-shell-set-paused buf1 t)
          (setq now 1042.0)
          (egfx-game-shell-set-paused buf1 nil)
          (setq now 1047.0)
          (should (= (egfx-game-shell-flush-playtime buf1) 17))
          (should (equal recorded '(("game/alpha" . 17))))
          ;; Second flush with no elapsed time emits nothing.
          (should (= (egfx-game-shell-flush-playtime buf1) 0))
          (should (= (length recorded) 1))
          ;; Boss key pauses + mutes every active session without mode coupling.
          (setq now 1052.0)
          (should (= (egfx-game-shell-boss-key nil) 2))
          (should b1-paused)
          (should b1-muted)
          (should b2-paused)
          (should b2-muted)
          ;; Killing buffer automatically flushes remaining active playtime & unregisters.
          (kill-buffer buf1)
          (should (equal (car recorded) '("game/alpha" . 5)))
          (should (= (length (egfx-game-shell-active-sessions)) 1))
          ;; Boss key with hide-buffers buries live displayed game buffer.
          (switch-to-buffer buf2)
          (should (eq (current-buffer) buf2))
          (should (= (egfx-game-shell-boss-key t) 1))
          ;; Guide inherits shell :focus-fn and invokes :on-close without hub mode coupling.
          (let ((closed nil)
                (focused nil))
            (egfx-game-shell-register-session
             :buffer buf2 :game-id "game/beta" :title "Beta"
             :focus-fn (lambda () (setq focused t)))
            (egfx-game-guide-show
             (list :title '(:en "Beta Guide" :zh "Beta 说明")
                   :owner buf2
                   :hide-hub t
                   :on-close (lambda () (setq closed t))))
            (egfx-game--guide-return-to-game)
            (should closed)
            (should focused))
          ;; HUD button and bilingual focus indicator badges.
          (let ((egfx-game-language 'en))
            (should (string-match-p "Active" (egfx-game-shell-focus-indicator t)))
            (should (string-match-p "Click to play"
                                    (egfx-game-shell-focus-indicator nil #'ignore)))
            (let ((btn (egfx-game-shell-hl-button "Pause" #'ignore "Help" 'warning)))
              (should (equal (substring-no-properties btn) "Pause"))
              (should (eq (get-text-property 0 'pointer btn) 'hand))
              (should (keymapp (get-text-property 0 'local-map btn)))))
          (let ((egfx-game-language 'zh-cn))
            (should (string-match-p "操控中" (egfx-game-shell-focus-indicator t)))
            (should (string-match-p "点击操控"
                                    (egfx-game-shell-focus-indicator nil #'ignore)))))
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2)))))

(ert-deftest egfx-game-test-draw-text-bitmap-quads ()
  (let ((batch (egfx-game-batch-make)))
    (egfx-game-batch-begin batch)
    (let ((w1 (egfx-game-draw-text batch "W1: STARLIGHT 100% ×2!" 160 20
                                   :scale 1.5 :r 1.0 :g 0.9 :b 0.4
                                   :align 'center :shadow t)))
      (should (> w1 0.0))
      (should (> (egfx-game-batch-count batch) 40)))
    ;; Lowercase folds to uppercase and emits identical quad count to uppercase.
    (egfx-game-batch-begin batch)
    (egfx-game-draw-text batch "victory!" 10 10 :scale 1.0)
    (let ((n-lower (egfx-game-batch-count batch)))
      (egfx-game-batch-begin batch)
      (egfx-game-draw-text batch "VICTORY!" 10 10 :scale 1.0)
      (should (> n-lower 0))
      (should (= n-lower (egfx-game-batch-count batch))))))

(ert-deftest egfx-game-test-fixed-particle-pool-reuse ()
  (let* ((pool (egfx-game-particles-make :capacity 16))
         (vec0 (egfx-game-particles-data pool))
         (batch (egfx-game-batch-make)))
    ;; Over-emitting never exceeds capacity and reuses the single pre-allocated vector.
    (dotimes (_ 6)
      (egfx-game-particles-burst pool 50 50 :count 10 :life 0.4))
    (should (eq vec0 (egfx-game-particles-data pool)))
    (should (= (egfx-game-particles-count pool) 16))
    (should (= (egfx-game-particles-update pool 0.05) 16))
    (egfx-game-batch-begin batch)
    (egfx-game-draw-particles batch pool)
    (should (= (egfx-game-batch-count batch) 16))
    ;; Expiring clears live count while keeping the same backing vector.
    (should (= (egfx-game-particles-update pool 1.0) 0))
    (should (eq vec0 (egfx-game-particles-data pool)))))

(ert-deftest egfx-game-test-scaffold-arcade-registration-and-makefile ()
  (let* ((tmp-dir (make-temp-file "egfx-game-scaf-" t))
         (proj (egfx-new-game "nebula-dash" tmp-dir)))
    (unwind-protect
        (let ((src (with-temp-buffer
                     (insert-file-contents (expand-file-name "nebula-dash.el" proj))
                     (buffer-string)))
              (mk (with-temp-buffer
                    (insert-file-contents (expand-file-name "Makefile" proj))
                    (buffer-string)))
              (rd (with-temp-buffer
                    (insert-file-contents (expand-file-name "README.md" proj))
                    (buffer-string))))
          (should (string-match-p "(with-eval-after-load 'egfx-arcade" src))
          (should (string-match-p "egfx-arcade-register-game" src))
          (should (string-match-p "^test:" mk))
          (should (string-match-p "^check:" mk))
          (should (string-match-p "nebula-dash-play" rd))
          (should (string-match-p "make test" rd))
          ;; Generated project compiles cleanly with warnings-as-errors.
          (let ((byte-compile-error-on-warn t))
            (should (byte-compile-file (expand-file-name "nebula-dash.el" proj)))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egfx-game-test-starlight-snow-world-and-banners ()
  (let ((egfx-default-backend 'mock)
        (egfx-audio--backend 'mock)
        (egfx-game-language 'en)
        (app nil))
    (unwind-protect
        (progn
          (egfx-audio-start 48000)
          (setq app (egfx-game-starlight-play nil))
          (should (string-match-p "Sunny Meadow" (egfx-game-app-title app)))
          ;; Load World 3 and verify `snow' theme + bilingual English title + all phase banners.
          (egfx-game-starlight--load-world app 3 t)
          (let ((st (egfx-game-app-user-data app)))
            (should (eq (egfx-game-starlight--state-sky-theme st) 'snow))
            (should (string-match-p "Starlight Snowpeak" (egfx-game-app-title app)))
            (should (integerp (egfx-game-starlight--state-bgm-lead st)))
            ;; Step past BGM note interval and verify procedural note fires.
            (dotimes (_ 16)
              (egfx-game-step-once app (/ 1.0 60.0)))
            (should (> (egfx-game-batch-count (egfx-game-app-batch app)) 80))
            (should (> (plist-get (egfx-audio-status) :voices) 0))
            ;; Verify level-clear, victory, and gameover pixel-text banners render cleanly.
            (dolist (ph '(level-clear victory gameover))
              (setf (egfx-game-starlight--state-phase st) ph
                    (egfx-game-starlight--state-phase-timer st) 1.5)
              (egfx-game-step-once app (/ 1.0 60.0))
              (should (> (egfx-game-batch-count (egfx-game-app-batch app)) 100))))
          ;; Killing buffer stops voices and unloads clips via :on-exit.
          (kill-buffer (egfx-game-app-buffer app))
          (setq app nil)
          (should (= (plist-get (egfx-audio-status) :voices) 0))
          (should (= (plist-get (egfx-audio-status) :clips) 0)))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app)))
      (ignore-errors (egfx-audio-stop)))))

(ert-deftest egfx-game-test-neon-survivors-headless-combat-and-zero-gc ()
  ;; Neon Survivors boots cleanly headless, spawns Wave 1 enemies, moves with
  ;; WASD + dash, auto-fires plasma bolts to kill foes & drop XP gems, pulses
  ;; synthwave BGM, and never reallocates any pool or batch vector over 120 ticks.
  (let ((egfx-default-backend 'mock)
        (egfx-audio--backend 'mock)
        (egfx-game-language 'en)
        (app nil))
    (unwind-protect
        (progn
          (egfx-audio-start 48000)
          (setq app (egfx-game-neon-play nil))
          (should (egfx-game-app-p app))
          (should (equal (egfx-game-app-id app) "game/neon-survivors"))
          (should (string-match-p "Neon Survivors" (egfx-game-app-title app)))
          (should (eq (egfx-game-app-postfx app) 'bloom))
          (let* ((st (egfx-game-app-user-data app))
                 (batch (egfx-game-app-batch app))
                 (inp (egfx-game-app-input app))
                 (buf0 (egfx-game-batch-buf batch))
                 (part0 (egfx-game-particles-data (egfx-game-neon--state-particles st)))
                 (proj0 (egfx-game-neon--state-projs st))
                 (enem0 (egfx-game-neon--state-enemies st))
                 (gem0 (egfx-game-neon--state-gems st))
                 (trail0 (egfx-game-neon--state-trails st))
                 (saw-proj nil)
                 (saw-enemy nil)
                 (dt (/ 1.0 60.0)))
            ;; Move diagonally with D + W and trigger dash via Space.
            (egfx-game-input-feed-event inp '(:type key-down :key-sym d))
            (egfx-game-input-feed-event inp '(:type key-down :key-sym w))
            (dotimes (_ 12) (egfx-game-step-once app dt))
            (should (> (egfx-game-neon--state-px st) 325.0))
            (should (< (egfx-game-neon--state-py st) 175.0))
            (egfx-game-input-feed-event inp '(:type key-down :key-sym space))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym space))
            (should (> (egfx-game-neon--state-dash-cd st) 0.0))
            (egfx-game-input-feed-event inp '(:type key-up :key-sym d))
            (egfx-game-input-feed-event inp '(:type key-up :key-sym w))
            ;; Step remaining ticks to 120+ total; observe waves, shots, hits, kills & XP.
            (dotimes (_ 110)
              (egfx-game-step-once app dt)
              (when (> (egfx-game-neon--state-proj-live st) 0) (setq saw-proj t))
              (when (> (egfx-game-neon--state-enemy-live st) 0) (setq saw-enemy t)))
            (should (>= (egfx-game-app-ticks app) 120))
            (should saw-enemy)
            (should saw-proj)
            (should (> (egfx-game-neon--state-kills st) 0))
            (should (> (egfx-game-neon--state-score st) 0))
            (should (or (> (egfx-game-neon--state-gem-live st) 0)
                        (> (egfx-game-neon--state-xp st) 0)))
            (should (> (egfx-game-batch-count batch) 80))
            (should (> (plist-get (egfx-audio-status) :voices) 0))
            ;; Strict zero-reallocation invariant across all fixed pools & batch buffer.
            (should (eq buf0 (egfx-game-batch-buf batch)))
            (should (eq part0 (egfx-game-particles-data (egfx-game-neon--state-particles st))))
            (should (eq proj0 (egfx-game-neon--state-projs st)))
            (should (eq enem0 (egfx-game-neon--state-enemies st)))
            (should (eq gem0 (egfx-game-neon--state-gems st)))
            (should (eq trail0 (egfx-game-neon--state-trails st))))
          ;; Buffer teardown stops audio voices and unloads every synthesized clip.
          (kill-buffer (egfx-game-app-buffer app))
          (setq app nil)
          (should (= (plist-get (egfx-audio-status) :voices) 0))
          (should (= (plist-get (egfx-audio-status) :clips) 0)))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app)))
      (ignore-errors (egfx-audio-stop)))))

(ert-deftest egfx-game-test-neon-survivors-upgrades-tuning-boss-and-restart ()
  ;; Verify XP magnet + level-up choices (1/2/3), orbiting blades, live
  ;; tuning.el hot-reload, Wave 5 Boss victory + endless mode, and Game Over -> R restart.
  (let* ((tmp-dir (make-temp-file "egfx-neon-test-" t))
         (tmp-tune (expand-file-name "tuning.el" tmp-dir))
         (user-emacs-directory tmp-dir)
         (egfx-default-backend 'mock)
         (egfx-audio--backend 'mock)
         (egfx-game-language 'en)
         (dt (/ 1.0 60.0))
         (app nil))
    (unwind-protect
        (progn
          (setq app (egfx-game-neon-play nil))
          (let* ((st (egfx-game-app-user-data app))
                 (inp (egfx-game-app-input app))
                 (batch (egfx-game-app-batch app))
                 (proj0 (egfx-game-neon--state-projs st)))
            ;; 1. Spawn a high-value XP gem inside magnet range -> triggers level-up.
            (egfx-game-neon--spawn-gem st (+ (egfx-game-neon--state-px st) 18.0)
                                       (egfx-game-neon--state-py st) 5)
            (dotimes (_ 10) (egfx-game-step-once app dt))
            (should (eq (egfx-game-neon--state-phase st) 'levelup))
            (should (= (egfx-game-neon--state-level st) 2))
            ;; Pick [1] Rapid Fire via canonical HID key `\1'.
            (egfx-game-input-feed-event inp '(:type key-down :key-sym \1))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym \1))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-bonus-fire-rate st) 1))
            ;; Pick [2] Multi-Shot via canonical HID key `\2'.
            (setf (egfx-game-neon--state-xp st) (egfx-game-neon--state-xp-next st))
            (egfx-game-neon--trigger-levelup app st)
            (egfx-game-step-once app dt)
            (should (eq (egfx-game-neon--state-phase st) 'levelup))
            (egfx-game-input-feed-event inp '(:type key-down :key-sym \2))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym \2))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-bonus-spread st) 1))
            ;; Pick [3] Orbit Blade via canonical HID key `\3'.
            (setf (egfx-game-neon--state-xp st) (egfx-game-neon--state-xp-next st))
            (egfx-game-neon--trigger-levelup app st)
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-down :key-sym \3))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym \3))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-blade-count st) 1))
            ;; Exercise all enemy archetypes (dasher, tank with damage bar, orbiter) + orbit blade hit.
            (let* ((px (egfx-game-neon--state-px st))
                   (py (egfx-game-neon--state-py st))
                   (tslot (egfx-game-neon--spawn-enemy st (+ px 24.0) py 'tank)))
              (egfx-game-neon--spawn-enemy st (- px 46.0) (+ py 20.0) 'dasher)
              (egfx-game-neon--spawn-enemy st (+ px 48.0) (- py 24.0) 'orbiter)
              (egfx-game-neon--damage-enemy app st tslot 2.0 0.0 0.0)
              (dotimes (_ 35) (egfx-game-step-once app dt))
              (should (> (egfx-game-batch-count batch) 100)))
            ;; 2. Live tuning.el hot-reload via `egfx-game-watch-file' + `save-buffer'.
            (with-temp-file tmp-tune
              (insert "(:player-speed 132.0 :fire-rate 5.5 :spread-count 3 :bullet-speed 310.0 :magnet-radius 72.0 :postfx crt :bgm-enabled nil)\n"))
            (egfx-game-watch-file
             app tmp-tune
             (lambda (a p) (egfx-game-neon--apply-tuning a (egfx-game-neon--read-tuning p))))
            (let ((tbuf (find-file-noselect tmp-tune)))
              (unwind-protect
                  (with-current-buffer tbuf
                    (set-buffer-modified-p t)
                    (save-buffer))
                (when (buffer-live-p tbuf) (kill-buffer tbuf))))
            (should (= (egfx-game-neon--state-tune-fire-rate st) 5.5))
            (should (= (egfx-game-neon--state-tune-spread-count st) 3))
            (should (= (egfx-game-neon--state-tune-bullet-speed st) 310.0))
            (should (eq (egfx-game-app-postfx app) 'crt))
            (should-not (egfx-game-neon--state-tune-bgm-enabled st))
            ;; Earned upgrades remain intact after hot-reload.
            (should (= (egfx-game-neon--state-bonus-fire-rate st) 1))
            (should (= (egfx-game-neon--state-blade-count st) 1))
            ;; 3. Wave 5 Boss spawns, renders Boss bar, and defeat triggers Victory -> Endless.
            (setf (egfx-game-neon--state-wave st) 5
                  (egfx-game-neon--state-boss-spawned st) nil)
            (egfx-game-step-once app dt)
            (should (egfx-game-neon--state-boss-spawned st))
            (should (>= (egfx-game-neon--state-boss-slot st) 0))
            (egfx-game-neon--damage-enemy app st (egfx-game-neon--state-boss-slot st) 999.0 0.0 0.0)
            (should (eq (egfx-game-neon--state-phase st) 'victory))
            (egfx-game-step-once app dt)
            (should (> (egfx-game-batch-count batch) 100))
            ;; Pressing Space in Victory enters Endless Mode (Wave 6).
            (egfx-game-input-feed-event inp '(:type key-down :key-sym space))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym space))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (egfx-game-neon--state-endless-p st))
            (should (= (egfx-game-neon--state-wave st) 6))
            ;; 4. Game Over transition + R quick restart resets state in-place.
            (setf (egfx-game-neon--state-hp st) 1
                  (egfx-game-neon--state-invuln st) 0.0
                  (egfx-game-neon--state-dash-timer st) 0.0)
            (egfx-game-neon--hurt-player app st)
            (should (eq (egfx-game-neon--state-phase st) 'gameover))
            (egfx-game-step-once app dt)
            (should (> (egfx-game-batch-count batch) 100))
            (egfx-game-input-feed-event inp '(:type key-down :key-sym r))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type key-up :key-sym r))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-hp st) 5))
            (should (= (egfx-game-neon--state-wave st) 1))
            (should (= (egfx-game-neon--state-level st) 1))
            (should (= (egfx-game-neon--state-score st) 0))
            (should (eq proj0 (egfx-game-neon--state-projs st)))))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app)))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egfx-game-test-gamepad-menu-hub-and-neon-upgrades ()
  ;; 1. Shell Home and Select+Start chords pause active game, open guide, and return to hub.
  (let* ((egfx-default-backend 'mock)
         (egfx-game-gamepad-confirm-style 'xbox)
         (buf (generate-new-buffer " *egfx-gp-shell-test*"))
         (paused nil)
         (resumed nil)
         (focused nil)
         (hub-called nil)
         (egfx-game-hub-function (lambda () (setq hub-called t)))
         (guide-opened 0))
    (unwind-protect
        (progn
          (egfx-game-shell-register-session
           :buffer buf
           :game-id "test/gp-menu"
           :title "GP Menu Test"
           :pause-fn (lambda () (setq paused t))
           :resume-fn (lambda () (setq paused nil resumed t))
           :focus-fn (lambda () (setq focused t)))
          (let ((open-guide
                 (lambda ()
                   (setq guide-opened (1+ guide-opened))
                   (egfx-game-guide-show
                    (list :title "GP Menu Test"
                          :owner buf
                          :controls '(("A" . "Jump")))))))
            ;; Select+Start chord pauses game and opens centered controls modal.
            (should-not (egfx-game-shell-handle-gamepad
                         buf '(:type gamepad-button-down :pad 0 :button select) open-guide))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button start) open-guide))
            (should paused)
            (should (= guide-opened 1))
            (should (egfx-game-guide-visible-p))
            ;; Release chord cleanly.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-up :pad 0 :button select) open-guide))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-up :pad 0 :button start) open-guide))
            ;; East button dismisses guide, auto-resumes session, and restores focus.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button east) open-guide))
            (should-not (egfx-game-guide-visible-p))
            (should resumed)
            (should-not paused)
            (should focused)
            ;; Home button re-opens guide; navigating right to Arcade Hub and pressing South
            ;; kills the active game session buffer and opens hub.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button home) open-guide))
            (should (egfx-game-guide-visible-p))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button dpad-right) open-guide))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button south) open-guide))
            (should hub-called)
            (should paused)
            (should-not (buffer-live-p buf))
            (should-not (egfx-game-guide-visible-p))))
      (ignore-errors (egfx-game-guide-hide))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 2. Bare ESC, instant Select (`-'), Nintendo A/B confirm, and `egfx-game-shell-quit'.
  (let* ((egfx-default-backend 'mock)
         (egfx-game-gamepad-confirm-style 'nintendo)
         (egfx-game-hub-function nil)
         (buf (generate-new-buffer " *egfx-esc-quit-test*"))
         (paused nil))
    (unwind-protect
        (progn
          (egfx-game-shell-register-session
           :buffer buf
           :game-id "test/esc-quit"
           :title "ESC Quit Test"
           :pause-fn (lambda () (setq paused t))
           :resume-fn (lambda () (setq paused nil))
           :focus-fn #'ignore)
          (let ((open-guide
                 (lambda ()
                   (egfx-game-guide-show
                    (list :title "ESC Quit Test"
                          :owner buf
                          :controls '(("ESC" . "Pause Menu")))))))
            ;; Bare ESC pauses game and opens centered modal.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type key-down :key-sym escape :modifiers nil :repeat nil)
                     open-guide t))
            (should paused)
            (should (egfx-game-guide-visible-p))
            ;; Second bare ESC closes modal and auto-resumes game.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type key-down :key-sym escape :modifiers nil :repeat nil)
                     open-guide t))
            (should-not paused)
            (should-not (egfx-game-guide-visible-p))
            ;; Instant Select (`-') pauses and opens modal; Nintendo B(south) backs out & resumes.
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button select)
                     open-guide t))
            (should paused)
            (should (egfx-game-guide-visible-p))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button south)
                     open-guide t))
            (should-not paused)
            (should-not (egfx-game-guide-visible-p))
            ;; Re-open via instant Select, move right to Quit Game (q), press Nintendo A(east) -> kills game buffer!
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button select)
                     open-guide t))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button dpad-right)
                     open-guide t))
            (should (egfx-game-shell-handle-gamepad
                     buf '(:type gamepad-button-down :pad 0 :button east)
                     open-guide t))
            (should-not (egfx-game-guide-visible-p))
            (should-not (buffer-live-p buf))
            (should (null (egfx-game-shell-active-sessions)))))
      (ignore-errors (egfx-game-guide-hide))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 3. Neon Survivors supports full gamepad upgrade drafts, victory endless, and gameover retry.
  (let* ((egfx-default-backend 'mock)
         (egfx-game-gamepad-confirm-style 'xbox)
         (egfx-game-neon-postfx 'none)
         (egfx-game-saves-directory (make-temp-file "egfx-neon-gp-saves-" t))
         (app nil))
    (unwind-protect
        (progn
          (setq app (egfx-game-neon-play nil))
          (let* ((st (egfx-game-app-user-data app))
                 (inp (egfx-game-app-input app))
                 (dt (egfx-game-app-fixed-dt app)))
            ;; Level-up draft choice 1 via GP West (code 2).
            (egfx-game-neon--trigger-levelup app st)
            (should (eq (egfx-game-neon--state-phase st) 'levelup))
            (egfx-game-input-feed-event inp '(:type gamepad-button-down :button west :code 2))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type gamepad-button-up :button west :code 2))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-bonus-fire-rate st) 1))
            ;; Level-up draft choice 2 via GP North (code 3).
            (egfx-game-neon--trigger-levelup app st)
            (egfx-game-input-feed-event inp '(:type gamepad-button-down :button north :code 3))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type gamepad-button-up :button north :code 3))
            (should (= (egfx-game-neon--state-bonus-spread st) 1))
            ;; Level-up draft choice 3 via GP R1 (code 5).
            (egfx-game-neon--trigger-levelup app st)
            (egfx-game-input-feed-event inp '(:type gamepad-button-down :button r1 :code 5))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type gamepad-button-up :button r1 :code 5))
            (should (= (egfx-game-neon--state-blade-count st) 1))
            ;; Game Over retry via GP South (code 0).
            (setf (egfx-game-neon--state-phase st) 'gameover)
            (egfx-game-input-feed-event inp '(:type gamepad-button-down :button south :code 0))
            (egfx-game-step-once app dt)
            (egfx-game-input-feed-event inp '(:type gamepad-button-up :button south :code 0))
            (should (eq (egfx-game-neon--state-phase st) 'play))
            (should (= (egfx-game-neon--state-level st) 1))))
      (when (and app (buffer-live-p (egfx-game-app-buffer app)))
        (kill-buffer (egfx-game-app-buffer app)))
      (ignore-errors (delete-directory egfx-game-saves-directory t))))
  ;; 3. Nintendo auto-detection swaps UI menu confirm/back to A(east)/B(south).
  (cl-letf (((symbol-function 'egfx-gamepads)
             (lambda () '((:id 0 :name "Joy-Con (L/R)" :buttons nil :axes nil)))))
    (let ((egfx-game-gamepad-confirm-style 'auto))
      (should (egfx-game-gamepad-nintendo-p 0))
      (should (eq (egfx-game-gamepad-ui-role 'east 0) 'confirm))
      (should (eq (egfx-game-gamepad-ui-role 'south 0) 'back)))
    (let ((egfx-game-gamepad-confirm-style 'xbox))
      (should-not (egfx-game-gamepad-nintendo-p 0))
      (should (eq (egfx-game-gamepad-ui-role 'south 0) 'confirm))
      (should (eq (egfx-game-gamepad-ui-role 'east 0) 'back))))
  (cl-letf (((symbol-function 'egfx-gamepads)
             (lambda () '((:id 0 :name "Xbox Wireless Controller" :buttons nil :axes nil)))))
    (let ((egfx-game-gamepad-confirm-style 'auto))
      (should-not (egfx-game-gamepad-nintendo-p 0))
      (should (eq (egfx-game-gamepad-ui-role 'south 0) 'confirm))
      (should (eq (egfx-game-gamepad-ui-role 'east 0) 'back)))
    (let ((egfx-game-gamepad-confirm-style 'nintendo))
      (should (egfx-game-gamepad-nintendo-p 0))
      (should (eq (egfx-game-gamepad-ui-role 'east 0) 'confirm))
      (should (eq (egfx-game-gamepad-ui-role 'south 0) 'back)))))

(provide 'egfx-game-tests)
;;; egfx-game-tests.el ends here
