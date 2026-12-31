;;; egaf-monitor.el --- Graphical system & Emacs activity monitor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.2.6
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Keywords: processes, tools, gui, graphics, hardware
;; Package-Requires: ((emacs "29.1") (egfx "0.2.33") (egaf "0.1.27"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Desktop-grade graphical Activity Monitor (`M-x egaf-monitor') for host OS
;; resources and Emacs internals, built declaratively on `egaf' (`egaf-defapp',
;; `egaf-ui-toolbar', `egaf-ui-scope-bar', `egaf-ui-data-table', `egaf-ui-chart',
;; `egaf-ui-kv-list', and `egaf-ui-notify' / `egaf-ui-confirm' / `egaf-ui-popup-menu').
;;
;; Public API
;;
;; Load this package with (require 'egaf-monitor).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-monitor-refresh-interval
;; Default telemetry polling cadence in seconds (float, default 1.0).
;;
;; Variable: egaf-monitor-default-theme
;; Default appearance (`dark', `light', or `emacs').
;;
;; Variable: egaf-monitor-default-font
;; Default CJK x Latin typography preset (`system', `wenkai', `source-sans', etc.).
;;
;; Variable: egaf-monitor-sidebar-width
;; Width in character columns for `egaf-monitor-sidebar' (default 36).
;;
;; Variable: egaf-monitor-map
;; User-customizable sparse keymap for `egaf-monitor' buffers.
;;
;; Variable: egaf-monitor-signal-fn
;; Process signaling function `(PID SIGNAL)' used by `egaf-monitor' write-back.
;;
;; Variable: egaf-monitor-confirm-destructive
;; Non-nil prompts before signaling OS processes from Text-DOM edits.
;;
;; Function: egaf-monitor-collect-snapshot (&optional tracker)
;; Collect and return one immediate OS + Emacs telemetry snapshot plist.
;;;###autoload (autoload 'egaf-monitor-collect-snapshot "egaf-monitor" nil nil)
;;
;; Function: egaf-monitor-refresh (&optional buffer)
;; Trigger an immediate telemetry snapshot refresh on BUFFER (default `*egaf-monitor*').
;;;###autoload (autoload 'egaf-monitor-refresh "egaf-monitor" nil t)
;;
;; Function: egaf-monitor-export-report (&optional buffer)
;; Project a formatted Org system & Emacs telemetry report into `*Monitor Report*'.
;;;###autoload (autoload 'egaf-monitor-export-report "egaf-monitor" nil t)
;;
;; Function: egaf-monitor-dispatch ()
;; Open the Magit-style `transient' control panel for `egaf-monitor'.
;;;###autoload (autoload 'egaf-monitor-dispatch "egaf-monitor" nil t)
;;
;; Function: egaf-monitor ()
;; Open the graphical OS and Emacs Activity Monitor.
;;;###autoload (autoload 'egaf-monitor "egaf-monitor" nil t)
;;
;; Function: egaf-monitor-sidebar ()
;; Toggle the compact docked system resource strip beside Emacs code windows.
;;;###autoload (autoload 'egaf-monitor-sidebar "egaf-monitor" nil t)

;;; Code:

(eval-and-compile
  (dolist (f (list (bound-and-true-p byte-compile-current-file)
                   (and load-file-name (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   (locate-library "egaf-monitor") buffer-file-name))
    (when-let* ((d (and (stringp f) (expand-file-name "lisp" (file-name-directory f)))))
      (when (file-directory-p d) (add-to-list 'load-path d)))))

(require 'egaf)
(require 'egaf-monitor-probe)
(require 'egaf-monitor-ui)

(defgroup egaf-monitor nil
  "Graphical system and Emacs activity monitor."
  :group 'tools
  :prefix "egaf-monitor-")

(defcustom egaf-monitor-refresh-interval 1.0
  "Default telemetry polling interval in seconds for `egaf-monitor'."
  :type 'number
  :group 'egaf-monitor)

(defcustom egaf-monitor-default-theme 'emacs
  "Default appearance for `egaf-monitor' (`emacs', `dark', or `light')."
  :type '(choice (const :tag "原生（跟随 Emacs 主题）" emacs)
                 (const :tag "深色（石墨暗夜）" dark)
                 (const :tag "浅色（明亮桌面）" light))
  :group 'egaf-monitor)

(defcustom egaf-monitor-default-font 'system
  "Default CJK x Latin typography preset for `egaf-monitor'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (同步当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 symbol
                 plist)
  :group 'egaf-monitor)

(defcustom egaf-monitor-sidebar-width 36
  "Side-window width in columns for `egaf-monitor-sidebar'."
  :type 'integer
  :group 'egaf-monitor)

(defvar-keymap egaf-monitor-map
  :doc "User-customizable sparse keymap for `egaf-monitor' buffers."
  "?" #'egaf-monitor-dispatch
  "E" #'egaf-monitor-export-report
  "s" #'egaf-monitor-sidebar)

(defun egaf-monitor--initial-state ()
  "Construct initial telemetry tracker and reactive UI state plist."
  (let* ((tr (egaf-monitor--make-tracker))
         (_ (egaf-monitor-collect-snapshot tr))
         (snap (egaf-monitor-collect-snapshot tr))
         (th (if (memq egaf-monitor-default-theme '(dark light emacs))
                 egaf-monitor-default-theme
               'emacs)))
    (list :tracker tr :snapshot snap :theme th
          :font-preset egaf-monitor-default-font
          :tab 'cpu :paused nil
          :inspector-open nil :query "" :proc-view 'all
          :selected-pid (emacs-pid) :disk-sel "/" :net-sel "en0"
          :emacs-sub 'buffers :emacs-sel 0)))

(defun egaf-monitor--cleanup (app)
  "Stop any in-flight async telemetry job owned by APP."
  (when-let* ((tr (egaf-untracked (egaf-get app :tracker))))
    (egaf-monitor--stop-tracker tr)))

(defun egaf-monitor--poll-step (app done)
  "Run one non-blocking async OS + Emacs telemetry tick for APP."
  (when-let* ((tr (egaf-untracked (egaf-get app :tracker))))
    (egaf-monitor--poll-async tr done)))

(defun egaf-monitor-refresh (&optional buffer)
  "Trigger an immediate telemetry refresh on BUFFER (async on remote Mesh host)."
  (interactive)
  (let* ((buf (get-buffer (or buffer "*egaf-monitor*")))
         (app (and buf (egaf-buffer-app buf))))
    (when (and buf (egaf-live-p app))
      (let* ((tr (or (egaf-untracked (egaf-get app :tracker))
                     (egaf-monitor--make-tracker)))
             (rnode (egaf-app-node app)))
        (if (and (stringp rnode) (not (equal rnode "local")))
            (progn
              (egaf-set app :tracker tr)
              (let ((egaf-current-target-node rnode))
                (egaf-monitor--poll-async
                 tr (lambda (snap)
                      (when (egaf-live-p app)
                        (egaf-set app :snapshot snap)))))
              (egaf-untracked (egaf-get app :snapshot)))
          (let ((snap (egaf-monitor-collect-snapshot tr)))
            (egaf-batch
              (egaf-set app :tracker tr)
              (egaf-set app :snapshot snap))
            snap))))))

(defun egaf-monitor--switch-host (app node)
  "Switch APP to inspect local or remote Mesh host NODE with a fresh tracker."
  (let ((norm (if (or (null node) (equal node "local") (string-empty-p node))
                  "local"
                node)))
    (egaf-monitor--cleanup app)
    (egaf-set app :tracker (egaf-monitor--make-tracker))
    (egaf-set-app-node app (if (equal norm "local") nil norm))
    (egaf-monitor-refresh (egaf-app-buffer app))))

(defun egaf-monitor--summary-plist (app)
  "Return pure Elisp telemetry summary plist for APP."
  (let ((snap (egaf-untracked (egaf-get app :snapshot))))
    (list :tab (egaf-untracked (egaf-get app :tab))
          :paused (not (null (egaf-untracked (egaf-get app :paused))))
          :cpu (or (plist-get snap :cpu-pct) 0.0)
          :mem-pct (or (plist-get snap :mem-pct) 0.0)
          :mem-used-gb (/ (float (or (plist-get snap :mem-used) 0.0)) 1073741824.0)
          :load (list (or (plist-get snap :load-1) 0.0)
                      (or (plist-get snap :load-5) 0.0)
                      (or (plist-get snap :load-15) 0.0))
          :proc-count (or (plist-get snap :process-count) 0)
          :emacs-rss-mb (or (plist-get snap :emacs-rss-mb) 0.0)
          :emacs-cpu (or (plist-get snap :emacs-cpu-pct) 0.0))))

(defun egaf-monitor--top-processes (app &optional limit sort-key)
  "Return top LIMIT (default 10) process plists in APP sorted by SORT-KEY."
  (let* ((snap (egaf-untracked (egaf-get app :snapshot)))
         (procs (copy-sequence (plist-get snap :processes)))
         (k (or sort-key :cpu))
         (n (max 1 (or limit 10))))
    (cl-subseq (sort procs (lambda (a b)
                             (> (float (or (plist-get a k) 0.0))
                                (float (or (plist-get b k) 0.0)))))
               0 (min n (length procs)))))

(defun egaf-monitor-export-report (&optional buffer)
  "Project live telemetry from BUFFER (`*egaf-monitor*') into `*Monitor Report*'."
  (interactive)
  (let* ((app (or (and buffer (egaf-app-find buffer))
                  (egaf-app-ensure 'egaf-monitor :headless t)))
         (sum (egaf-monitor--summary-plist app))
         (top (egaf-monitor--top-processes app 15 :cpu))
         (lines (list "#+TITLE: EGAF Activity Monitor Snapshot"
                      ""
                      (format "- CPU: *%.1f%%*  |  Load: `%.2f %.2f %.2f`"
                              (plist-get sum :cpu)
                              (nth 0 (plist-get sum :load))
                              (nth 1 (plist-get sum :load))
                              (nth 2 (plist-get sum :load)))
                      (format "- Memory: *%.1f%%* (%.2f GB used)  |  Processes: *%d*"
                              (plist-get sum :mem-pct)
                              (plist-get sum :mem-used-gb)
                              (plist-get sum :proc-count))
                      (format "- Emacs RSS: *%.1f MB*  |  Emacs CPU: *%.1f%%*"
                              (plist-get sum :emacs-rss-mb)
                              (plist-get sum :emacs-cpu))
                      ""
                      "* Top Processes by CPU"
                      ""
                      "| PID | Process | % CPU | Memory (MB) | User |"
                      "|-----+---------+-------+-------------+------|")))
    (dolist (p top)
      (push (format "| %d | %s | %.1f | %.1f | %s |"
                    (or (plist-get p :pid) 0)
                    (or (plist-get p :name) "")
                    (or (plist-get p :cpu) 0.0)
                    (or (plist-get p :mem-mb) 0.0)
                    (or (plist-get p :user) ""))
            lines))
    (egaf-open-text-view "*Monitor Report*"
                         (concat (string-join (reverse lines) "\n") "\n")
                         :header-line " EGAF Monitor Report — q quit · M-w copy"
                         :pop (called-interactively-p 'interactive))))

(egaf-defapp egaf-monitor
  :doc "Open the graphical OS and Emacs Activity Monitor."
  :buffer "*egaf-monitor*"
  :width 1200 :height 760
  :palette :theme
  :typography :font-preset
  :persist (list :keys '(:theme :font-preset)
                 :file (lambda ()
                         (unless (or noninteractive
                                     (and (boundp 'egfx-default-backend)
                                          (eq egfx-default-backend 'mock)))
                           (locate-user-emacs-file "egaf-monitor/ui-prefs.el"))))
  :aesthetic 'modern
  :keymap egaf-monitor-map
  :state #'egaf-monitor--initial-state
  :render #'egaf-monitor--render
  :on-unmount #'egaf-monitor--cleanup
  :on-escape (lambda (a)
               (when (egaf-untracked (egaf-get a :inspector-open))
                 (egaf-set a :inspector-open nil)))
  :poll (list :interval (lambda (_a) (max 0.5 (float (or egaf-monitor-refresh-interval 1.0))))
              :key :snapshot :immediate nil :fn #'egaf-monitor--poll-step)
  :actions
  (list (list :tab (lambda (a tab) (egaf-set a :tab tab))
              :doc "Switch monitor tab (`cpu', `memory', `disk', `network', `emacs')")
        (list :refresh (lambda (a) (egaf-monitor-refresh (egaf-app-buffer a)))
              :doc "Refresh OS and Emacs snapshot immediately" :keys "g")
        (list :toggle-pause (lambda (a) (egaf-update a :paused #'not))
              :doc "Pause or resume periodic telemetry polling" :keys "SPC")
        (list :toggle-inspector (lambda (a) (egaf-update a :inspector-open #'not))
              :doc "Toggle right-hand process detail inspector" :keys "i")
        (list :toggle-tree
              (lambda (a)
                (egaf-update a :proc-view (lambda (v) (if (eq v 'tree) 'all 'tree))))
              :doc "Toggle flat process list vs parent-child hierarchy" :keys "h")
        (list :filter (lambda (a q) (egaf-set a :query (or q "")))
              :doc "Filter process table by query string")
        (list :focus-filter (lambda (a) (egaf-focus a 'mon-search))
              :doc "Focus process search filter input" :keys "/")
        (list :cycle-theme #'egaf-cycle-palette
              :doc "Cycle Native / Dark / Light theme" :keys "t")
        (list :cycle-font #'egaf-cycle-typography
              :doc "Cycle CJK x Latin typography preset" :keys "F")
        (list :preferences
              (lambda (a)
                (egaf-ui-preferences-open a :title "监控器偏好设置"))
              :doc "Open appearance and typography preferences" :keys ",")
        (list :set-node #'egaf-monitor--switch-host
              :doc "Switch inspected target host (`\"local\"' or remote Mesh host)")
        (list :export-report (lambda (a) (egaf-monitor-export-report (egaf-app-buffer a)))
              :doc "Export snapshot report buffer (`*Monitor Report*')"))
  :queries
  (list (list :summary #'egaf-monitor--summary-plist
              :doc "Return concise OS + Emacs telemetry summary plist")
        (list :top-processes #'egaf-monitor--top-processes
              :doc "Return top N processes `(LIMIT &optional SORT-KEY)'")
        (list :selected-process
              (lambda (a)
                (let ((pid (egaf-untracked (egaf-get a :selected-pid)))
                      (snap (egaf-untracked (egaf-get a :snapshot))))
                  (cl-find pid (plist-get snap :processes)
                           :key (lambda (p) (plist-get p :pid)))))
              :doc "Return full plist for the currently selected PID"))
  :bookmark-make
  (lambda (a)
    (let ((tab (egaf-untracked (egaf-get a :tab)))
          (q (egaf-untracked (egaf-get a :query))))
      (cons (if (string-empty-p (or q ""))
                (format "Activity Monitor: %s" tab)
              (format "Activity Monitor: %s (%s)" tab q))
            (list (cons 'tab tab)
                  (cons 'proc-view (egaf-untracked (egaf-get a :proc-view)))
                  (cons 'query q)))))
  :bookmark-jump
  (lambda (a rec)
    (egaf-batch
      (when-let* ((tab (alist-get 'tab rec))) (egaf-set a :tab tab))
      (when-let* ((pv (alist-get 'proc-view rec))) (egaf-set a :proc-view pv))
      (egaf-set a :query (or (alist-get 'query rec) ""))))
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'cpu)))
        (cons "2" (lambda (a) (egaf-set a :tab 'memory)))
        (cons "3" (lambda (a) (egaf-set a :tab 'disk)))
        (cons "4" (lambda (a) (egaf-set a :tab 'network)))
        (cons "5" (lambda (a) (egaf-set a :tab 'emacs)))))

(egaf-ui-define-transient egaf-monitor-dispatch egaf-monitor
  "Interactive Magit-style command panel for `egaf-monitor'."
  :banner
  (lambda (a)
    (if (null a)
        "EGAF Activity Monitor (headless ready)"
      (let ((s (egaf-monitor--summary-plist a)))
        (format "Activity Monitor — CPU %.1f%% · Mem %.1f%% · %d Procs · Emacs %.1f MB"
                (plist-get s :cpu) (plist-get s :mem-pct)
                (plist-get s :proc-count) (plist-get s :emacs-rss-mb)))))
  (("Tabs"
    ("1" "CPU"     :action :tab :args (cpu))
    ("2" "Memory"  :action :tab :args (memory))
    ("3" "Disk"    :action :tab :args (disk))
    ("4" "Network" :action :tab :args (network))
    ("5" "Emacs"   :action :tab :args (emacs)))
   ("Controls"
    ("/"   "Filter Processes" :action :focus-filter)
    ("g"   "Refresh Now"      :action :refresh :transient t)
    ("SPC" "Pause / Resume"   :action :toggle-pause :transient t)
    ("h"   "Tree / Flat View" :action :toggle-tree :transient t)
    ("i"   "Inspector Drawer" :action :toggle-inspector)
    ("t"   "Cycle Theme"      :action :cycle-theme :transient t)
    ("F"   "Cycle Font"       :action :cycle-font :transient t)
    (","   "Preferences"      :action :preferences))
   ("Emacs"
    ("C-x C-q" "In-GUI Visual Edit" #'egaf-dom-toggle-edit)
    ("C-c C-j" "Jump Collection"    #'egaf-dom-goto-collection)
    ("E"       "Export Org Report"  #'egaf-monitor-export-report)
    ("s"       "Toggle Sidebar"     #'egaf-monitor-sidebar))))

(egaf-defapp egaf-monitor-sidebar
  :doc "Toggle the compact docked system resource strip beside Emacs code windows."
  :buffer "*egaf-monitor-sidebar*"
  :side 'right
  :side-width egaf-monitor-sidebar-width
  :toggle t
  :palette :theme
  :typography :font-preset
  :keymap egaf-monitor-map
  :state #'egaf-monitor--initial-state
  :render #'egaf-monitor--render-sidebar
  :on-unmount #'egaf-monitor--cleanup
  :poll (list :interval 1.5 :key :snapshot :immediate nil
              :fn #'egaf-monitor--poll-step))

(provide 'egaf-monitor)
;;; egaf-monitor.el ends here
