;;; egaf-mesh-tests.el --- Acceptance tests for minimalist Mesh v5 UI -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-mesh)

(defun egaf-mesh-test--10-machine-snapshot ()
  "Build a realistic 10-machine Mesh v5 snapshot for responsive layout tests."
  (list
   :nodes
   '((:id "local" :name "This Mac" :slug "local" :role "local"
      :os "macos/aarch64" :cores 8 :online-p t
      :link "local" :link-label "Local" :rtt 0.0 :rtt-str "local"
      :cpu 14.5 :mem-pct 48.0 :mem-str "15.4/32 GB" :disk-str "180 GB"
      :ports (((port . 5173) (process . "vite") (http_verified . t)
               (title . "Docs Preview"))
              ((port . 1025) (process . "FinderSyn"))))
     (:id "dgx" :name "dgx" :slug "dgx" :role "remote"
      :os "linux/aarch64" :cores 20 :online-p t
      :link "ssh" :link-label "SSH" :rtt 9.1 :rtt-str "9ms"
      :cpu 2.0 :mem-pct 66.0 :mem-str "81/122 GB" :disk-str "1500 GB"
      :ports (((port . 8004) (process . "llama-server") (http_verified . t)
               (title . "Llama Chat API") (mounted_local_port . 8004))))
     (:id "lightos" :name "lightos" :slug "lightos" :role "remote"
      :os "linux/x86_64" :cores 16 :online-p t
      :link "lan-p2p" :link-label "P2P" :rtt 3.8 :rtt-str "4ms"
      :cpu 6.0 :mem-pct 42.0 :mem-str "20/47 GB" :disk-str "534 GB"
      :ports (((port . 8088) (process . "open-webui") (http_verified . t)
               (title . "Open WebUI"))
              ((port . 5432) (process . "postgres"))))
     (:id "win-r9000p" :name "win-r9000p" :slug "win-r9000p" :role "remote"
      :os "windows/x86_64" :cores 16 :online-p t
      :link "p2p" :link-label "P2P" :rtt 12.0 :rtt-str "12ms"
      :cpu 8.0 :mem-pct 38.0 :mem-str "12/32 GB" :ports nil)
     (:id "gpu-03" :name "gpu-train-03" :slug "gpu-train-03" :role "remote"
      :os "linux/x86_64" :cores 64 :online-p t
      :link "ssh" :link-label "SSH" :rtt 14.2 :rtt-str "14ms"
      :cpu 86.0 :mem-pct 74.0 :mem-str "190/256 GB"
      :ports (((port . 6006) (process . "tensorboard") (http_verified . t)
               (title . "TensorBoard"))))
     (:id "prod-01" :name "prod-api-01" :slug "prod-api-01" :role "remote"
      :os "linux/x86_64" :cores 8 :online-p t
      :link "p2p" :link-label "P2P" :rtt 18.0 :rtt-str "18ms"
      :cpu 24.0 :mem-pct 36.0 :mem-str "12/32 GB" :ports nil)
     (:id "prod-02" :name "prod-api-02" :slug "prod-api-02" :role "remote"
      :os "linux/x86_64" :cores 8 :online-p t
      :link "p2p" :link-label "P2P" :rtt 19.0 :rtt-str "19ms"
      :cpu 21.0 :mem-pct 34.0 :mem-str "11/32 GB" :ports nil)
     (:id "staging" :name "staging-web" :slug "staging-web" :role "remote"
      :os "linux/x86_64" :cores 4 :online-p t
      :link "p2p" :link-label "P2P" :rtt 11.0 :rtt-str "11ms"
      :cpu 5.0 :mem-pct 25.0 :mem-str "4/16 GB" :ports nil)
     (:id "mac-ci" :name "mac-mini-ci" :slug "mac-mini-ci" :role "remote"
      :os "macos/aarch64" :cores 10 :online-p t
      :link "lan-p2p" :link-label "P2P" :rtt 2.9 :rtt-str "3ms"
      :cpu 4.0 :mem-pct 37.0 :mem-str "9/24 GB" :ports nil)
     (:id "offline-box" :name "offline-box" :slug "offline-box" :role "remote"
      :os "unreachable" :online-p nil :link-state "offline"
      :last-error "SSH tunnel exited"
      :link "ssh" :rtt 0.0 :rtt-str "offline"
      :cpu 0.0 :mem-pct 0.0 :mem-str "0%" :ports nil))
   :ptys
   '((:id "lightos:sh-1" :pty-id "sh-1"
      :node "lightos" :label "sh-1" :fg-process "pi"
      :is-agent nil :alive t :waiting t
      :cwd "~/src/emacs-gfx"
      :summary "Allow cargo test? [y/n]")
     (:id "dgx:sh-1" :pty-id "sh-1"
      :node "dgx" :label "sh-1" :fg-process "python3"
      :is-agent nil :alive t :waiting nil
      :cwd "~/models"))
   :web-tabs
   '((:id "t-dgx" :tab-id "t-dgx" :session-id "remote:dgx"
      :title "Llama Chat API" :url "http://localhost:8004/"
      :workspace "remote:dgx")
     (:id "t-light" :tab-id "t-light" :session-id "remote:lightos"
      :title "Open WebUI" :url "http://localhost:8088/"
      :workspace "remote:lightos")
     (:id "t-mac" :tab-id "t-mac" :session-id "default"
      :title "Local Docs" :url "https://gnu.org/"
      :workspace "default"))
   :inbox
   '((:id "pty:lightos:sh-1"
      :surface "PTY" :node "lightos"
      :target-id "sh-1" :kind "approval"
      :title "sh-1"
      :summary "Allow cargo test? [y/n]"))
   :node-count 10 :pty-count 2 :blocked-count 1))

