;;; egfx-game-tests.el --- Public API acceptance tests for egfx-game -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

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

(provide 'egfx-game-tests)
;;; egfx-game-tests.el ends here
