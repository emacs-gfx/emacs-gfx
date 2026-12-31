;;; egaf-monitor-ui.el --- Declarative responsive UI for Activity Monitor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Responsive desktop Activity Monitor interface built declaratively on EGAF.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'find-func)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-monitor-probe)

(declare-function egaf-monitor-refresh "egaf-monitor" (&optional buffer))
(declare-function egaf-monitor--switch-host "egaf-monitor" (app node))
(declare-function egfx-mesh-live-nodes "egfx-mesh" ())

(defvar egaf-monitor-signal-fn #'signal-process
  "Process signaling function `(PID SIGNAL)' used by `egaf-monitor' write-back.")

(defvar egaf-monitor-confirm-destructive t
  "When non-nil, prompt before signaling processes from Text-DOM edits.")

(defvar egaf-monitor--pid-index-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping `:processes' list identity to `PID -> PROC' hash table.")

(defvar egaf-monitor--cached-login-name nil
  "Cached `(user-login-name)' for `egaf-monitor--mine-proc-p'.")

(defun egaf-monitor--find-proc (pid procs)
  "Look up process PID in PROCS in O(1) via weak list-identity hash index."
  (when (and pid procs)
    (let ((ht (or (gethash procs egaf-monitor--pid-index-cache)
                  (let ((fresh (make-hash-table :test #'eql :size (length procs))))
                    (dolist (p procs)
                      (when-let* ((id (plist-get p :pid)))
                        (puthash id p fresh)))
                    (puthash procs fresh egaf-monitor--pid-index-cache)))))
      (gethash pid ht))))

(defun egaf-monitor--mine-proc-p (proc)
  "Return non-nil when PROC belongs to the current OS user."
  (equal (plist-get proc :user)
         (or egaf-monitor--cached-login-name
             (setq egaf-monitor--cached-login-name (user-login-name)))))

(defun egaf-monitor--signal-pid (app pid sig)
  "Send SIG to PID on APP's target host (local `signal-process' or remote Mesh)."
  (let ((rnode (egaf-app-node app)))
    (if (and (stringp rnode) (not (equal rnode "local")))
        (let ((sname (replace-regexp-in-string "\\`SIG" "" (format "%s" sig))))
          (egaf-process-run
           (list "kill" (format "-%s" sname) (number-to-string pid))
           :node rnode :name "egaf-monitor-kill" :timeout 5.0
           :callback
           (lambda (res)
             (when (egaf-live-p app)
               (if (eq (plist-get res :exit-code) 0)
                   (egaf-monitor-refresh (egaf-app-buffer app))
                 (egaf-ui-notify app (string-trim (or (plist-get res :output)
                                                   "Remote kill failed"))
                              :variant 'danger))))))
      (funcall egaf-monitor-signal-fn pid sig))))

(defun egaf-monitor--commit-processes-dom (app diff _rollback)
  "Reconcile `proced'-style deleted process rows in DIFF by sending SIGTERM."
  (let* ((deleted (mapcar (lambda (d) (plist-get d :object))
                          (plist-get diff :deleted)))
         (targets (cl-remove-if
                   (lambda (p)
                     (let ((pid (or (plist-get p :pid) 0)))
                       (or (<= pid 1) (plist-get p :is-emacs) (= pid (emacs-pid)))))
                   deleted)))
    (cond
     ((null targets)
      (when deleted
        (egaf-ui-notify app "Protected system/Emacs PIDs were skipped" :variant 'warning)))
     ((or noninteractive (not egaf-monitor-confirm-destructive))
      (dolist (p targets)
        (egaf-monitor--signal-pid app (plist-get p :pid) 'SIGTERM))
      (egaf-ui-notify app (format "Sent SIGTERM to %d process(es)" (length targets))
                   :variant 'success))
     (t
      (let ((names (mapconcat (lambda (p)
                                (format "%s (%d)" (plist-get p :name) (plist-get p :pid)))
                              (seq-take targets 4) ", ")))
        (egaf-ui-confirm
         app
         :title (format "Send SIGTERM to %d process(es)?" (length targets))
         :subtitle names
         :confirm-label "Send SIGTERM" :danger t
         :on-confirm
         (lambda ()
           (dolist (p targets)
             (condition-case err
                 (egaf-monitor--signal-pid app (plist-get p :pid) 'SIGTERM)
               (error (egaf-ui-notify app (error-message-string err) :variant 'danger))))
           (egaf-monitor-refresh (egaf-app-buffer app))
           (egaf-ui-notify app (format "Sent SIGTERM to %d process(es)" (length targets))
                        :variant 'success))))))))

(defun egaf-monitor--commit-buffers-dom (app diff _rollback)
  "Reconcile `ibuffer'-style deleted buffer rows in DIFF by killing buffers."
  (let ((killed 0)
        (own-buf (egaf-app-buffer app)))
    (dolist (d (plist-get diff :deleted))
      (let* ((item (plist-get d :object))
             (b (or (plist-get item :buf)
                    (and (stringp (plist-get item :name))
                         (get-buffer (plist-get item :name))))))
        (when (and (buffer-live-p b) (not (eq b own-buf)))
          (when (kill-buffer b)
            (setq killed (1+ killed))))))
    (when (> killed 0)
      (egaf-monitor-refresh own-buf)
      (egaf-ui-notify app (format "Killed %d buffer(s)" killed) :variant 'success))))

(defun egaf-monitor--prompt-quit-process (app proc)
  "Open confirmation modal to send SIGTERM or SIGKILL to PROC."
  (when proc
    (let* ((pid (plist-get proc :pid))
           (nm (plist-get proc :name))
           (send (lambda (sig)
                   (condition-case err
                       (progn (egaf-monitor--signal-pid app pid sig)
                              (egaf-ui-notify app (format "Sent %s to %s (%d)" sig nm pid)))
                     (error (egaf-ui-notify app (error-message-string err) :variant 'danger))))))
      (egaf-ui-confirm
       app :title (format "Quit \"%s\"?" nm)
       :subtitle (format "PID %d (%s) · %.1f MB" pid (plist-get proc :user)
                         (or (plist-get proc :mem-mb) 0.0))
       :confirm-label "Quit (SIGTERM)" :danger t
       :extra-buttons (list (list "Force Quit" (lambda () (funcall send 'SIGKILL))))
       :on-confirm (lambda () (funcall send 'SIGTERM))))))

(defun egaf-monitor--open-process-menu (app ev proc)
  "Open right-click context menu for PROC at pointer event EV."
  (let* ((pid (or (plist-get proc :pid) 0))
         (nm (or (plist-get proc :name) ""))
         (prot (or (<= pid 1) (plist-get proc :is-emacs)))
         (copy (lambda (s msg) (kill-new s) (egaf-ui-notify app msg :variant 'success))))
    (egaf-ui-popup-menu
     app ev
     `((,(format "Inspect %s (%d)" nm pid)
        ,(lambda (_e) (egaf-batch (egaf-set app :selected-pid pid)
                                  (egaf-set app :inspector-open t)))
        :icon info :shortcut "i")
       (,(format "Copy PID (%d)" pid)
        ,(lambda (_e) (funcall copy (number-to-string pid) (format "Copied PID %d" pid)))
        :icon check)
       ("Copy Executable Path"
        ,(lambda (_e) (funcall copy (or (plist-get proc :command) "") "Copied path"))
        :icon folder)
       separator
       (,(if prot "Protected Process" "Quit Process…")
        ,(lambda (_e) (unless prot (egaf-monitor--prompt-quit-process app proc)))
        :icon close :danger ,(not prot))))))

(defun egaf-monitor--open-node-menu (app ev)
  "Open 1-click host picker popup menu on APP at pointer event EV."
  (let* ((cur (or (egaf-app-node app) "local"))
         (hosts (if (fboundp 'egfx-mesh-live-nodes)
                    (egfx-mesh-live-nodes)
                  '("local")))
         (items (mapcar
                 (lambda (h)
                   (let* ((lbl (if (equal h "local") "This Mac" h))
                          (act (equal h cur)))
                     (list (if act (format "%s (Active)" lbl) lbl)
                           (lambda (_e)
                             (egaf-monitor--switch-host app h))
                           :icon (if act 'check 'server))))
                 hosts)))
    (egaf-ui-popup-menu app ev items)))

(defun egaf-monitor--render-toolbar (app snap st vw)
  "Render responsive desktop toolbar (1-row >= 920px, 2-row compact < 920px)."
  (let* ((tab (egaf-get app :tab 'cpu))
         (paused (egaf-get app :paused nil))
         (node (or (egaf-app-node app) (egaf-get app :target-node "local")))
         (live-nodes (and (fboundp 'egfx-mesh-live-nodes)
                          (egfx-mesh-live-nodes)))
         (show-node-p (or (not (equal node "local"))
                          (> (length live-nodes) 1)))
         (sel-proc (egaf-monitor--find-proc
                    (egaf-get app :selected-pid nil)
                    (plist-get snap :processes)))
         (can-quit (and (memq tab '(cpu memory)) sel-proc
                        (> (plist-get sel-proc :pid) 1)
                        (not (plist-get sel-proc :is-emacs)))))
    (egaf-ui-toolbar
     :id 'mon-toolbar :height 44.0 :breakpoint 920.0
     :left
     (append
      (when show-node-p
        (list (egaf-ui-button
               (if (equal node "local") "This Mac ▾" (format "%s ▾" node))
               :key 'mon-node-badge :id 'mon-btn-node
               :variant (if (equal node "local") 'ghost 'secondary)
               :size 'xs :dot t
               :dot-color (egaf-style-get st (if (equal node "local") :success :accent))
               :tooltip "Switch monitored machine across local & Mesh hosts"
               :on-click (lambda (ev) (egaf-monitor--open-node-menu app ev)))))
      (list (egaf-ui-button "Inspector" :key 'btn-info :id 'mon-btn-info
                        :variant 'ghost :size 'xs :icon 'info
                        :active (egaf-get app :inspector-open nil)
                        :tooltip "Toggle process inspector (i)"
                        :on-click (lambda (_e) (egaf-update app :inspector-open #'not)))
           (egaf-ui-button "Quit" :key 'btn-quit :id 'mon-btn-quit
                        :variant (if can-quit 'danger 'ghost) :size 'xs :icon 'close
                        :disabled (not can-quit) :tooltip "Quit selected process"
                        :on-click (lambda (_e)
                                    (when can-quit
                                      (egaf-monitor--prompt-quit-process app sel-proc))))))
     :center
     (egaf-ui-segmented '((cpu "CPU") (memory "Memory") (disk "Disk")
                       (network "Network") (emacs "Emacs"))
                     :bind :tab :key 'mon-main-tabs :id 'mon-seg-main
                     :item-width 78.0 :height 28.0)
     :right
     (list (egaf-ui-button (if paused "Paused" "Live") :key 'btn-pause :id 'mon-btn-pause
                        :variant 'ghost :size 'xs :active paused :dot t
                        :dot-color (egaf-style-get st (if paused :warning :success))
                        :tooltip "Pause or resume sampling (SPC)"
                        :on-click (lambda (_e) (egaf-update app :paused #'not)))
           (egaf-ui-appearance-button
            :app app :key 'btn-appearance :id 'mon-btn-appearance
            :compact (< vw 1120.0) :size 'xs :radius 6.0 :style st
            :on-open-settings (lambda ()
                                (egaf-ui-preferences-open
                                 app :title "监控器偏好设置")))
           (let ((th (egaf-get app :theme 'emacs))
                 (compact-th (< vw 1060.0)))
             (if compact-th
                 (egaf-ui-icon-button
                  (egaf-theme-icon th st)
                  :key 'btn-theme :id 'mon-btn-theme :size 26.0 :variant 'ghost
                  :tooltip "切换原生 / 深色 / 浅色主题 (t)"
                  :on-click (lambda (_e) (egaf-cycle-palette app)))
               (egaf-ui-button (egaf-theme-label th)
                               :key 'btn-theme :id 'mon-btn-theme
                               :icon (egaf-theme-icon th st)
                               :variant 'ghost :size 'xs
                               :tooltip "切换原生 / 深色 / 浅色主题 (t)"
                               :on-click (lambda (_e) (egaf-cycle-palette app)))))
           (egaf-ui-icon-button
            'settings :key 'btn-prefs :id 'mon-btn-prefs :size 26.0 :variant 'ghost
            :tooltip "偏好设置 (,)"
            :on-click (lambda (_e)
                        (egaf-ui-preferences-open
                         app :title "监控器偏好设置")))
           (egaf-ui-search-bar :bind :query :key 'mon-search-bar :input-id 'mon-search
                            :width (cond ((< vw 560.0) 116.0)
                                         ((< vw 1120.0) 132.0)
                                         (t 144.0))
                            :height 27.0
                            :placeholder "Filter" :tooltip "Filter rows (/)"
                            :on-change (lambda (_t)
                                         (egaf-scroll-to app 'mon-proc-vlist 0.0)))))))

(defun egaf-monitor--render-scope-bar (app snap st vw)
  "Render 32px contextual scope and live summary bar."
  (let ((tab (egaf-get app :tab 'cpu))
        (muted (egaf-style-get st :text-muted))
        (sec (egaf-style-get st :text-secondary)))
    (egaf-ui-scope-bar
     :id 'mon-scope-bar :height 32.0
     :left
     (pcase tab
       ((or 'cpu 'memory)
        (egaf-ui-segmented
         (if (< vw 520.0)
             '((all "All") (mine "Mine") (tree "Tree"))
           '((all "All Processes") (mine "My Processes") (tree "Hierarchy")))
         :bind :proc-view :key 'pview :height 24.0
         :on-change (lambda (_v) (egaf-scroll-to app 'mon-proc-vlist 0.0))))
       ('disk
        (egaf-text (format "Mounted Filesystems (%d)" (length (plist-get snap :volumes)))
                   :size 11.5 :weight 'medium :color sec))
       ('network
        (egaf-text (format "Network Interfaces (%d)" (length (plist-get snap :interfaces)))
                   :size 11.5 :weight 'medium :color sec))
       (_
        (egaf-ui-segmented
         `((buffers "Buffers" ,(cl-count-if-not (lambda (b) (plist-get b :hidden))
                                                (plist-get snap :buffers)))
           (timers "Timers" ,(or (plist-get snap :timer-count) 0))
           (eprocs ,(if (< vw 520.0) "Procs" "Subprocesses")
                   ,(or (plist-get snap :eproc-count) 0)))
         :bind :emacs-sub :key 'emsub :height 24.0
         :on-change (lambda (_v) (egaf-set app :emacs-sel 0)))))
     :right
     (pcase tab
       ('emacs
        (list (when (>= vw 520.0)
                (egaf-text (format "Heap %s · %d GCs"
                                   (egaf-monitor--format-bytes (plist-get snap :heap-bytes))
                                   (or (plist-get snap :gcs-done) 0))
                           :size 11.5 :font "tabular" :color muted :ellipsis nil))
              (egaf-ui-button "Collect GC" :key 'btn-gc :id 'mon-btn-gc :size 'xs
                           :on-click (lambda (_e)
                                       (let ((t0 (float-time)))
                                         (garbage-collect)
                                         (egaf-monitor-refresh (egaf-app-buffer app))
                                         (egaf-ui-notify app (format "GC in %.1f ms"
                                                                  (* 1000.0 (- (float-time) t0)))
                                                      :variant 'success))))))
       ('network
        (egaf-text (format "In %s  Out %s" (or (plist-get snap :rx-rate-str) "0 B/s")
                           (or (plist-get snap :tx-rate-str) "0 B/s"))
                   :size 11.5 :font "tabular" :color muted :ellipsis nil))
       (_
        (egaf-text (format "%d procs · %d active"
                           (or (plist-get snap :process-count) 0)
                           (or (plist-get snap :running-count) 0))
                   :size 11.5 :font "tabular" :color muted :ellipsis nil))))))

(defun egaf-monitor--dock (key left-pairs chart-args right-spec st vw)
  "Render responsive bottom telemetry dock (3-col, 2-col, or 1-col by VW)."
  (let ((bd (list 1.0 (egaf-style-get st :border)))
        (h (if (< vw 560.0) 132.0 148.0)))
    (egaf-grid
     :key key :gap 0.0 :width 'fill :height h
     :cols (cond ((< vw 560.0) '((:fr 1)))
                 ((< vw 820.0) '(206 (:fr 1)))
                 (t            '(232 (:fr 1) 248)))
     :bg (egaf-style-get st :surface) :border-top bd
     (when (>= vw 560.0)
       (egaf-box :height 'fill :padding '(10 13) :border-right bd
         (egaf-ui-kv-list left-pairs :row-height 24.0 :font-size 11.5)))
     (apply #'egaf-ui-chart :height h chart-args)
     (when (>= vw 820.0)
       (egaf-box :height 'fill :padding '(10 14) :border-left bd
         (if (egaf-node-p right-spec)
             right-spec
           (egaf-ui-kv-list right-spec :row-height 24.0 :font-size 11.5)))))))

(defun egaf-monitor--render-inspector (app snap st)
  "Render collapsible process detail inspector sheet."
  (let* ((pid (egaf-get app :selected-pid (emacs-pid)))
         (p (egaf-monitor--find-proc pid (plist-get snap :processes)))
         (prot (or (not p) (<= pid 1) (plist-get p :is-emacs))))
    (egaf-vstack :width 'fill :height 'fill :padding 14.0 :gap 10.0
                 :bg (egaf-style-get st :bg-subtle)
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-text "Inspector" :size 12.0 :weight 'bold
                   :color (egaf-style-get st :text-secondary))
        (egaf-ui-icon-button 'close :size 24.0 :variant 'ghost
                          :on-click (lambda (_e) (egaf-set app :inspector-open nil))))
      (egaf-divider)
      (if (null p)
          (egaf-text "Select a process row to inspect."
                     :size 12.0 :color (egaf-style-get st :text-muted))
        (list
         (egaf-text (plist-get p :name) :size 14.5 :weight 'bold :ellipsis t)
         (egaf-ui-kv-list
          `(("PID / PPID" ,(format "%d / %d" pid (plist-get p :ppid)))
            ("State / User" ,(format "%s (%s)" (plist-get p :state-label) (plist-get p :user)))
            ("% CPU" ,(format "%.1f%%" (plist-get p :cpu)))
            ("Memory" ,(format "%.1f MB (%.1f%%)" (plist-get p :mem-mb) (plist-get p :mem-pct)))))
         (egaf-box :width 'fill :padding '(8 10) :radius 6.0
                   :bg (egaf-style-get st :input-bg)
                   :border (list 1.0 (egaf-style-get st :border))
           (egaf-rich-text :width 'fill :size 11.0 :font (egaf-style-get st :font-mono)
                           :color (egaf-style-get st :text-secondary) (plist-get p :command)))
         (egaf-spacer)
         (egaf-hstack :width 'fill :gap 8.0
           (egaf-ui-button "Copy PID" :size 'xs
                        :on-click (lambda (_e)
                                    (kill-new (number-to-string pid))
                                    (egaf-ui-notify app (format "Copied PID %d" pid) :variant 'success)))
           (egaf-ui-button "Quit…" :size 'xs :variant 'danger :disabled prot
                        :on-click (lambda (_e)
                                    (unless prot
                                      (egaf-monitor--prompt-quit-process app p))))))))))

(defun egaf-monitor--cpu-cell-color (v _r s)
  "Return semantic warning/danger color for process `% CPU' value V."
  (cond ((>= (or v 0.0) 50.0) (egaf-style-get s :danger))
        ((>= (or v 0.0) 15.0) (egaf-style-get s :warning))))

(defun egaf-monitor--fmt-pct-1 (v)
  "Format numeric percentage V with 1 decimal place."
  (format "%.1f%%" (or v 0.0)))

(defun egaf-monitor--fmt-bytes-cell (v _r)
  "Format byte count V for `egaf-ui-data-table' column `:format'."
  (egaf-monitor--format-bytes v))

(defun egaf-monitor--render-process-tab (app snap st vw mem-mode)
  "Render `CPU' or `Memory' tab via `egaf-ui-data-table' and telemetry dock."
  (let* ((view (egaf-get app :proc-view 'all))
         (cpu-col '(:key :cpu :sort-key cpu :title "% CPU" :width 80.0 :align right
                    :header-id mon-sort-cpu :format "%.1f"
                    :color egaf-monitor--cpu-cell-color))
         (mem-col '(:key :mem-mb :sort-key mem :title "Memory" :width 98.0
                    :align right :header-id mon-sort-mem :format "%.1f MB"))
         (cols
          `((:key :name :sort-key name :title "Process Name"
             :width (:minmax 120.0 (:fr 1)) :tree ,(eq view 'tree) :header-id mon-sort-name)
            ,@(if mem-mode
                  `(,mem-col (:key :mem-pct :sort-key mpct :title "% Mem" :width 76.0
                              :hide-below 660 :align right :format "%.1f%%")
                    ,cpu-col)
                `(,cpu-col ,mem-col
                  (:key :state-label :sort-key state :title "State" :width 86.0 :hide-below 660)))
            (:key :pid :sort-key pid :title "PID" :width 72.0 :hide-below 430 :align right)
            (:key :ppid :sort-key ppid :title "PPID" :width 72.0 :hide-below 860
             :align right :header-id mon-sort-ppid)
            (:key :user :sort-key user :title "User" :width 106.0 :hide-below 760
             :header-id mon-sort-user))))
    (egaf-vstack :width 'fill :height 'fill :flex 1.0
      (egaf-ui-data-table
       :key 'proc-dt :id 'mon-proc-table :scroll-id 'mon-proc-vlist
       :dom-collection 'processes :dom-title "OS Processes"
       :dom-editable '(:delete t :insert nil :reorder nil)
       :on-dom-commit (lambda (diff rb)
                        (egaf-monitor--commit-processes-dom app diff rb))
       :flex 1.0 :row-id :pid :tree-parent :ppid :bind :selected-pid
       :filter :query :filter-keys '(:name :user :pid)
       :where (when (eq view 'mine) #'egaf-monitor--mine-proc-p)
       :sort-by (if mem-mode 'mem 'cpu)
       :rows (plist-get snap :processes) :columns cols
       :on-activate (lambda (_r rid _i)
                      (egaf-batch (egaf-set app :selected-pid rid)
                                  (egaf-update app :inspector-open #'not)))
       :on-context-menu (lambda (ev row _rid _i) (egaf-monitor--open-process-menu app ev row)))
      (if mem-mode
          (let* ((mp (or (plist-get snap :mem-pct) 0.0))
                 (pcol (egaf-style-get st (cond ((>= mp 85.0) :danger)
                                                ((>= mp 70.0) :warning) (t :success))))
                 (fb #'egaf-monitor--format-bytes))
            (egaf-monitor--dock
             'dock-proc
             `(("Physical" ,(funcall fb (plist-get snap :mem-total)))
               ("Used" ,(funcall fb (plist-get snap :mem-used)) ,pcol)
               ("Cached" ,(funcall fb (plist-get snap :mem-cached)))
               ("Available" ,(funcall fb (plist-get snap :mem-free)))
               ("Emacs RSS" ,(format "%.1f MB" (or (plist-get snap :emacs-rss-mb) 0.0))))
             `(:key chart-proc :id mon-graph-mem :title "Memory Pressure (60s)"
               :right-label ,(format "%.1f%% (%s)" mp (funcall fb (plist-get snap :mem-used)))
               :y-max 100.0 :format-y egaf-monitor--fmt-pct-1
               :series ((:label "Used" :values ,(plist-get snap :mem-history) :color ,pcol)))
             `(("App Memory" ,(funcall fb (plist-get snap :mem-active)) ,(egaf-style-get st :accent))
               ("Wired" ,(funcall fb (plist-get snap :mem-wired)) ,(egaf-style-get st :warning))
               ("Compressed" ,(funcall fb (plist-get snap :mem-compressed))))
             st vw))
        (let ((cp (or (plist-get snap :cpu-pct) 0.0))
              (cores (seq-take (or (plist-get snap :core-bars) '(8.0 5.0 12.0 4.0)) 6)))
          (egaf-monitor--dock
           'dock-proc
           `(("Total Load" ,(format "%.1f%%" cp) ,(egaf-style-get st :accent))
             ("Idle" ,(format "%.1f%%" (or (plist-get snap :cpu-idle) (- 100.0 cp))))
             ("Load Avg" ,(format "%.2f %.2f %.2f" (or (plist-get snap :load-1) 0.0)
                                  (or (plist-get snap :load-5) 0.0) (or (plist-get snap :load-15) 0.0)))
             ("Processes" ,(format "%d (%d active)" (or (plist-get snap :process-count) 0)
                                   (or (plist-get snap :running-count) 0)))
             ("Emacs CPU" ,(format "%.1f%%" (or (plist-get snap :emacs-cpu-pct) 0.0))))
           `(:key chart-proc :id mon-graph-cpu :title "CPU Load (60s)"
             :right-label ,(format "%.1f%% · Load %.2f" cp (or (plist-get snap :load-1) 0.0))
             :y-max 100.0 :format-y egaf-monitor--fmt-pct-1
             :series ((:label "CPU" :values ,(plist-get snap :cpu-history)
                       :color ,(egaf-style-get st :accent))))
           (egaf-vstack :width 'fill :gap 5.0
             (egaf-text (format "Logical Cores (%d)" (or (plist-get snap :ncpu) (length cores)))
                        :size 11.0 :weight 'bold :color (egaf-style-get st :text-secondary))
             (egaf-grid :cols 2 :gap 6.0 :width 'fill
               (cl-loop for i from 1 for v in cores
                        collect (egaf-ui-progress (/ (min 100.0 (max 0.0 v)) 100.0)
                                               :label (format "C%d" i) :show-pct t :height 5.5))))
           st vw))))))

(defun egaf-monitor--render-disk-tab (app snap st)
  "Render `Disk' tab (`RET' or double-click opens mount point in `dired')."
  (let* ((vols (plist-get snap :volumes))
         (fmt #'egaf-monitor--fmt-bytes-cell)
         (svol (or (cl-find (egaf-get app :disk-sel "/") vols
                            :key (lambda (v) (plist-get v :mount)) :test #'equal)
                   (car vols)))
         (open-mnt
          (lambda (m)
            (when (and (stringp m) (not (string-empty-p m)))
              (let* ((rnode (egaf-app-node app))
                     (target (if (and (stringp rnode) (not (equal rnode "local")))
                                 (format "/mesh:%s:%s" rnode m)
                               m)))
                (when (file-directory-p target)
                  (dired-other-window target)))))))
    (egaf-vstack :width 'fill :height 'fill :flex 1.0
      (egaf-ui-data-table
       :key 'disk-dt :id 'mon-tbl-disk :scroll-id 'sc-disk
       :flex 1.0 :row-id :mount :row-height 30.0 :bind :disk-sel :filter :query :rows vols
       :on-activate (lambda (r _rid _i) (funcall open-mnt (plist-get r :mount)))
       :columns
       `((:key :mount :title "Mount Point" :width (:minmax 120.0 (:fr 1)) :mono t)
         (:key :device :title "Device" :width 164.0 :hide-below 760 :mono t)
         (:key :total-bytes :title "Capacity" :width 106.0 :hide-below 540 :align right :format ,fmt)
         (:key :used-bytes :title "Used" :width 106.0 :align right :format ,fmt)
         (:key :avail-bytes :title "Available" :width 106.0 :hide-below 650 :align right :format ,fmt)
         (:key :pct :title "Usage" :width 148.0
          :render ,(lambda (v _r _sel s)
                     (let ((pct (min 100.0 (max 0.0 (float (or v 0.0))))))
                       (egaf-hstack :width 'fill :height 30.0 :padding '(0 8) :gap 8.0 :align 'center
                         (egaf-ui-progress (/ pct 100.0) :height 6.0
                                        :color (egaf-style-get s (if (>= pct 85.0) :danger :accent)))
                         (egaf-text (format "%3.0f%%" pct) :width 36.0 :size 11.5
                                    :font "tabular" :align 'right :ellipsis nil)))))))
      (egaf-hstack :width 'fill :height 56.0 :padding '(0 14) :gap 10.0
                   :align 'center :justify 'between :overflow 'hidden
                   :bg (egaf-style-get st :surface) :border-top (list 1.0 (egaf-style-get st :border))
        (if svol
            (egaf-text (format "%s · Used %s of %s · %s free" (plist-get svol :mount)
                               (egaf-monitor--format-bytes (plist-get svol :used-bytes))
                               (egaf-monitor--format-bytes (plist-get svol :total-bytes))
                               (egaf-monitor--format-bytes (plist-get svol :avail-bytes)))
                       :flex 1.0 :size 12.0 :font "tabular"
                       :color (egaf-style-get st :text-secondary) :ellipsis t)
          (egaf-spacer))
        (when svol
          (egaf-ui-button "Open in Dired" :id 'mon-open-dired :size 'sm :icon 'folder
                       :on-click (lambda (_e) (funcall open-mnt (plist-get svol :mount)))))))))

(defun egaf-monitor--render-network-tab (app snap st vw)
  "Render `Network' tab via `egaf-ui-data-table' + dual RX/TX `egaf-ui-chart' dock."
  (let* ((ifaces (plist-get snap :interfaces))
         (sif (or (cl-find (egaf-get app :net-sel "en0") ifaces
                           :key (lambda (x) (plist-get x :name)) :test #'equal)
                  (car ifaces))))
    (egaf-vstack :width 'fill :height 'fill :flex 1.0
      (egaf-ui-data-table
       :key 'net-dt :id 'mon-tbl-net :scroll-id 'sc-net
       :flex 1.0 :row-id :name :bind :net-sel :filter :query :rows ifaces
       :columns
       `((:key :name :title "Interface" :width 106.0 :mono t :weight medium)
         (:key :ipv4 :title "IPv4 / Link" :width (:minmax 130.0 (:fr 1)) :hide-below 580 :tabular t
          :format ,(lambda (ip r)
                     (let ((mac (or (plist-get r :mac) "")))
                       (cond ((not (string-empty-p (or ip "")))
                              (if (string-empty-p mac) ip (format "%s (%s)" ip mac)))
                             ((not (string-empty-p mac)) mac)
                             (t "Tunnel / Loopback")))))
         (:key :rx-rate-str :sort-value :rx-rate :title "Received/s" :width 112.0 :align right
          :color ,(lambda (_v _r s) (egaf-style-get s :accent)))
         (:key :tx-rate-str :sort-value :tx-rate :title "Sent/s" :width 112.0 :align right
          :color ,(lambda (_v _r s) (egaf-style-get s :warning)))
         (:key :rx-total-str :title "Total In" :width 106.0 :hide-below 720 :align right)
         (:key :tx-total-str :title "Total Out" :width 106.0 :hide-below 720 :align right)
         (:key :mtu :title "MTU" :width 72.0 :hide-below 840 :align right)))
      (egaf-monitor--dock
       'dock-net
       `(("Received/s" ,(or (plist-get snap :rx-rate-str) "0 B/s") ,(egaf-style-get st :accent))
         ("Sent/s" ,(or (plist-get snap :tx-rate-str) "0 B/s") ,(egaf-style-get st :warning))
         ("Total In" ,(egaf-monitor--format-bytes (plist-get snap :rx-bytes)))
         ("Total Out" ,(egaf-monitor--format-bytes (plist-get snap :tx-bytes)))
         ("Interfaces" ,(number-to-string (length ifaces))))
       `(:key chart-net :id mon-graph-net :title "Network Throughput"
         :right-label ,(format "%s / %s" (or (plist-get snap :rx-rate-str) "0 B/s")
                               (or (plist-get snap :tx-rate-str) "0 B/s"))
         :format-y ,#'egaf-monitor--format-rate
         :series ((:label "In" :values ,(plist-get snap :rx-history)
                   :color ,(egaf-style-get st :accent))
                  (:label "Out" :values ,(plist-get snap :tx-history)
                   :color ,(egaf-style-get st :warning))))
       (when sif
         `(("Interface" ,(plist-get sif :name))
           ("IPv4" ,(if (string-empty-p (plist-get sif :ipv4)) "—" (plist-get sif :ipv4)))
           ("Packets In" ,(format "%.0f" (or (plist-get sif :ipkts) 0)))
           ("Packets Out" ,(format "%.0f" (or (plist-get sif :opkts) 0)))))
       st vw))))

(defun egaf-monitor--render-emacs-tab (app snap st vw)
  "Render `Emacs' tab (`Buffers', `Timers', `Subprocesses') via data table."
  (let* ((sub (egaf-get app :emacs-sub 'buffers))
         (cols (pcase sub
                 ('timers '((:key :label :title "Function / Callback" :width (:minmax 140.0 (:fr 1)) :mono t)
                            (:key :kind :title "Type" :width 84.0 :hide-below 540)
                            (:key :repeat :title "Repeat" :width 90.0 :align right)
                            (:key :next-str :title "Next Fire" :width 104.0 :align right)))
                 ('eprocs '((:key :name :title "Process Name" :width (:minmax 130.0 (:fr 1)) :mono t)
                            (:key :pid-str :title "PID" :width 76.0 :align right)
                            (:key :status :title "Status" :width 88.0)
                            (:key :buffer :title "Buffer" :width 168.0 :hide-below 660 :mono t)
                            (:key :command :title "Command" :width (:fr 1) :hide-below 780 :mono t)))
                 (_       '((:key :name :title "Buffer Name" :width (:minmax 140.0 (:fr 1)) :weight medium)
                            (:key :size-str :title "Size" :width 90.0 :align right)
                            (:key :mode :title "Major Mode" :width 164.0 :hide-below 460 :mono t)
                            (:key :state :title "State" :width 86.0 :hide-below 640)
                            (:key :location :title "File / Location" :width (:fr 1) :hide-below 760 :mono t))))))
    (egaf-vstack :width 'fill :height 'fill :flex 1.0
      (egaf-ui-data-table
       :key (format "em-dt-%s" sub) :id 'mon-tbl-emacs :scroll-id 'sc-emacs
       :dom-collection (pcase sub ('timers 'timers) ('eprocs 'subprocesses) (_ 'buffers))
       :dom-title (pcase sub ('timers "Emacs Timers") ('eprocs "Emacs Subprocesses") (_ "Emacs Buffers"))
       :dom-editable (when (eq sub 'buffers) '(:delete t :insert nil :reorder nil))
       :on-dom-commit (when (eq sub 'buffers)
                        (lambda (diff rb)
                          (egaf-monitor--commit-buffers-dom app diff rb)))
       :flex 1.0 :row-id (if (eq sub 'buffers) :name nil) :bind :emacs-sel :filter :query
       :where (when (eq sub 'buffers) (lambda (b) (not (plist-get b :hidden))))
       :rows (plist-get snap (pcase sub ('timers :timers) ('eprocs :eprocs) (_ :buffers)))
       :columns cols
       :on-activate
       (lambda (it _rid _idx)
         (if (eq sub 'timers)
             (let ((sym (plist-get it :symbol)))
               (if (and sym (fboundp sym))
                   (find-function-other-window sym)
                 (egaf-ui-notify app "Timer callback is an anonymous closure")))
           (when-let* ((b (plist-get it (if (eq sub 'eprocs) :buf-obj :buf))))
             (when (buffer-live-p b) (pop-to-buffer b))))))
      (let ((fb #'egaf-monitor--format-bytes))
        (egaf-monitor--dock
         'dock-emacs
         `(("GNU Emacs" ,emacs-version)
           ("Resident RSS" ,(format "%.1f MB" (or (plist-get snap :emacs-rss-mb) 0.0)))
           ("Lisp Heap" ,(funcall fb (plist-get snap :heap-bytes)) ,(egaf-style-get st :accent))
           ("GC Runs / Avg" ,(format "%d (%.1f ms)" (or (plist-get snap :gcs-done) 0)
                                     (or (plist-get snap :gc-avg-ms) 0.0)))
           ("Uptime" ,(or (plist-get snap :uptime) "0m")))
         `(:key chart-gc :id mon-graph-gc :title "GC Pause Delta (ms / tick)"
           :right-label ,(format "%d GCs" (or (plist-get snap :gcs-done) 0))
           :format-y ,(lambda (v) (format "%.1f ms" v))
           :series ((:label "GC" :values ,(plist-get snap :gc-history)
                     :color ,(egaf-style-get st :warning))))
         `(("Cons Cells" ,(funcall fb (plist-get snap :cons-bytes)))
           ("Vectors / Code" ,(funcall fb (plist-get snap :vec-bytes)))
           ("Strings" ,(funcall fb (plist-get snap :str-bytes)))
           ("Symbols" ,(funcall fb (plist-get snap :sym-bytes)))
           ("Buffer Text" ,(funcall fb (plist-get snap :buffer-total-bytes))))
         st vw)))))

(defun egaf-monitor--render (app st vw _vh)
  "Render adaptive Activity Monitor window at any split or full-frame width VW."
  (let* ((snap (or (egaf-get app :snapshot) (egaf-monitor--fallback-os-raw)))
         (insp-open (egaf-get app :inspector-open nil))
         (pane-w (if (and insp-open (>= vw 720.0)) (* vw 0.74) vw))
         (main (pcase (egaf-get app :tab 'cpu)
                 ('memory  (egaf-monitor--render-process-tab app snap st pane-w t))
                 ('disk    (egaf-monitor--render-disk-tab app snap st))
                 ('network (egaf-monitor--render-network-tab app snap st pane-w))
                 ('emacs   (egaf-monitor--render-emacs-tab app snap st pane-w))
                 (_        (egaf-monitor--render-process-tab app snap st pane-w nil)))))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (egaf-monitor--render-toolbar app snap st vw)
      (egaf-monitor--render-scope-bar app snap st vw)
      (egaf-box :key 'mon-body :flex 1.0 :width 'fill :height 'fill
        (egaf-ui-split-pane
         main
         (when insp-open
           (egaf-monitor--render-inspector app snap st))
         :key 'mon-split :id 'mon-procs-split
         :orientation (if (< vw 720.0) 'vertical 'horizontal)
         :ratio (if (< vw 720.0) 0.58 0.74)))
      (egaf-ui-statusbar
       :left (egaf-text "1-5 Tabs · j/k Select · g Refresh · i Inspector · h Tree · / Filter · SPC Pause · t Theme"
                        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)
       :right (egaf-text (format "CPU %.1f%% · Mem %.1f%%"
                                 (or (plist-get snap :cpu-pct) 0.0)
                                 (or (plist-get snap :mem-pct) 0.0))
                         :size 11.0 :font "tabular" :ellipsis nil
                         :color (egaf-style-get st :text-secondary))))))

(defun egaf-monitor--render-sidebar (app st _vw _vh)
  "Render compact docked system resource sidebar."
  (let ((snap (or (egaf-get app :snapshot) (egaf-monitor--fallback-os-raw))))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (egaf-hstack :width 'fill :height 36.0 :padding '(0 12) :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-text "System Resources" :size 12.0 :weight 'bold)
        (egaf-ui-button "Expand" :size 'xs :variant 'ghost
                     :on-click (lambda (_e) (when (fboundp 'egaf-monitor)
                                              (call-interactively #'egaf-monitor)))))
      (egaf-ui-chart :key 'side-cpu :height 96.0 :title "CPU"
                  :right-label (format "%.1f%%" (or (plist-get snap :cpu-pct) 0.0))
                  :y-max 100.0 :format-y (lambda (v) (format "%.0f%%" v))
                  :series `((:label "CPU" :values ,(plist-get snap :cpu-history)
                             :color ,(egaf-style-get st :accent))))
      (egaf-box :width 'fill :padding '(8 12)
                :border-top (list 1.0 (egaf-style-get st :border))
                :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-progress (/ (min 100.0 (max 0.0 (or (plist-get snap :mem-pct) 0.0))) 100.0)
                       :label (format "Memory %s" (egaf-monitor--format-bytes (plist-get snap :mem-used)))
                       :show-pct t :height 6.0 :color (egaf-style-get st :success)))
      (egaf-ui-data-table
       :key 'side-dt :flex 1.0 :row-id :pid :resizable nil :sort-by :cpu
       :rows (plist-get snap :processes)
       :columns '((:key :name :title "Process" :width (:minmax 90.0 (:fr 1)))
                  (:key :cpu :title "% CPU" :width 66.0 :align right :format "%.1f"))))))

(provide 'egaf-monitor-ui)
;;; egaf-monitor-ui.el ends here