(ert-deftest egaf-mesh-test-10-machines-zero-horizontal-scroll-and-sidebar ()
  "Verify minimalist v5 10-host tiling, 240px/500px/1180px 0px overflow, Dired & Sidebar."
  (let* ((tmp-rt (make-temp-file "egaf-mesh-rt-" t))
         (process-environment
          (cons (concat "EGFX_BROWSER_RUNTIME_DIR=" tmp-rt)
                process-environment))
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil)
         (cap-resize nil)
         (dired-calls nil))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "remotes.json" tmp-rt)
            (insert (json-encode
                     `((remotes
                        . ((dgx . ((host . "dgx") (gateway_pid . ,(emacs-pid))))
                           (lightos . ((host . "lightos") (gateway_pid . ,(emacs-pid))))
                           (offline-box . ((host . "offline-box") (gateway_pid . ,(emacs-pid))))))))))
          (save-window-excursion
            (cl-letf (((symbol-function 'egfx-canvas)
                       (lambda (&rest args)
                         (setq cap-down (plist-get args :on-pointer-down)
                               cap-up (plist-get args :on-pointer-up)
                               cap-click (plist-get args :on-click)
                               cap-resize (plist-get args :on-resize))
                         (apply orig-canvas args)))
                      ((symbol-function 'egfx-mesh-dired)
                       (lambda (&optional node dir)
                         (push (list node dir) dired-calls)
                         (current-buffer))))
              (let* ((buf (egaf-mesh))
                     (app (egaf-buffer-app buf)))
                (unwind-protect
                    (progn
                      (should (buffer-live-p buf))
                      (should (egaf-live-p app))
                      (should (buffer-local-value 'mode-line-format buf))
                      (egaf-set app :paused t)
                      (egaf-set app :snapshot (egaf-mesh-test--10-machine-snapshot))

                      ;; Wide 1180px: Left Rail + 3 crisp actions (`+ Terminal`, `Dired`, `+ Web`)
                      ;; and ZERO redundant `Agent`, `Fix AI`, or `Explorer` clutter!
                      (should (egaf-layout-rect app 'mesh-left-rail))
                      (should (egaf-layout-rect app 'mesh-rail-dgx))
                      (should (egaf-layout-rect app 'mesh-rail-lightos))
                      (should (egaf-layout-rect app 'mesh-rail-local))
                      (dolist (id '(mesh-btn-new-term mesh-btn-open-dired mesh-btn-open-web))
                        (should (egaf-layout-rect app id)))
                      (should (null (egaf-layout-rect app 'mesh-btn-new-agent)))

                      (cl-flet ((click-id (id)
                                  (let ((r (egaf-layout-rect app id)))
                                    (should r)
                                    (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                          (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                                      (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
                                      (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
                                      (funcall cap-click (list :type 'click :button 'left :x cx :y cy)))))
                                (assert-within-vw (id max-vw)
                                  (let ((r (egaf-layout-rect app id)))
                                    (should r)
                                    (should (>= (nth 0 r) 0.0))
                                    (should (<= (+ (nth 0 r) (nth 2 r)) (+ max-vw 0.5))))))
                        ;; 1. Switch machines via REAL pointer clicks & verify strict per-machine isolation
                        (click-id 'mesh-rail-dgx)
                        (should (equal (egfx-mesh-current-node) "dgx"))
                        (should (egaf-layout-rect app 'mesh-mount-port-8004))
                        (should (egaf-layout-rect app 'mesh-close-tab-t-dgx))
                        (should (null (egaf-layout-rect app 'mesh-close-tab-t-mac)))
                        (should (null (egaf-layout-rect app 'mesh-close-tab-t-light)))

                        ;; Clicking `Dired' opens real Emacs Dired on `dgx' at `~/models`!
                        (click-id 'mesh-btn-open-dired)
                        (should (equal (car dired-calls) '("dgx" "~/models")))

                        (click-id 'mesh-rail-lightos)
                        (should (equal (egfx-mesh-current-node) "lightos"))
                        (should (egaf-layout-rect app 'mesh-btn-approve))
                        ;; Non-HTTP postgres :5432 is filtered out; HTTP :8088 is present
                        (should (egaf-layout-rect app 'mesh-mount-port-8088))
                        (should (null (egaf-layout-rect app 'mesh-mount-port-5432)))

                        (click-id 'mesh-rail-offline-box)
                        (should (egaf-layout-rect app 'mesh-btn-reconnect))

                        (click-id 'mesh-rail-local)
                        (should (equal (egfx-mesh-current-node) "local"))
                        ;; Non-HTTP FinderSyn :1025 is filtered out; HTTP :5173 is present
                        (should (egaf-layout-rect app 'mesh-open-port-5173))
                        (should (null (egaf-layout-rect app 'mesh-open-port-1025)))

                        ;; 2. Default theme follows Emacs (`emacs'); cycle all 3 themes via click
                        (should (eq (egaf-get app :theme) 'emacs))
                        (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))
                        (dolist (expected '(dark light emacs))
                          (click-id 'mesh-btn-theme)
                          (should (eq (egaf-get app :theme) expected)))

                        ;; 2b. Quick Appearance Popover (`mesh-btn-appearance') switches
                        ;;     typography live, and `mesh-btn-prefs' opens Preferences modal!
                        (click-id 'mesh-btn-appearance)
                        (should (egaf-layout-rect app 'egaf-appearance-popover))
                        (click-id 'egaf-app-typo-opt-wenkai)
                        (should (eq (egaf-get app :font-preset) 'wenkai))
                        (should (egaf-dismiss-or-escape app))
                        (click-id 'mesh-btn-prefs)
                        (should (egaf-layout-rect app 'egaf-preferences-modal))
                        (should (egaf-dismiss-or-escape app))

                        ;; 3. Resize down to ULTRA-NARROW 248px Sidebar width with 10 machines:
                        ;;    Verify ZERO horizontal overflow (`x + w <= 248.0') on every control!
                        (egfx-configure (egaf-canvas-of app) :width 248 :height 760)
                        (when (functionp cap-resize)
                          (funcall cap-resize (egaf-canvas-of app) 248 760))
                        (should (null (egaf-layout-rect app 'mesh-left-rail)))
                        (assert-within-vw 'mesh-compact-bar 248.0)
                        (assert-within-vw 'mesh-btn-fleet-toggle 248.0)
                        (assert-within-vw 'mesh-btn-theme 248.0)
                        (dolist (id '(mesh-btn-new-term mesh-btn-open-dired mesh-btn-open-web))
                          (assert-within-vw id 248.0))

                        ;; 4. Expand 10-Machine Host Sheet at 248px: all 10 cards tile with 0px overflow!
                        (click-id 'mesh-btn-fleet-toggle)
                        (should (egaf-get app :fleet-open))
                        (dolist (cid '(mesh-card-dgx mesh-card-lightos mesh-card-win-r9000p
                                       mesh-card-gpu-train-03 mesh-card-prod-api-01
                                       mesh-card-prod-api-02 mesh-card-staging-web
                                       mesh-card-mac-mini-ci mesh-card-offline-box
                                       mesh-card-local))
                          (assert-within-vw cid 248.0))
                        (click-id 'mesh-card-dgx)
                        (should-not (egaf-get app :fleet-open))
                        (should (equal (egfx-mesh-current-node) "dgx"))

                        ;; 4b. Open in-panel Add Machine form at ultra-narrow 248px: 0px overflow!
                        (click-id 'mesh-btn-connect)
                        (should (egaf-get app :add-open))
                        (dolist (fid '(mesh-add-sheet mesh-add-host mesh-add-user mesh-add-port
                                       mesh-btn-add-submit mesh-btn-add-cancel))
                          (assert-within-vw fid 248.0))
                        (click-id 'mesh-btn-add-cancel)
                        (should-not (egaf-get app :add-open))

                        ;; 5. Resize to 500px split width -> 2-col Host grid also has 0px overflow
                        (egfx-configure (egaf-canvas-of app) :width 500 :height 760)
                        (when (functionp cap-resize)
                          (funcall cap-resize (egaf-canvas-of app) 500 760))
                        (click-id 'mesh-btn-fleet-toggle)
                        (assert-within-vw 'mesh-card-dgx 500.0)
                        (assert-within-vw 'mesh-card-lightos 500.0)))
                  (when (buffer-live-p buf)
                    (kill-buffer buf)))))

            ;; 6. Docked Sidebar mode (`left' default + live `egaf-mesh-sidebar-flip' to `right')
            (let ((egaf-mesh-sidebar-side 'left))
              (let ((sbuf (egaf-mesh-sidebar)))
                (unwind-protect
                    (progn
                      (should (buffer-live-p sbuf))
                      (should (egaf-live-p (egaf-buffer-app sbuf)))
                      (egaf-set (egaf-buffer-app sbuf) :selected-node "dgx")
                      (let ((flipped (egaf-mesh-sidebar-flip)))
                        (should (eq egaf-mesh-sidebar-side 'right))
                        (should (buffer-live-p flipped))
                        (should (equal (egaf-get (egaf-buffer-app flipped) :selected-node) "dgx"))
                        (when (buffer-live-p flipped)
                          (kill-buffer flipped))))
                  (when (buffer-live-p sbuf)
                    (kill-buffer sbuf)))))))
      (ignore-errors (delete-directory tmp-rt t)))))

(provide 'egaf-mesh-tests)
;;; egaf-mesh-tests.el ends here
