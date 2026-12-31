;;; egaf-mesh.el --- Minimalist multi-machine workspace sidebar & workbench -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.3.7
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Keywords: processes, terminals, comm, gui, graphics
;; Package-Requires: ((emacs "29.1") (egfx "0.2.33") (egaf "0.1.27") (egfx-mesh "0.1.26"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Minimalist 120 FPS multi-machine workspace sidebar (`M-x egaf-mesh-sidebar')
;; and full-window view (`M-x egaf-mesh') built declaratively on `egaf' and
;; `egfx-mesh'.  Follows the active Emacs theme (`'emacs') by default, docks on
;; the Left or Right with zero horizontal scroll (`240px+'), and provides
;; `+ Terminal' (120 FPS EGFX GPU + OS IME), `Dired' (`/mesh:<host>:<path>'),
;; `+ Web' (`egfx-browser'), and live `1:1'-synced `Terminals', `Services', and
;; `Pages'.
;;
;; Public API
;;
;; Load this package with (require 'egaf-mesh).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-mesh-refresh-interval
;; Telemetry polling cadence in seconds (float, default 1.5).
;;
;; Variable: egaf-mesh-default-theme
;; Default appearance (`emacs', `dark', or `light').
;;
;; Variable: egaf-mesh-default-font
;; Default CJK x Latin typography preset (`system', `wenkai', `source-sans', etc.).
;;
;; Variable: egaf-mesh-sidebar-side
;; Dock side (`left' or `right') for `egaf-mesh-sidebar' (default `left').
;;
;; Variable: egaf-mesh-sidebar-width
;; Side-window width in character columns for `egaf-mesh-sidebar' (default 36).
;;
;; Variable: egaf-mesh-map
;; User-customizable sparse keymap for `egaf-mesh' and `egaf-mesh-sidebar' buffers.
;;
;; Function: egaf-mesh-dispatch ()
;; Open the centered EGAF GPU command and shortcut panel for `egaf-mesh'.
;;;###autoload (autoload 'egaf-mesh-dispatch "egaf-mesh" nil t)
;;
;; Function: egaf-mesh-refresh (&optional buffer)
;; Trigger an immediate asynchronous telemetry refresh on BUFFER (or all views).
;;;###autoload (autoload 'egaf-mesh-refresh "egaf-mesh" nil t)
;;
;; Function: egaf-mesh ()
;; Open the full-window multi-machine Mesh workspace.
;;;###autoload (autoload 'egaf-mesh "egaf-mesh" nil t)
;;
;; Function: egaf-mesh-sidebar ()
;; Toggle the docked Left/Right Mesh workspace sidebar beside active work panes.
;;;###autoload (autoload 'egaf-mesh-sidebar "egaf-mesh" nil t)
;;
;; Function: egaf-mesh-sidebar-flip ()
;; Flip `egaf-mesh-sidebar' live between the Left and Right window edges.
;;;###autoload (autoload 'egaf-mesh-sidebar-flip "egaf-mesh" nil t)

;;; Code:

(eval-and-compile
  (dolist (f (list (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   (locate-library "egaf-mesh")
                   buffer-file-name))
    (when-let* ((d (and (stringp f)
                        (expand-file-name "lisp" (file-name-directory f)))))
      (when (file-directory-p d)
        (add-to-list 'load-path d)))))

(require 'egaf)
(require 'egfx-mesh)
(require 'egaf-mesh-probe)
(require 'egaf-mesh-ui)

(defgroup egaf-mesh nil
  "Minimalist multi-machine workspace sidebar & workbench."
  :group 'applications
  :prefix "egaf-mesh-")

(defcustom egaf-mesh-refresh-interval 1.5
  "Telemetry polling interval in seconds for `egaf-mesh'."
  :type 'number
  :group 'egaf-mesh)

(defcustom egaf-mesh-default-theme 'emacs
  "Default appearance for `egaf-mesh' (`emacs', `dark', or `light')."
  :type '(choice (const :tag "原生（跟随 Emacs 主题）" emacs)
                 (const :tag "深色（石墨暗夜）" dark)
                 (const :tag "浅色（明亮桌面）" light))
  :group 'egaf-mesh)

(defcustom egaf-mesh-default-font 'system
  "Default CJK x Latin typography preset for `egaf-mesh'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (同步当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 symbol
                 plist)
  :group 'egaf-mesh)

(defcustom egaf-mesh-sidebar-side 'left
  "Default frame side (`left' or `right') for `egaf-mesh-sidebar'."
  :type '(choice (const :tag "Left Sidebar" left)
                 (const :tag "Right Sidebar" right))
  :group 'egaf-mesh)

(defcustom egaf-mesh-sidebar-width 36
  "Side-window width in columns for `egaf-mesh-sidebar'."
  :type 'integer
  :group 'egaf-mesh)

(defvar-keymap egaf-mesh-map
  :doc "User-customizable sparse keymap for `egaf-mesh' buffers."
  "?" #'egaf-mesh-dispatch)

(defvar egaf-mesh--event-refresh-timer nil
  "Coalesced `50 ms' timer refreshing Mesh GUI views on live kernel events.")

(defun egaf-mesh--initial-state ()
  "Construct initial telemetry tracker and reactive UI state plist."
  (let* ((tr (egaf-mesh--make-tracker))
         (snap (egaf-mesh--fallback-snapshot tr))
         (th (if (memq egaf-mesh-default-theme '(dark light emacs))
                 egaf-mesh-default-theme
               'emacs)))
    (list :tracker tr
          :snapshot snap
          :theme th
          :font-preset egaf-mesh-default-font
          :fleet-open nil
          :add-open nil
          :add-host ""
          :add-user (or (user-login-name) "")
          :add-port "22"
          :add-ssh-open nil
          :ssh-entries nil
          :show-all-services nil
          :paused nil
          :connecting-host nil
          :selected-node nil)))

(defun egaf-mesh--cleanup (app)
  "Cancel any in-flight telemetry subprocess owned by APP."
  (when-let* ((tr (egaf-untracked (egaf-get app :tracker))))
    (egaf-mesh--stop-tracker tr)))

(defun egaf-mesh--poll-step (app done)
  "Run one non-blocking `egfx-mesh telemetry' tick for APP."
  (unless (egaf-untracked (egaf-get app :paused))
    (when-let* ((tr (egaf-untracked (egaf-get app :tracker))))
      (egaf-mesh--poll-async tr done))))

(defun egaf-mesh-refresh (&optional buffer)
  "Trigger an immediate asynchronous telemetry refresh on BUFFER (or all views)."
  (interactive)
  (let ((targets (if buffer
                     (list buffer)
                   '("*egaf-mesh*" "*egaf-mesh-sidebar*"))))
    (dolist (bname targets)
      (let* ((buf (get-buffer bname))
             (app (and buf (egaf-buffer-app buf))))
        (when (and buf (egaf-live-p app))
          (when-let* ((tr (egaf-untracked (egaf-get app :tracker))))
            (egaf-mesh--poll-async
             tr (lambda (snap)
                  (when (egaf-live-p app)
                    (egaf-set app :snapshot snap))))))))))

(defun egaf-mesh--on-kernel-event (topic _data)
  "Refresh live `egaf-mesh' views within `50 ms' on structural Mesh events."
  (when (member topic '("pty.opened" "pty.exited" "pty.attention" "pty.oauth"
                        "tab.opened" "tab.closed" "activity.changed"
                        "remote.port_mounted" "remote.port_unmounted"
                        "service.started" "inbox.updated"))
    (unless (timerp egaf-mesh--event-refresh-timer)
      (setq egaf-mesh--event-refresh-timer
            (run-at-time
             0.05 nil
             (lambda ()
               (setq egaf-mesh--event-refresh-timer nil)
               (egaf-mesh-refresh)))))))

(defvar egaf-mesh--last-work-ctx (make-hash-table :test #'eq :weakness 'key)
  "Weak map caching last active work highlight context per live `egaf-mesh' app.")

(defun egaf-mesh--sync-active-highlights (&rest _)
  "Redraw visible Mesh views only when active terminal/browser highlight changes."
  (dolist (bname '("*egaf-mesh-sidebar*" "*egaf-mesh*"))
    (when-let* ((buf (get-buffer bname))
                ((get-buffer-window buf t))
                (app (egaf-buffer-app buf)))
      (when (egaf-live-p app)
        (let ((ctx (ignore-errors (egaf-mesh--active-work-context app)))
              (prev (gethash app egaf-mesh--last-work-ctx 'egaf--unset)))
          (unless (equal ctx prev)
            (puthash app ctx egaf-mesh--last-work-ctx)
            (ignore-errors (egaf-refresh app))))))))

(add-hook 'egfx-mesh-event-hook #'egaf-mesh--on-kernel-event)
(add-hook 'window-buffer-change-functions #'egaf-mesh--sync-active-highlights)
(add-hook 'window-selection-change-functions #'egaf-mesh--sync-active-highlights)

(defun egaf-mesh--on-escape (app)
  "Dismiss expanded host switcher or Add Machine sheet on `ESC'."
  (egaf-batch
    (when (egaf-untracked (egaf-get app :fleet-open))
      (egaf-set app :fleet-open nil))
    (when (egaf-untracked (egaf-get app :add-open))
      (egaf-set app :add-open nil))))

(defun egaf-mesh--cycle-machine (app)
  "Cycle active target machine across connected Mesh nodes in APP."
  (let* ((snap (egaf-get app :snapshot))
         (nodes (plist-get snap :nodes))
         (nxt (egfx-mesh-switch-target))
         (nd (cl-find-if
              (lambda (n)
                (equal (if (equal (plist-get n :role) "local")
                           "local"
                         (plist-get n :name))
                       nxt))
              nodes)))
    (when nd
      (egaf-batch
        (egaf-set app :selected-node (plist-get nd :id))
        (egaf-set app :fleet-open nil)))))

(defun egaf-mesh--shared-actions ()
  "Return declarative programmable `:actions' shared by `egaf-mesh' views."
  (list (list :cycle-machine #'egaf-mesh--cycle-machine
              :doc "Cycle active target machine across connected Mesh nodes"
              :keys "TAB")
        (list :toggle-fleet (lambda (a) (egaf-update a :fleet-open #'not))
              :doc "Toggle connected host switcher drawer"
              :keys "f")
        (list :toggle-add-host #'egaf-mesh--toggle-add-form
              :doc "Toggle inline Add Machine drawer"
              :keys "c")
        (list :open-dired
              (lambda (a)
                (let* ((snap (egaf-untracked (egaf-get a :snapshot)))
                       (nd (egaf-mesh--selected-node a (plist-get snap :nodes)))
                       (hkey (egaf-mesh--node-host-key nd))
                       (hptys (cl-remove-if-not
                               (lambda (p) (equal (plist-get p :node) hkey))
                               (plist-get snap :ptys))))
                  (egaf-mesh--open-host-dired a hkey hptys)))
              :doc "Open local or remote `/mesh:' Dired on active machine"
              :keys "d")
        (list :open-terminal (lambda (_a) (call-interactively #'egfx-mesh))
              :doc "Open or attach 120 FPS persistent GPU terminal"
              :keys "m")
        (list :flip-sidebar (lambda (_a) (egaf-mesh-sidebar-flip))
              :doc "Flip docked Mesh sidebar between Left and Right window edges"
              :keys "L")
        (list :toggle-dock #'egaf-mesh--toggle-dock-or-expand
              :doc "Switch between docked sidebar and full-window workbench"
              :keys "S")
        (list :refresh (lambda (a) (egaf-mesh-refresh (egaf-app-buffer a)))
              :doc "Refresh connected Mesh host telemetry immediately"
              :keys "g")
        (list :toggle-pause (lambda (a) (egaf-update a :paused #'not))
              :doc "Pause or resume periodic telemetry polling"
              :keys "SPC")
        (list :cycle-theme #'egaf-cycle-palette
              :doc "Cycle Native / Dark / Light theme"
              :keys "t")
        (list :cycle-font #'egaf-cycle-typography
              :doc "Cycle CJK x Latin typography preset"
              :keys "F")
        (list :preferences
              (lambda (a)
                (egaf-ui-preferences-open a :title "Mesh 工作台偏好设置"))
              :doc "Open appearance and typography preferences"
              :keys ",")))

(egaf-defapp egaf-mesh
  :doc "Open the full-window multi-machine Mesh workspace."
  :buffer "*egaf-mesh*"
  :width 1180 :height 760
  :palette :theme
  :typography :font-preset
  :persist (list :keys '(:theme :font-preset)
                 :file (lambda ()
                         (unless (or noninteractive
                                     (and (boundp 'egfx-default-backend)
                                          (eq egfx-default-backend 'mock)))
                           (locate-user-emacs-file "egaf-mesh/ui-prefs.el"))))
  :aesthetic 'modern
  :keymap egaf-mesh-map
  :actions (egaf-mesh--shared-actions)
  :state #'egaf-mesh--initial-state
  :render #'egaf-mesh--render
  :on-mount (lambda (a)
              (egfx-mesh-ensure-connected t)
              (egaf-mesh-refresh (egaf-app-buffer a)))
  :on-unmount #'egaf-mesh--cleanup
  :on-escape #'egaf-mesh--on-escape
  :poll (list :interval (lambda (_a)
                          (max 0.6 (float (or egaf-mesh-refresh-interval 1.5))))
              :key :snapshot :immediate nil :fn #'egaf-mesh--poll-step)
  :queries (list (list :summary
                       (lambda (a)
                         (let ((snap (egaf-untracked (egaf-get a :snapshot))))
                           (list :active-node (egfx-mesh-current-node)
                                 :nodes (length (plist-get snap :nodes))
                                 :terminals (length (plist-get snap :ptys))
                                 :pages (length (plist-get snap :web-tabs)))))
                       :doc "Return concise multi-machine Mesh summary plist")))

(egaf-ui-define-transient egaf-mesh-dispatch egaf-mesh
  "Centered EGAF GPU command & shortcut panel for `egaf-mesh'."
  :banner
  (lambda (a)
    (let* ((app (or a (egaf-app-find 'egaf-mesh-sidebar)))
           (snap (and app (egaf-untracked (egaf-get app :snapshot)))))
      (if (null snap)
          "EGAF Mesh · Multi-Host Persistent Workspace Workbench"
        (format "Mesh · Active %s · %d Hosts · %d Terminals · %d Pages"
                (or (egfx-mesh-current-node) "local")
                (length (plist-get snap :nodes))
                (length (plist-get snap :ptys))
                (length (plist-get snap :web-tabs))))))
  (("Hosts & Workspaces"
    ("TAB" "Switch Active Host"      :action :cycle-machine :transient t)
    ("f"   "Host Switcher Drawer"    :action :toggle-fleet)
    ("c"   "Add Remote Machine"      :action :toggle-add-host)
    ("m"   "Open 120 FPS Terminal"   :action :open-terminal)
    ("d"   "Open Host Dired"         :action :open-dired))
   ("Layout & Telemetry"
    ("S"   "Dock Sidebar / Expand"   :action :toggle-dock)
    ("L"   "Flip Sidebar Left/Right" :action :flip-sidebar)
    ("g"   "Refresh Telemetry"       :action :refresh :transient t)
    ("SPC" "Pause / Resume Polling"  :action :toggle-pause :transient t))
   ("Appearance"
    ("t"   "Cycle Theme"             :action :cycle-theme :transient t)
    ("F"   "Cycle Font Preset"       :action :cycle-font :transient t)
    (","   "Preferences"             :action :preferences))))

(egaf-defapp egaf-mesh-sidebar
  :doc "Toggle the docked Left/Right Mesh workspace sidebar beside active work panes."
  :buffer "*egaf-mesh-sidebar*"
  :side (if (eq egaf-mesh-sidebar-side 'right) 'right 'left)
  :side-width (max 30 (or egaf-mesh-sidebar-width 36))
  :toggle t
  :palette :theme
  :typography :font-preset
  :aesthetic 'modern
  :keymap egaf-mesh-map
  :actions (egaf-mesh--shared-actions)
  :state #'egaf-mesh--initial-state
  :render #'egaf-mesh--render-sidebar
  :on-mount (lambda (a)
              (egfx-mesh-ensure-connected t)
              (egaf-mesh-refresh (egaf-app-buffer a)))
  :on-unmount #'egaf-mesh--cleanup
  :on-escape #'egaf-mesh--on-escape
  :poll (list :interval (lambda (_a)
                          (max 0.8 (float (or egaf-mesh-refresh-interval 1.5))))
              :key :snapshot :immediate nil :fn #'egaf-mesh--poll-step))

(defun egaf-mesh-sidebar-flip ()
  "Flip `egaf-mesh-sidebar' live between the Left and Right window edges."
  (interactive)
  (let* ((old-buf (get-buffer "*egaf-mesh-sidebar*"))
         (old-app (and old-buf (egaf-buffer-app old-buf)))
         (saved-node (and old-app (egaf-live-p old-app)
                          (egaf-untracked (egaf-get old-app :selected-node))))
         (saved-theme (and old-app (egaf-live-p old-app)
                           (egaf-untracked (egaf-get old-app :theme))))
         (saved-font (and old-app (egaf-live-p old-app)
                          (egaf-untracked (egaf-get old-app :font-preset))))
         (saved-fleet (and old-app (egaf-live-p old-app)
                           (egaf-untracked (egaf-get old-app :fleet-open))))
         (saved-snap (and old-app (egaf-live-p old-app)
                          (egaf-untracked (egaf-get old-app :snapshot))))
         (next-side (if (eq egaf-mesh-sidebar-side 'right) 'left 'right)))
    (setq egaf-mesh-sidebar-side next-side)
    (when (buffer-live-p old-buf)
      (kill-buffer old-buf))
    (let* ((new-buf (egaf-mesh-sidebar))
           (new-app (and (buffer-live-p new-buf) (egaf-buffer-app new-buf))))
      (when (and new-app (egaf-live-p new-app))
        (egaf-batch
          (when saved-theme (egaf-set new-app :theme saved-theme))
          (when saved-font (egaf-set new-app :font-preset saved-font))
          (when saved-node (egaf-set new-app :selected-node saved-node))
          (when saved-snap (egaf-set new-app :snapshot saved-snap))
          (egaf-set new-app :fleet-open saved-fleet)))
      new-buf)))

(provide 'egaf-mesh)
;;; egaf-mesh.el ends here
