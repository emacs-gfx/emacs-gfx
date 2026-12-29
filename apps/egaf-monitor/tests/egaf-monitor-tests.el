;;; egaf-monitor-tests.el --- Acceptance tests for egaf-monitor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-monitor)

(ert-deftest egaf-monitor-test-snapshot-collector ()
  (let* ((snap (egaf-monitor-collect-snapshot))
         (procs (plist-get snap :processes)))
    (should (> (plist-get snap :ncpu) 0))
    (should (> (plist-get snap :mem-total) 0.0))
    (should (= (length (plist-get snap :cpu-history)) 60))
    (should (> (length procs) 0))
    (should (listp (plist-get snap :volumes)))
    (should (listp (plist-get snap :interfaces)))
    (should (> (plist-get snap :heap-bytes) 0.0))))

(ert-deftest egaf-monitor-test-tabs-hierarchy-scrub-sort-wheel-inspector-and-responsive ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-hover nil)
        (cap-drag nil)
        (cap-wheel nil)
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (setq cap-down (plist-get args :on-pointer-down)
                         cap-up (plist-get args :on-pointer-up)
                         cap-click (plist-get args :on-click)
                         cap-hover (plist-get args :on-hover)
                         cap-drag (plist-get args :on-drag)
                         cap-wheel (plist-get args :on-wheel)
                         cap-resize (plist-get args :on-resize))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-monitor))
               (app (egaf-buffer-app buf)))
          (unwind-protect
              (progn
                (should (buffer-live-p buf))
                (should (egaf-live-p app))
                (egaf-set app :paused t)
                (let* ((snap (copy-sequence (egaf-get app :snapshot)))
                       (procs (plist-get snap :processes)))
                  (when (< (length procs) 25)
                    (setq snap
                          (plist-put snap :processes
                                     (cl-loop for i from 1 to 30
                                              collect (list :pid (+ 1000 i)
                                                            :ppid (if (= i 1) 0 1001)
                                                            :name (if (= i 1) "Emacs" (format "worker-%02d" i))
                                                            :user "runner"
                                                            :cpu (* 1.5 i)
                                                            :mem-pct (* 0.4 i)
                                                            :rss-kb (* 4096 i)
                                                            :state "S"
                                                            :etime "00:10"
                                                            :cmd (format "worker-%02d --serve" i)))))
                    (egaf-set app :snapshot snap)))

                ;; 1. Verify all 3 appearances (`dark', `light', `emacs') via REAL mouse clicks
                ;;    on `mon-btn-theme', and switch all 5 tabs + scope tabs via REAL mouse clicks,
                ;;    asserting 0.0px toolbar/tab-bar layout shift across every tab click!
                (cl-flet ((click-id (id)
                            (let ((r (egaf-layout-rect app id)))
                              (should r)
                              (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                    (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                                (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
                                (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
                                (funcall cap-click (list :type 'click :button 'left :x cx :y cy))))))
                  (should (eq (egaf-get app :theme) 'emacs))
                  (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))
                  (dolist (expected '(dark light emacs))
                    (click-id 'mon-btn-theme)
                    (should (eq (egaf-get app :theme) expected))
                    (should (eq (egaf-style-get (egaf-style app) :palette) expected)))
                  (click-id 'mon-btn-appearance)
                  (should (egaf-layout-rect app 'egaf-appearance-popover))
                  (click-id 'egaf-app-typo-opt-wenkai)
                  (should (eq (egaf-get app :font-preset) 'wenkai))
                  (should (egaf-dismiss-or-escape app))
                  (click-id 'mon-btn-prefs)
                  (should (egaf-layout-rect app 'egaf-preferences-modal))
                  (should (egaf-dismiss-or-escape app))
                  (click-id 'mon-btn-info)
                  (should (eq (egaf-get app :inspector-open) t))
                  (click-id 'mon-btn-info)
                  (should (null (egaf-get app :inspector-open)))
                  (let ((base-rects
                         (mapcar (lambda (id) (egaf-layout-rect app id))
                                 '(mon-toolbar mon-scope-bar
                                   mon-seg-main-cpu mon-seg-main-memory
                                   mon-seg-main-disk mon-seg-main-network
                                   mon-seg-main-emacs))))
                    (should (cl-every #'consp base-rects))
                    (dolist (pair '((mon-seg-main-memory . memory)
                                    (mon-seg-main-disk . disk)
                                    (mon-seg-main-network . network)
                                    (mon-seg-main-emacs . emacs)
                                    (mon-seg-main-cpu . cpu)))
                      (click-id (car pair))
                      (should (eq (egaf-get app :tab) (cdr pair)))
                      (should (> (plist-get (egaf-app-stats app) :node-count) 15))
                      (let ((cur-rects
                             (mapcar (lambda (id) (egaf-layout-rect app id))
                                     '(mon-toolbar mon-scope-bar
                                       mon-seg-main-cpu mon-seg-main-memory
                                       mon-seg-main-disk mon-seg-main-network
                                       mon-seg-main-emacs))))
                        (should (equal cur-rects base-rects))))))

                ;; 2. Hover-move across CPU `egaf-ui-chart' -> component-isolated scrub.
                (let ((gr (egaf-layout-rect app 'mon-graph-cpu))
                      (renders-before (plist-get (egaf-app-stats app) :renders)))
                  (should gr)
                  (funcall cap-hover (list :type 'hover-move
                                           :x (+ (nth 0 gr) (* 0.5 (nth 2 gr)))
                                           :y (+ (nth 1 gr) 40.0)))
                  (should (> (plist-get (egaf-app-stats app) :renders) renders-before)))

                ;; 3. Toggle Process Hierarchy tree view, search filter, sort & wheel scroll!
                (egaf-set app :proc-view 'tree)
                (should (> (plist-get (egaf-app-stats app) :node-count) 20))
                (egaf-set app :proc-view 'all)

                (egaf-focus app 'mon-search)
                (egaf-editable-type app 'mon-search "Emacs")
                (should (equal (egaf-get app :query) "Emacs"))
                (should (egaf-dispatch-key app "C-a"))
                (should (egaf-dispatch-key app "C-k"))
                (should (equal (egaf-get app :query) ""))

                ;; Click `Memory' column header -> `egaf-ui-data-table' sorts internally.
                (let ((mr (egaf-layout-rect app 'mon-sort-mem)))
                  (should mr)
                  (let ((cx (+ (nth 0 mr) 10.0)) (cy (+ (nth 1 mr) 8.0)))
                    (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
                    (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
                    (funcall cap-click (list :type 'click :button 'left :x cx :y cy))))
                (should (member "▼" (plist-get (egaf-app-stats app) :texts)))

                ;; Wheel scroll virtualized process table.
                (let ((tr (egaf-layout-rect app 'mon-proc-table)))
                  (should tr)
                  (dotimes (_ 4)
                    (funcall cap-wheel (list :type 'wheel
                                             :x (+ (nth 0 tr) 40.0)
                                             :y (+ (nth 1 tr) 48.0)
                                             :dy -240.0))))
                (should (> (cdr (egaf-scroll-offset app 'mon-proc-vlist)) 100.0))

                ;; 4. Open collapsible Inspector drawer & drag split divider!
                (egaf-set app :inspector-open t)
                (let ((sr (egaf-layout-rect app 'mon-procs-split)))
                  (should sr)
                  (let ((hx (+ (nth 0 sr) (* 0.74 (nth 2 sr))))
                        (hy (+ (nth 1 sr) 80.0)))
                    (funcall cap-drag (list :type 'drag-start :x hx :y hy))
                    (funcall cap-drag (list :type 'drag-move :x (- hx 80.0) :y hy))
                    (funcall cap-drag (list :type 'drag-end :x (- hx 80.0) :y hy))))
                (egaf-set app :inspector-open nil)

                ;; 5. Right-click process row -> `egaf-ui-popup-menu'; `egaf-ui-confirm' + `ESC`.
                (let ((tr (egaf-layout-rect app 'mon-proc-table)))
                  (funcall cap-down (list :type 'pointer-down :button 'right
                                          :x (+ (nth 0 tr) 40.0)
                                          :y (+ (nth 1 tr) 42.0)))
                  (funcall cap-up (list :type 'pointer-up :button 'right
                                        :x (+ (nth 0 tr) 40.0)
                                        :y (+ (nth 1 tr) 42.0))))
                (should (> (plist-get (egaf-app-stats app) :portal-count) 0))
                (should (egaf-dismiss-or-escape app))

                (egaf-ui-confirm app :title "Quit sample-worker?" :danger t)
                (should (eq (plist-get (egaf-app-stats app) :focus-trap) t))
                (should (egaf-dismiss-or-escape app))
                (should-not (plist-get (egaf-app-stats app) :focus-trap))

                ;; 6. Narrow 500px split-window resize: toolbar wraps to 2 rows (zero overlap),
                ;;    optional columns (`PPID', `User', `State') hide, and CPU chart spans full width!
                (egfx-configure (egaf-canvas-of app) :width 500 :height 795)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 500 795))
                (let ((r-tabs (egaf-layout-rect app 'mon-seg-main-cpu))
                      (r-info (egaf-layout-rect app 'mon-btn-info))
                      (r-chart (egaf-layout-rect app 'mon-graph-cpu))
                      (r-name (egaf-layout-rect app 'mon-sort-name))
                      (r-cpu (egaf-layout-rect app 'mon-sort-cpu)))
                  (should r-tabs)
                  (should r-info)
                  (should (>= (nth 1 r-info) (+ (nth 1 r-tabs) (nth 3 r-tabs))))
                  (should-not (egaf-layout-rect app 'mon-sort-user))
                  (should-not (egaf-layout-rect app 'mon-sort-ppid))
                  (should (>= (nth 2 r-name) 120.0))
                  (should (<= (+ (nth 0 r-name) (nth 2 r-name)) (+ (nth 0 r-cpu) 0.5)))
                  (should (>= (nth 2 r-chart) 480.0)))

                ;; 7. Emacs tab sub-views (`buffers', `timers', `eprocs') + `j` keymap.
                (egaf-set app :tab 'emacs)
                (dolist (sub '(buffers timers eprocs buffers))
                  (egaf-set app :emacs-sub sub)
                  (should (> (plist-get (egaf-app-stats app) :node-count) 15)))
                (egaf-focus app 'mon-tbl-emacs)
                (should (egaf-dispatch-key app "j"))
                (should (egaf-monitor-refresh buf)))
            (when (and app (egaf-live-p app)) (egaf-unmount app))
            (when (buffer-live-p buf) (kill-buffer buf))))))))

(ert-deftest egaf-monitor-test-sidebar-toggle-and-cleanup ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let ((sbuf (egaf-monitor-sidebar)))
        (unwind-protect
            (progn
              (should (buffer-live-p sbuf))
              (should (egaf-live-p (egaf-buffer-app sbuf)))
              (should (null (egaf-monitor-sidebar)))
              (should-not (buffer-live-p sbuf)))
          (when (buffer-live-p sbuf)
            (when-let* ((a (egaf-buffer-app sbuf)))
              (egaf-unmount a))
            (kill-buffer sbuf)))))))

(ert-deftest egaf-monitor-test-headless-elisp-api-report-and-bookmarks ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (rep-buf nil))
    (save-window-excursion
      (unwind-protect
          (progn
            ;; 1. Query and control `egaf-monitor' headlessly without opening GUI!
            (let ((sum (egaf-app-query 'egaf-monitor :summary)))
              (should (egaf-headless-p (egaf-app-find 'egaf-monitor)))
              (should (eq (plist-get sum :tab) 'cpu))
              (should (> (plist-get sum :proc-count) 0)))
            (egaf-app-call 'egaf-monitor :tab 'memory)
            (egaf-app-call 'egaf-monitor :filter "Emacs")
            (should (eq (plist-get (egaf-app-query 'egaf-monitor :summary) :tab) 'memory))
            (let* ((app0 (egaf-app-find 'egaf-monitor))
                   (snap0 (copy-sequence (egaf-get app0 :snapshot))))
              (when (< (length (plist-get snap0 :processes)) 3)
                (egaf-set app0 :snapshot
                          (plist-put snap0 :processes
                                     (list (list :pid 1001 :ppid 0 :name "Emacs" :user "runner"
                                                 :cpu 12.0 :mem-pct 4.0 :rss-kb 65536 :state "R" :etime "01:00" :cmd "emacs")
                                           (list :pid 1002 :ppid 1001 :name "worker-a" :user "runner"
                                                 :cpu 5.0 :mem-pct 2.0 :rss-kb 32768 :state "S" :etime "00:30" :cmd "worker-a")
                                           (list :pid 1003 :ppid 1001 :name "worker-b" :user "runner"
                                                 :cpu 2.0 :mem-pct 1.0 :rss-kb 16384 :state "S" :etime "00:20" :cmd "worker-b"))))))
            (should (= (length (egaf-app-query 'egaf-monitor :top-processes 3)) 3))
            ;; 2. Export telemetry report into `*Monitor Report*' Emacs buffer!
            (setq rep-buf (egaf-monitor-export-report))
            (should (buffer-live-p rep-buf))
            (with-current-buffer rep-buf
              (should (string-search "EGAF Activity Monitor Snapshot" (buffer-string))))
            ;; 3. Promote headless instance to GUI + test Emacs bookmark roundtrip!
            (let* ((buf (egaf-monitor))
                   (app (egaf-buffer-app buf)))
              (should-not (egaf-headless-p app))
              (should (eq (egaf-get app :tab) 'memory))
              (let ((rec (with-current-buffer buf
                           (funcall bookmark-make-record-function))))
                (egaf-app-call app :tab 'cpu)
                (egaf-app-call app :filter "")
                (egaf-bookmark-jump-handler rec)
                (should (eq (egaf-get app :tab) 'memory))
                (should (equal (egaf-get app :query) "Emacs"))))
            (should (commandp 'egaf-monitor-dispatch)))
        (when-let* ((a (egaf-app-find 'egaf-monitor)))
          (let ((b (egaf-app-buffer a)))
            (egaf-unmount a)
            (when (buffer-live-p b) (kill-buffer b))))
        (when (buffer-live-p rep-buf) (kill-buffer rep-buf))))))

(ert-deftest egaf-monitor-test-text-dom-proced-and-ibuffer ()
  "Verify `proced'-style process signaling and `ibuffer'-style buffer killing
via Text-DOM line deletion on `egaf-monitor'."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (egaf-dom-sync-delay 0.0)
        (egaf-monitor-confirm-destructive nil)
        (signaled nil)
        (victim-buf (get-buffer-create "*egaf-mon-victim*")))
    (let ((egaf-monitor-signal-fn
           (lambda (pid sig) (push (cons pid sig) signaled))))
      (save-window-excursion
        (let* ((buf (egaf-monitor))
               (app (egaf-buffer-app buf)))
          (unwind-protect
              (progn
                ;; Inject deterministic mock processes (one killable worker, one protected Emacs PID)
                (let ((snap (copy-sequence (egaf-get app :snapshot))))
                  (plist-put snap :processes
                             (list (list :pid 424242 :ppid 1 :name "runaway-worker"
                                         :cpu 88.5 :mem-mb 120.0 :mem-pct 1.5
                                         :state-label "Running" :user "tester"
                                         :command "/usr/bin/runaway-worker")
                                   (list :pid (emacs-pid) :ppid 1 :name "Emacs"
                                         :is-emacs t :cpu 4.0 :mem-mb 300.0 :mem-pct 3.2
                                         :state-label "Running" :user "tester"
                                         :command "Emacs")))
                  (egaf-set app :snapshot snap))
                (egaf-dom-ensure-synced app)
                ;; 1. Delete BOTH `runaway-worker' and protected `Emacs' in Text-DOM:
                ;;    only `424242' receives SIGTERM; Emacs's own PID is protected!
                (egaf-dom-apply-edit
                 app
                 (lambda ()
                   (flush-lines "runaway-worker\\|Emacs"))
                 'processes)
                (should (equal signaled '((424242 . SIGTERM))))
                ;; 2. Switch to `Emacs -> Buffers', refresh snapshot, and delete `*egaf-mon-victim*' row!
                (egaf-set app :tab 'emacs)
                (egaf-set app :emacs-sub 'buffers)
                (egaf-monitor-refresh buf)
                (egaf-dom-ensure-synced app)
                (should (buffer-live-p victim-buf))
                (egaf-dom-apply-edit
                 app
                 (lambda ()
                   (flush-lines "\\*egaf-mon-victim\\*"))
                 'buffers)
                (should-not (buffer-live-p victim-buf)))
            (when (and app (egaf-live-p app)) (egaf-unmount app))
            (when (buffer-live-p buf) (kill-buffer buf))
            (when (buffer-live-p victim-buf) (kill-buffer victim-buf))))))))

(ert-deftest egaf-monitor-test-windows-telemetry-parser ()
  (let ((win-sample
         (format
          (concat "===OS:Windows_NT===\r\n16\r\n18.75\r\n"
                  "===VM===\r\n33554432|20971520\r\n"
                  "===DF===\r\nC:|512000000000|300000000000\r\n"
                  "===NET===\r\nEthernet|2097152|1500|1048576|900\r\n"
                  "===PS===\r\n%d|12.40|157286400|emacs\r\n4096|3.20|67108864|node\r\n")
          (emacs-pid))))
    (cl-letf (((symbol-function 'call-process)
               (lambda (_prog &optional _in dest &rest _args)
                 (when (eq dest t)
                   (insert win-sample))
                 0)))
      (let ((snap (egaf-monitor-collect-snapshot)))
        (should (= (plist-get snap :ncpu) 16))
        (should (< (abs (- (plist-get snap :cpu-pct) 18.75)) 0.01))
        (should (> (plist-get snap :mem-total) 30000000000.0))
        (should (equal (plist-get (car (plist-get snap :volumes)) :device) "C:"))
        (should (equal (plist-get (car (plist-get snap :interfaces)) :name) "Ethernet"))
        (should (= (length (plist-get snap :processes)) 2))
        (should (< (abs (- (plist-get snap :emacs-rss-mb) 150.0)) 0.1))))))

(provide 'egaf-monitor-tests)
;;; egaf-monitor-tests.el ends here
