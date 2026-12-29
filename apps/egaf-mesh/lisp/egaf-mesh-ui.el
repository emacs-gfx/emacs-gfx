;;; egaf-mesh-ui.el --- Minimalist multi-machine Sidebar & Workbench UI -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Minimalist, zero-clutter multi-machine workspace UI for `egaf-mesh-sidebar'
;; and `egaf-mesh':
;;   - Adapts cleanly from `240px' docked sidebars to `2560px' full views with
;;     zero horizontal scroll (`overflow-x = 0') even with 10-50+ hosts.
;;   - Follows the active Emacs theme (`'emacs') by default.
;;   - Three crisp actions: `+ Terminal' (120 FPS EGFX GPU + OS IME),
;;     `Dired' (native `/mesh:<host>:<path>' Emacs Dired), and `+ Web'
;;     (120 FPS `egfx-browser' synced to the active host).
;;   - Three live `1:1'-synced lists: `Terminals' (auto-detecting foreground
;;     CLI processes like `pi' / `claude' / `codex'), verified HTTP `Services',
;;     and `Pages' (`1:1' live browser tabs).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egfx-mesh)
(require 'egaf-mesh-probe)

(declare-function egaf-mesh "egaf-mesh" ())
(declare-function egaf-mesh-sidebar "egaf-mesh" ())
(declare-function egaf-mesh-sidebar-flip "egaf-mesh" ())
(declare-function egaf-mesh-refresh "egaf-mesh" (&optional buffer))

;; ---------------------------------------------------------------------------
;; Semantic Palette (Follows Active Emacs Theme by Default)
;; ---------------------------------------------------------------------------

(defun egaf-mesh--tokens (app st)
  "Resolve semantic tokens for APP (`emacs', `dark', or `light')."
  (pcase (egaf-get app :theme 'emacs)
    ('light
     (list :rail "#eef1f6"
           :bg "#f6f8fb"
           :surface "#ffffff"
           :surface-2 "#edf0f6"
           :hover "#f1f4f9"
           :selected "#e4eaf5"
           :border "#d8dde8"
           :divider "#e8ecf2"
           :text "#14171f"
           :text-2 "#454e60"
           :text-3 "#667084"
           :accent "#2f6fed"
           :dot-ok "#1a7f37"
           :dot-warn "#b56b00"
           :dot-err "#cf222e"))
    ('emacs
     (let* ((dark-p (egaf-style-get st :dark))
            (bg (or (egaf-style-get st :bg) (if dark-p "#20242c" "#f6f8fb")))
            (fg (or (egaf-style-get st :text) (if dark-p "#eef1f6" "#14171f")))
            (surf (or (egaf-style-get st :surface) (if dark-p "#282d37" "#ffffff")))
            (bd (or (egaf-style-get st :border) (if dark-p "#3f4758" "#d8dde8")))
            (acc (or (egaf-style-get st :accent) "#5b8af5")))
       (list :rail (egaf-color-mix bg (if dark-p "#000000" fg) (if dark-p 0.14 0.045))
             :bg bg
             :surface surf
             :surface-2 (or (egaf-style-get st :surface-2)
                            (egaf-style-get st :bg-subtle)
                            surf)
             :hover (or (egaf-style-get st :surface-hover) surf)
             :selected (egaf-color-mix surf acc (if dark-p 0.18 0.13))
             :border bd
             :divider (egaf-color-alpha bd 0.65)
             :text fg
             :text-2 (or (egaf-style-get st :text-secondary) fg)
             :text-3 (or (egaf-style-get st :text-muted) fg)
             :accent acc
             :dot-ok (or (egaf-style-get st :success) "#3fb950")
             :dot-warn (or (egaf-style-get st :warning) "#d29922")
             :dot-err (or (egaf-style-get st :danger) "#e5534b"))))
    (_
     (list :rail "#1b1f27"
           :bg "#20242c"
           :surface "#282d37"
           :surface-2 "#303643"
           :hover "#313744"
           :selected "#2d3648"
           :border "#3f4758"
           :divider "#343b49"
           :text "#eef1f6"
           :text-2 "#b9c2d2"
           :text-3 "#8d97ab"
           :accent "#5b8af5"
           :dot-ok "#3fb950"
           :dot-warn "#d29922"
           :dot-err "#e5534b"))))

(defun egaf-mesh--tok (tk key)
  "Read semantic token KEY from TK."
  (plist-get tk key))

;; ---------------------------------------------------------------------------
;; Minimalist Visual Primitives
;; ---------------------------------------------------------------------------

(defun egaf-mesh--chrome-icon (glyph tk &rest props)
  "Render quiet borderless `24x24' chrome icon GLYPH (or vector `:icon')."
  (let* ((id (plist-get props :id))
         (ico (plist-get props :icon))
         (active (plist-get props :active))
         (tooltip (plist-get props :tooltip))
         (on-click (plist-get props :on-click))
         (fg (if active
                 (egaf-mesh--tok tk :accent)
               (egaf-mesh--tok tk :text-3))))
    (egaf-box
     :key id :id id :no-stretch t :flex-shrink 0.0
     :width 24.0 :height 24.0 :radius 4.0
     :direction 'row :align 'center :justify 'center :cursor 'hand
     :bg (if active (egaf-mesh--tok tk :selected) "#00000000")
     :hover (list :bg (egaf-mesh--tok tk :hover))
     :tooltip tooltip :on-click on-click
     (if ico
         (egaf-icon ico :size 13.0 :color fg)
       (egaf-text glyph :size 12.0 :weight 'medium
                  :color fg :ellipsis nil)))))

(defun egaf-mesh--action-btn (label tk &rest props)
  "Render clean equal-width action button LABEL (`+ Terminal', `Dired', `+ Web')."
  (let* ((primary (plist-get props :primary))
         (id (plist-get props :id))
         (tooltip (plist-get props :tooltip))
         (on-click (plist-get props :on-click))
         (bg (if primary
                 (egaf-color-alpha (egaf-mesh--tok tk :accent) 0.16)
               (egaf-mesh--tok tk :surface)))
         (fg (if primary
                 (egaf-mesh--tok tk :accent)
               (egaf-mesh--tok tk :text-2)))
         (bd (if primary
                 (egaf-color-alpha (egaf-mesh--tok tk :accent) 0.42)
               (egaf-mesh--tok tk :border)))
         (hbg (if primary
                  (egaf-color-alpha (egaf-mesh--tok tk :accent) 0.25)
                (egaf-mesh--tok tk :hover))))
    (egaf-box
     :key id :id id :width 'fill :height 30.0 :padding '(0 6) :radius 5.0
     :direction 'row :align 'center :justify 'center
     :overflow 'hidden :cursor 'hand
     :bg bg :border (list 1.0 bd)
     :hover (list :bg hbg)
     :tooltip tooltip :on-click on-click
     (egaf-text label :size 11.5 :weight 'semibold :color fg :ellipsis t))))

(defun egaf-mesh--pill-btn (label tk &rest props)
  "Render quiet `20px' inline micro-action pill LABEL."
  (let* ((tone (plist-get props :tone))
         (id (plist-get props :id))
         (key (or (plist-get props :key) id))
         (tooltip (plist-get props :tooltip))
         (on-click (plist-get props :on-click))
         (col (pcase tone
                ('ok     (egaf-mesh--tok tk :dot-ok))
                ('warn   (egaf-mesh--tok tk :dot-warn))
                ('danger (egaf-mesh--tok tk :dot-err))
                ('accent (egaf-mesh--tok tk :accent))
                (_       (egaf-mesh--tok tk :text-3))))
         (bg (if tone
                 (egaf-color-alpha col 0.16)
               (egaf-mesh--tok tk :surface-2))))
    (egaf-box
     :key key :id id :no-stretch t :flex-shrink 0.0
     :height 20.0 :padding '(0 6) :radius 4.0
     :direction 'row :align 'center :justify 'center :cursor 'hand
     :bg bg
     :hover (list :bg (if tone
                          (egaf-color-alpha col 0.26)
                        (egaf-mesh--tok tk :border)))
     :tooltip tooltip :on-click on-click
     (egaf-text label :size 10.5 :weight 'medium :font "tabular"
                :color (if tone col (egaf-mesh--tok tk :text-2))
                :ellipsis nil))))

(defun egaf-mesh--close-btn (tk id on-click &optional tooltip)
  "Render quiet `20x20' row close `×' icon."
  (egaf-box
   :key id :id id :no-stretch t :flex-shrink 0.0
   :width 20.0 :height 20.0 :radius 4.0
   :direction 'row :align 'center :justify 'center :cursor 'hand
   :bg "#00000000"
   :hover (list :bg (egaf-color-alpha (egaf-mesh--tok tk :dot-err) 0.18))
   :tooltip (or tooltip "Close") :on-click on-click
   (egaf-text "×" :size 12.0 :weight 'semibold
              :color (egaf-mesh--tok tk :text-3) :ellipsis nil)))

(defun egaf-mesh--dot (color)
  "Render `6px' status dot."
  (egaf-box :no-stretch t :flex-shrink 0.0 :width 6.0 :height 6.0
            :radius 999.0 :bg color))

(defun egaf-mesh--interleave-dividers (rows tk)
  "Separate ROWS with `1px' horizontal hairline dividers."
  (let ((out nil)
        (div-c (egaf-mesh--tok tk :divider)))
    (while rows
      (push (car rows) out)
      (setq rows (cdr rows))
      (when rows
        (push (egaf-box :width 'fill :height 1.0 :bg div-c) out)))
    (nreverse out)))

(defun egaf-mesh--section (key title count right-node rows tk compact-p)
  "Render clean `1px'-bordered section card with TITLE, COUNT, and ROWS."
  (let ((hpad (if compact-p '(0 10) '(0 12))))
    (egaf-vstack
     :key key :width 'fill :radius 7.0 :overflow 'hidden
     :bg (egaf-mesh--tok tk :surface)
     :border (list 1.0 (egaf-mesh--tok tk :border))
     (egaf-hstack :width 'fill :height 29.0 :padding hpad :gap 6.0
                  :align 'center :justify 'between
                  :border-bottom (list 1.0 (egaf-mesh--tok tk :divider))
       (egaf-hstack :flex 1.0 :gap 6.0 :align 'center :overflow 'hidden
         (egaf-text title :size 11.5 :weight 'semibold
                    :color (egaf-mesh--tok tk :text-2) :ellipsis t)
         (when (and (integerp count) (> count 0))
           (egaf-text (number-to-string count) :size 11.0 :font "tabular"
                      :color (egaf-mesh--tok tk :text-3) :ellipsis nil)))
       (when right-node
         (egaf-hstack :no-stretch t :flex-shrink 0.0 :align 'center
           right-node)))
     (egaf-vstack :width 'fill
       (egaf-mesh--interleave-dividers rows tk)))))

;; ---------------------------------------------------------------------------
;; Sidebar <-> Full Promotion & Work-Pane Window Dispatch
;; ---------------------------------------------------------------------------

(defun egaf-mesh--sidebar-app-p (app)
  "Return non-nil when APP is mounted as `*egaf-mesh-sidebar*'."
  (let ((buf (egaf-app-buffer app)))
    (or (eq (egaf-app-name app) 'egaf-mesh-sidebar)
        (and (buffer-live-p buf)
             (equal (buffer-name buf) "*egaf-mesh-sidebar*")))))

(defun egaf-mesh--toggle-dock-or-expand (app)
  "Switch seamlessly between docked Sidebar mode and full-window Workbench."
  (let* ((is-sb (egaf-mesh--sidebar-app-p app))
         (old-buf (egaf-app-buffer app))
         (snap-state (list :selected-node (egaf-untracked (egaf-get app :selected-node))
                           :theme (egaf-untracked (egaf-get app :theme))
                           :snapshot (egaf-untracked (egaf-get app :snapshot))
                           :fleet-open (egaf-untracked (egaf-get app :fleet-open)))))
    (when (buffer-live-p old-buf)
      (kill-buffer old-buf))
    (when is-sb
      (ignore-errors (delete-other-windows)))
    (let* ((new-buf (if is-sb (egaf-mesh) (egaf-mesh-sidebar)))
           (new-app (and (buffer-live-p new-buf) (egaf-buffer-app new-buf))))
      (when (and new-app (egaf-live-p new-app))
        (egaf-batch
          (cl-loop for (k v) on snap-state by #'cddr
                   when v do (egaf-set new-app k v))))
      new-buf)))

(defun egaf-mesh--defer (fn)
  "Run minibuffer-prompting FN on next event-loop tick outside mouse-1 dispatch."
  (run-at-time 0 nil fn))

(defun egaf-mesh--open-in-work-pane (app thunk)
  "Open target buffer produced by THUNK in the main workspace window beside APP."
  (condition-case err
      (let* ((is-sb (egaf-mesh--sidebar-app-p app))
             (mesh-buf (egaf-app-buffer app))
             (mesh-win (and (buffer-live-p mesh-buf)
                            (get-buffer-window mesh-buf)))
             (frame (and (window-live-p mesh-win)
                         (window-frame mesh-win)))
             (normal-wins
              (and frame
                   (cl-remove-if
                    (lambda (w)
                      (or (eq w mesh-win)
                          (window-minibuffer-p w)
                          (window-parameter w 'window-side)))
                    (window-list frame 'no-minibuf)))))
        (when (and (not is-sb)
                   (null normal-wins)
                   (window-live-p mesh-win)
                   (not (eq egfx-default-backend 'mock)))
          (let ((sb-buf (egaf-mesh--toggle-dock-or-expand app)))
            (when (buffer-live-p sb-buf)
              (setq mesh-buf sb-buf
                    mesh-win (get-buffer-window sb-buf frame)
                    normal-wins
                    (cl-remove-if
                     (lambda (w)
                       (or (eq w mesh-win)
                           (window-minibuffer-p w)
                           (window-parameter w 'window-side)))
                     (window-list frame 'no-minibuf))))))
        (let* ((preferred-win
                (or (cl-find-if
                     (lambda (w)
                       (with-current-buffer (window-buffer w)
                         (or (derived-mode-p 'egfx-browser-mode)
                             (derived-mode-p 'egfx-mesh-term-mode)
                             (derived-mode-p 'dired-mode))))
                     normal-wins)
                    (car normal-wins)
                    mesh-win)))
          (when (window-live-p preferred-win)
            (select-window preferred-win))
          (funcall thunk)
          (when (buffer-live-p mesh-buf)
            (egaf-mesh-refresh mesh-buf))))
    (quit nil)
    (error
     (when (egaf-live-p app)
       (egaf-ui-notify app (error-message-string err) :variant 'danger)))))

(defun egaf-mesh--active-work-context (app)
  "Inspect visible windows beside APP to highlight active terminal/tab rows."
  (let* ((mesh-buf (egaf-app-buffer app))
         (mesh-win (and (buffer-live-p mesh-buf) (get-buffer-window mesh-buf)))
         (frame (or (and (window-live-p mesh-win) (window-frame mesh-win))
                    (selected-frame)))
         (tab-ids nil)
         (urls nil)
         (pty-keys nil)
         (pty-cwds nil)
         (dired-nodes nil))
    (dolist (b (buffer-list))
      (when (and (buffer-live-p b)
                 (eq (buffer-local-value 'major-mode b) 'egfx-mesh-term-mode))
        (with-current-buffer b
          (when (and (bound-and-true-p egfx-mesh-term--node)
                     (bound-and-true-p egfx-mesh-term--pty-id)
                     (stringp (bound-and-true-p egfx-mesh-term--cwd))
                     (not (string-empty-p egfx-mesh-term--cwd)))
            (push (cons (format "%s:%s"
                                egfx-mesh-term--node
                                egfx-mesh-term--pty-id)
                        egfx-mesh-term--cwd)
                  pty-cwds)))))
    (dolist (w (window-list frame 'no-minibuf))
      (unless (eq w mesh-win)
        (with-current-buffer (window-buffer w)
          (cond
           ((derived-mode-p 'egfx-browser-mode)
            (when-let* ((tid (bound-and-true-p egfx-browser--tab-id)))
              (push tid tab-ids))
            (when-let* ((u (bound-and-true-p egfx-browser--url)))
              (push u urls)))
           ((derived-mode-p 'egfx-mesh-term-mode)
            (when (and (bound-and-true-p egfx-mesh-term--node)
                       (bound-and-true-p egfx-mesh-term--pty-id))
              (push (format "%s:%s"
                            egfx-mesh-term--node
                            egfx-mesh-term--pty-id)
                    pty-keys)))
           ((derived-mode-p 'dired-mode)
            (if (string-match "\\`/mesh:\\([^:/]+\\):" (or default-directory ""))
                (push (match-string 1 default-directory) dired-nodes)
              (push "local" dired-nodes)))))))
    (list :tab-ids tab-ids :urls urls :pty-keys pty-keys
          :pty-cwds pty-cwds :dired-nodes dired-nodes)))

;; ---------------------------------------------------------------------------
;; Node Helpers & Action Handlers
;; ---------------------------------------------------------------------------

(defun egaf-mesh--node-host-key (nd)
  "Return canonical RPC host key (`\"local\"' or remote hostname) for ND."
  (if (equal (plist-get nd :role) "local")
      "local"
    (or (plist-get nd :name) "local")))

(defun egaf-mesh--node-display-name (nd)
  "Return concise display name for machine ND."
  (if (equal (plist-get nd :role) "local")
      "This Mac"
    (or (plist-get nd :name) "Remote")))

(defun egaf-mesh--node-online-p (nd)
  "Return non-nil when machine ND has a healthy RPC connection."
  (if (plist-member nd :online-p)
      (plist-get nd :online-p)
    (not (member (plist-get nd :link-state)
                 '("offline" "degraded" "error" "connecting")))))

(defun egaf-mesh--waiting-count-for-host (inbox host-key)
  "Count waiting attention items in INBOX belonging to HOST-KEY."
  (cl-count-if (lambda (it)
                 (equal (or (plist-get it :node) "local") host-key))
               inbox))

(defun egaf-mesh--node-dot-color (nd wait-n tk)
  "Return status dot color for machine ND and waiting count WAIT-N."
  (cond
   ((equal (plist-get nd :link-state) "connecting") (egaf-mesh--tok tk :dot-warn))
   ((not (egaf-mesh--node-online-p nd))             (egaf-mesh--tok tk :dot-err))
   ((> wait-n 0)                                    (egaf-mesh--tok tk :dot-warn))
   (t                                               (egaf-mesh--tok tk :dot-ok))))

(defun egaf-mesh--selected-node (app nodes)
  "Resolve currently selected machine plist from APP state and NODES."
  (let* ((sel (egaf-get app :selected-node nil))
         (cur (egfx-mesh-current-node)))
    (or (and sel (cl-find-if (lambda (n)
                               (or (equal (plist-get n :id) sel)
                                   (equal (egaf-mesh--node-host-key n) sel)))
                             nodes))
        (cl-find-if (lambda (n)
                      (equal (egaf-mesh--node-host-key n) cur))
                    nodes)
        (cl-find-if (lambda (n) (not (equal (plist-get n :role) "local"))) nodes)
        (car nodes))))

(defun egaf-mesh--select-machine (app nd)
  "Select machine ND, close top sheets, and sync active browser/EGAF target."
  (let ((hkey (egaf-mesh--node-host-key nd)))
    (egfx-mesh-set-active-node hkey)
    (egaf-batch
      (egaf-set app :selected-node (plist-get nd :id))
      (egaf-set app :fleet-open nil)
      (egaf-set app :add-open nil)
      (egaf-set app :show-all-services nil))))

(defun egaf-mesh--toggle-add-form (app &optional force-open)
  "Open or close the in-panel graphical Add Machine form sheet on APP."
  (let* ((was-open (egaf-untracked (egaf-get app :add-open nil)))
         (want-open (if (eq force-open 'close) nil
                      (if force-open t (not was-open))))
         (ssh-ents (when want-open
                     (ignore-errors (egfx-mesh-ssh-config-entries)))))
    (egaf-batch
      (egaf-set app :add-open want-open)
      (when want-open
        (egaf-set app :fleet-open nil)
        (egaf-set app :add-ssh-open nil)
        (egaf-set app :ssh-entries ssh-ents)))
    (when want-open
      (run-at-time 0 nil
                   (lambda ()
                     (when (egaf-live-p app)
                       (ignore-errors (egaf-focus app 'mesh-add-host))))))))

(defun egaf-mesh--assemble-connect-target (host user port &optional ssh-entries)
  "Build normalized SSH/Mesh endpoint from form HOST, USER, and PORT."
  (let* ((h (string-trim (or host "")))
         (u (string-trim (or user "")))
         (p (string-trim (or port "")))
         (non-def-port (and (not (string-empty-p p)) (not (equal p "22"))))
         (matched (cl-find-if (lambda (e) (equal (plist-get e :alias) h))
                              ssh-entries)))
    (cond
     ((string-empty-p h) nil)
     ((string-match-p "@" h)
      (if (and non-def-port (not (string-match-p ":[0-9]+\\'" h)))
          (format "%s:%s" h p)
        h))
     ((and matched
           (or (string-empty-p u)
               (equal u (or (user-login-name) ""))
               (equal u (plist-get matched :user)))
           (or (not non-def-port)
               (equal p (plist-get matched :port))))
      ;; Preserve full `~/.ssh/config' stanza (ProxyJump, IdentityFile, etc.)
      h)
     (t
      (let ((base (if (string-empty-p u) h (format "%s@%s" u h))))
        (if (and non-def-port (not (string-match-p ":[0-9]+\\'" h)))
            (format "%s:%s" base p)
          base))))))

(defun egaf-mesh--connect-target (app target)
  "Execute zero-touch async Mesh onboarding and connection for TARGET."
  (let ((host (string-trim (or target ""))))
    (unless (string-empty-p host)
      (egaf-batch
        (egaf-set app :connecting-host host)
        (egaf-set app :selected-node host)
        (egaf-set app :add-open nil)
        (egaf-set app :add-host "")
        (egaf-set app :fleet-open nil))
      (egaf-ui-notify
       app (format "Connecting %s (auto-deploying Mesh peer)..." host)
       :variant 'info)
      (egfx-mesh-connect-async
       host "split"
       (lambda (real-host _res)
         (when (egaf-live-p app)
           (egaf-batch
             (egaf-set app :connecting-host nil)
             (egaf-set app :selected-node real-host))
           (egaf-mesh-refresh)
           (egaf-ui-notify app (format "Connected to %s" real-host)
                        :variant 'success)))
       (lambda (err-msg)
         (when (egaf-live-p app)
           (egaf-set app :connecting-host nil)
           (egaf-mesh-refresh)
           (egaf-ui-notify app (format "%s: %s" host err-msg)
                        :variant 'danger)))))))

(defun egaf-mesh--submit-add-form (app)
  "Validate in-panel Add Machine fields and initiate zero-touch connection."
  (let* ((h (egaf-untracked (egaf-get app :add-host "")))
         (u (egaf-untracked (egaf-get app :add-user "")))
         (p (egaf-untracked (egaf-get app :add-port "22")))
         (ents (egaf-untracked (egaf-get app :ssh-entries nil)))
         (target (egaf-mesh--assemble-connect-target h u p ents)))
    (if (null target)
        (progn
          (egaf-ui-notify app "Enter a host name or IP address" :variant 'warning)
          (ignore-errors (egaf-focus app 'mesh-add-host)))
      (egaf-mesh--connect-target app target))))

(defun egaf-mesh--prompt-and-connect (app)
  "Open the in-panel graphical Add Machine form on APP."
  (egaf-mesh--toggle-add-form app t))

(defun egaf-mesh--reconnect-machine (app host)
  "Reconnect remote HOST asynchronously."
  (egaf-set app :connecting-host host)
  (egaf-ui-notify app (format "Reconnecting %s..." host) :variant 'info)
  (egfx-mesh-connect-async
   host "split"
   (lambda (real-host _res)
     (when (egaf-live-p app)
       (egaf-batch
         (egaf-set app :connecting-host nil)
         (egaf-set app :selected-node real-host))
       (egaf-mesh-refresh)
       (egaf-ui-notify app (format "Connected to %s" real-host) :variant 'success)))
   (lambda (err-msg)
     (when (egaf-live-p app)
       (egaf-set app :connecting-host nil)
       (egaf-mesh-refresh)
       (egaf-ui-notify app (format "%s: %s" host err-msg) :variant 'danger)))))

(defun egaf-mesh--disconnect-machine (app host)
  "Disconnect remote HOST cleanly and switch back to `local'."
  (egaf-mesh--defer
   (lambda ()
     (ignore-errors (egfx-mesh-disconnect host))
     (when (egaf-live-p app)
       (egaf-set app :selected-node "local")
       (egaf-mesh-refresh)
       (egaf-ui-notify app (format "Disconnected %s" host) :variant 'info)))))

(defun egaf-mesh--next-pty-name (prefix host-ptys)
  "Pick next unused `<PREFIX>-N' identifier on HOST-PTYS."
  (let ((used (mapcar (lambda (p) (or (plist-get p :pty-id) "")) host-ptys))
        (idx 1)
        (picked nil))
    (while (null picked)
      (let ((cand (format "%s-%d" prefix idx)))
        (if (member cand used)
            (setq idx (1+ idx))
          (setq picked cand))))
    picked))

(defun egaf-mesh--spawn-new-terminal (app hkey host-ptys)
  "Spawn a new persistent 120 FPS GPU shell on HKEY in adjacent work pane."
  (let* ((sid (egaf-mesh--next-pty-name "sh" host-ptys))
         (cwd (or (cl-loop for p in host-ptys
                           for d = (plist-get p :cwd)
                           when (and (stringp d) (not (string-empty-p d)))
                           return d)
                  "~")))
    (egaf-mesh--open-in-work-pane
     app
     (lambda ()
       (egfx-mesh-set-active-node hkey)
       (egfx-mesh-open-pty hkey sid sid nil cwd nil)))))

(defun egaf-mesh--open-host-dired (app hkey host-ptys)
  "Open native Emacs `Dired' on `/mesh:<HKEY>:<cwd>' in adjacent work pane."
  (let ((cwd (or (cl-loop for p in host-ptys
                          for d = (plist-get p :cwd)
                          when (and (stringp d) (not (string-empty-p d)))
                          return d)
                 "~")))
    (egaf-mesh--open-in-work-pane
     app
     (lambda ()
       (egfx-mesh-set-active-node hkey)
       (egfx-mesh-dired hkey cwd)))))

(defun egaf-mesh--short-domain (url)
  "Return concise `host[:port]/path' summary of URL."
  (let ((s (replace-regexp-in-string "\\`https?://" "" (or url ""))))
    (if (> (length s) 46)
        (concat (substring s 0 43) "...")
      s)))

(defun egaf-mesh--focus-host-tab (app wt hkey)
  "Focus or open browser tab plist WT for HKEY in adjacent work pane."
  (egaf-mesh--open-in-work-pane
   app
   (lambda ()
     (unless (functionp egfx-mesh-focus-tab-function)
       (require 'egfx-browser nil t))
     (if (functionp egfx-mesh-focus-tab-function)
         (funcall egfx-mesh-focus-tab-function
                  (plist-get wt :tab-id)
                  (plist-get wt :session-id)
                  (plist-get wt :url))
       (funcall egfx-mesh-open-url-function
                (plist-get wt :url) hkey)))))

(defun egaf-mesh--close-host-tab (app wt)
  "Close browser tab WT `1:1' across live Emacs windows and SQLite store."
  (unless (functionp egfx-mesh-close-tab-function)
    (require 'egfx-browser nil t))
  (if (functionp egfx-mesh-close-tab-function)
      (funcall egfx-mesh-close-tab-function
               (plist-get wt :tab-id)
               (plist-get wt :session-id))
    (ignore-errors
      (egfx-mesh-rpc-async
       "tab.close"
       `(("tab_id" . ,(or (plist-get wt :tab-id) ""))
         ("session_id" . ,(or (plist-get wt :session-id) "default"))))))
  (run-at-time 0.05 nil #'egaf-mesh-refresh (egaf-app-buffer app)))

(defun egaf-mesh--http-ports (nd)
  "Filter ND `:ports' down strictly to verified HTTP or web dev ports."
  (let ((known-http '(80 443 3000 3001 4173 4200 4321 5000 5173 5174
                      6006 7860 8000 8004 8080 8081 8088 8384 8888 9000)))
    (cl-remove-if-not
     (lambda (p)
       (let ((pt (alist-get 'port p))
             (hv (alist-get 'http_verified p))
             (proc (downcase (or (alist-get 'process p) ""))))
         (and (integerp pt) (> pt 0)
              (not (member proc '("postgres" "mysqld" "redis-server" "sshd"
                                  "findersyn" "ardagent" "rapportd" "cupsd")))
              (or hv (memq pt known-http)))))
     (plist-get nd :ports))))

(defun egaf-mesh--open-host-web (app host &optional port)
  "Open or focus `egfx-browser' for HOST (or `localhost:PORT') in work pane."
  (egaf-mesh--open-in-work-pane
   app
   (lambda ()
     (unless (fboundp 'egfx-browser-open)
       (require 'egfx-browser nil t))
     (let* ((target (if (or (null host) (string-empty-p host)) "local" host))
            (snap (egaf-untracked (egaf-get app :snapshot)))
            (local-p (equal target "local"))
            (exp-ws (if local-p "default" (format "remote:%s" (downcase target))))
            (htabs (cl-remove-if-not
                    (lambda (wt)
                      (equal (downcase (or (plist-get wt :workspace) "default"))
                             exp-ws))
                    (plist-get snap :web-tabs)))
            (nd (cl-find-if (lambda (n)
                              (equal (egaf-mesh--node-host-key n) target))
                            (plist-get snap :nodes)))
            (top-port (and nd (alist-get 'port (car (egaf-mesh--http-ports nd))))))
       (egfx-mesh-set-active-node target)
       (cond
        ((integerp port)
         (funcall egfx-mesh-open-url-function
                  (format "http://localhost:%d" port)
                  target))
        (htabs
         (let ((wt (car htabs)))
           (if (functionp egfx-mesh-focus-tab-function)
               (funcall egfx-mesh-focus-tab-function
                        (plist-get wt :tab-id)
                        (plist-get wt :session-id)
                        (plist-get wt :url))
             (funcall egfx-mesh-open-url-function
                      (plist-get wt :url) target))))
        ((integerp top-port)
         (funcall egfx-mesh-open-url-function
                  (format "http://localhost:%d" top-port)
                  target))
        (t
         (funcall egfx-mesh-open-url-function
                  "https://www.bing.com"
                  target)))))))

(defun egaf-mesh--prompt-open-url (app host)
  "Prompt asynchronously for a URL or search query on HOST's browser."
  (egaf-mesh--defer
   (lambda ()
     (when (egaf-live-p app)
       (condition-case nil
           (let* ((target (if (or (null host) (string-empty-p host)) "local" host))
                  (raw (string-trim
                        (read-string
                         (format "Open URL or search [%s]: "
                                 (if (equal target "local") "This Mac" target))))))
             (unless (string-empty-p raw)
               (let ((url (cond
                           ((string-match-p "\\`https?://" raw) raw)
                           ((string-match-p "\\`localhost\\(:[0-9]+\\)?\\(/\\|\\'\\)" raw)
                            (concat "http://" raw))
                           ((string-match-p "\\`:[0-9]+" raw)
                            (concat "http://localhost" raw))
                           ((and (not (string-match-p "\\s-" raw))
                                 (string-match-p "\\." raw))
                            (concat "https://" raw))
                           (t
                            (concat "https://www.bing.com/search?q="
                                    (url-hexify-string raw))))))
                 (egaf-mesh--open-in-work-pane
                  app
                  (lambda ()
                    (unless (fboundp 'egfx-browser-open)
                      (require 'egfx-browser nil t))
                    (egfx-mesh-set-active-node target)
                    (funcall egfx-mesh-open-url-function url target))))))
         (quit nil))))))

;; ---------------------------------------------------------------------------
;; Machine Switcher (Inline Tiled Grid + Wide Left Rail — Zero Horizontal Scroll)
;; ---------------------------------------------------------------------------

(defun egaf-mesh--render-compact-header (app nd nodes inbox tk)
  "Render top host switcher bar for Sidebar / narrow view (`240px–819px')."
  (let* ((is-sb (egaf-mesh--sidebar-app-p app))
         (fleet-open (egaf-get app :fleet-open nil))
         (hkey (egaf-mesh--node-host-key nd))
         (dname (egaf-mesh--node-display-name nd))
         (wait-n (egaf-mesh--waiting-count-for-host inbox hkey))
         (dot-c (egaf-mesh--node-dot-color nd wait-n tk))
         (rtt (plist-get nd :rtt-str))
         (extra-hosts (max 0 (1- (length nodes)))))
    (egaf-hstack
     :id 'mesh-compact-bar :width 'fill :height 42.0 :padding '(0 10) :gap 4.0
     :align 'center :justify 'between
     :bg (egaf-mesh--tok tk :rail)
     :border-bottom (list 1.0 (egaf-mesh--tok tk :border))
     ;; Recessed host switcher pill
     (egaf-box
      :id 'mesh-btn-fleet-toggle :flex 1.0 :height 28.0 :padding '(0 8)
      :radius 5.0 :direction 'row :gap 6.0 :align 'center :justify 'between
      :overflow 'hidden :cursor 'hand
      :bg (if fleet-open
              (egaf-mesh--tok tk :selected)
            (egaf-mesh--tok tk :surface))
      :border (list 1.0 (if fleet-open
                            (egaf-mesh--tok tk :accent)
                          (egaf-mesh--tok tk :border)))
      :hover (list :bg (egaf-mesh--tok tk :hover))
      :tooltip "Switch host or view connected machines (f / TAB)"
      :on-click (lambda (_e)
                  (egaf-batch
                    (egaf-set app :add-open nil)
                    (egaf-update app :fleet-open #'not)))
      (egaf-hstack :flex 1.0 :gap 6.0 :align 'center :overflow 'hidden
        (egaf-mesh--dot dot-c)
        (egaf-text dname :size 12.0 :weight 'semibold
                   :color (egaf-mesh--tok tk :text) :ellipsis t)
        (when (and (stringp rtt)
                   (not (member rtt '("local" "0ms" "0 ms" ""))))
          (egaf-text rtt :size 10.5 :font "tabular"
                     :color (egaf-mesh--tok tk :text-3) :ellipsis nil)))
      (egaf-text (if (> extra-hosts 0)
                     (format "%s%d ▾" (if fleet-open "" "+") extra-hosts)
                   "▾")
                 :size 10.5 :font "tabular"
                 :color (egaf-mesh--tok tk :text-3) :ellipsis nil))
     ;; Quiet chrome icon cluster (+ connect, flip L/R, expand/dock, theme)
     (egaf-hstack :no-stretch t :flex-shrink 0.0 :gap 1.0 :align 'center
       (egaf-mesh--chrome-icon
        "+" tk :id 'mesh-btn-connect
        :active (egaf-get app :add-open nil)
        :tooltip "Add new remote machine (c)"
        :on-click (lambda (_e) (egaf-mesh--toggle-add-form app)))
       (when is-sb
         (egaf-mesh--chrome-icon
          "⇄" tk :id 'mesh-btn-flip
          :tooltip "Flip sidebar Left / Right (L)"
          :on-click (lambda (_e) (egaf-mesh-sidebar-flip))))
       (egaf-mesh--chrome-icon
        (if is-sb "⤢" "◧") tk
        :id (if is-sb 'mesh-btn-expand 'mesh-btn-dock)
        :tooltip (if is-sb "Expand to full window (S)" "Dock as sidebar (S)")
        :on-click (lambda (_e) (egaf-mesh--toggle-dock-or-expand app)))
       (egaf-ui-appearance-button
        :app app :id 'mesh-btn-appearance :compact t :radius 4.0
        :on-open-settings (lambda ()
                            (egaf-ui-preferences-open
                             app :title "Mesh 工作台偏好设置")))
       (let ((th (egaf-get app :theme 'emacs)))
         (egaf-mesh--chrome-icon
          "" tk :id 'mesh-btn-theme
          :icon (egaf-theme-icon th)
          :tooltip (format "切换主题：%s (t)" (egaf-theme-label th))
          :on-click (lambda (_e) (egaf-cycle-palette app))))))))

(defun egaf-mesh--render-host-card (app nd sel-id inbox tk)
  "Render one tiled machine card inside the expandable host switcher grid."
  (let* ((nid (plist-get nd :id))
         (slug (or (plist-get nd :slug) nid))
         (cid (intern (format "mesh-card-%s" slug)))
         (selected (equal nid sel-id))
         (hkey (egaf-mesh--node-host-key nd))
         (dname (egaf-mesh--node-display-name nd))
         (online-p (egaf-mesh--node-online-p nd))
         (wait-n (egaf-mesh--waiting-count-for-host inbox hkey))
         (dot-c (egaf-mesh--node-dot-color nd wait-n tk))
         (meta (if online-p
                   (if (equal hkey "local")
                       (format "Local · CPU %.0f%%" (or (plist-get nd :cpu) 0.0))
                     (format "%s %s · CPU %.0f%%"
                             (or (plist-get nd :link-label) "P2P")
                             (or (plist-get nd :rtt-str) "")
                             (or (plist-get nd :cpu) 0.0)))
                 (or (and (not (string-empty-p (or (plist-get nd :last-error) "")))
                          (plist-get nd :last-error))
                     "Offline"))))
    (egaf-box
     :key cid :id cid :width 'fill :padding '(7 10) :radius 6.0
     :direction 'row :gap 8.0 :align 'center :justify 'between
     :overflow 'hidden :cursor 'hand
     :bg (if selected
             (egaf-mesh--tok tk :selected)
           (egaf-mesh--tok tk :surface))
     :border (list 1.0 (if selected
                           (egaf-mesh--tok tk :accent)
                         (egaf-mesh--tok tk :border)))
     :hover (list :bg (egaf-mesh--tok tk :hover))
     :on-click (lambda (_e) (egaf-mesh--select-machine app nd))
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
         (egaf-mesh--dot dot-c)
         (egaf-text dname :size 12.0 :weight 'semibold
                    :color (egaf-mesh--tok tk :text) :ellipsis t))
       (egaf-text meta :size 10.5 :font "tabular"
                  :color (if online-p
                             (egaf-mesh--tok tk :text-3)
                           (egaf-mesh--tok tk :dot-err))
                  :ellipsis t))
     (unless (equal hkey "local")
       (if (not online-p)
           (egaf-mesh--pill-btn
            "Retry" tk :tone 'warn
            :on-click (lambda (ev)
                        (egaf-stop-propagation ev)
                        (egaf-mesh--reconnect-machine app hkey)))
         (egaf-mesh--close-btn
          tk (intern (format "mesh-disc-%s" slug))
          (lambda (ev)
            (egaf-stop-propagation ev)
            (egaf-mesh--disconnect-machine app hkey))
          (format "Disconnect %s" dname)))))))

(defun egaf-mesh--render-host-grid (app nodes sel-id inbox vw tk)
  "Render expandable 1/2/3-column machine grid with zero horizontal scroll."
  (let* ((cols (cond ((>= vw 720.0) 3)
                     ((>= vw 440.0) 2)
                     (t 1)))
         (cards (mapcar (lambda (n)
                          (egaf-mesh--render-host-card app n sel-id inbox tk))
                        nodes)))
    (egaf-vstack
     :key 'mesh-host-sheet :width 'fill :padding '(8 10) :gap 6.0
     :bg (egaf-mesh--tok tk :rail)
     :border-bottom (list 1.0 (egaf-mesh--tok tk :border))
     (if (= cols 1)
         (apply #'egaf-vstack :width 'fill :gap 5.0 cards)
       (apply #'egaf-grid
              :width 'fill :gap 6.0
              :cols (make-list cols '(:fr 1))
              cards)))))

(defun egaf-mesh--render-left-rail (app nodes sel-id inbox tk)
  "Render `212px' left machine rail for wide full-window view (`>= 820px')."
  (egaf-vstack
   :id 'mesh-left-rail :no-stretch t :flex-shrink 0.0
   :width 212.0 :height 'fill
   :bg (egaf-mesh--tok tk :rail)
   :border-right (list 1.0 (egaf-mesh--tok tk :border))
   (egaf-hstack :width 'fill :height 42.0 :padding '(0 12)
                :align 'center :justify 'between
                :border-bottom (list 1.0 (egaf-mesh--tok tk :divider))
     (egaf-text "Machines" :size 11.5 :weight 'semibold
                :color (egaf-mesh--tok tk :text-2) :ellipsis t)
     (egaf-mesh--pill-btn
      "+ Add" tk :id 'mesh-btn-connect :tone 'accent
      :tooltip "Add new remote machine (c)"
      :on-click (lambda (_e) (egaf-mesh--toggle-add-form app))))
   (egaf-scroll
    :id 'mesh-rail-scroll :width 'fill :flex 1.0 :padding '(8 8)
    (apply
     #'egaf-vstack :width 'fill :gap 3.0
     (mapcar
      (lambda (nd)
        (let* ((nid (plist-get nd :id))
               (slug (or (plist-get nd :slug) nid))
               (rid (intern (format "mesh-rail-%s" slug)))
               (selected (equal nid sel-id))
               (hkey (egaf-mesh--node-host-key nd))
               (dname (egaf-mesh--node-display-name nd))
               (online-p (egaf-mesh--node-online-p nd))
               (wait-n (egaf-mesh--waiting-count-for-host inbox hkey))
               (dot-c (egaf-mesh--node-dot-color nd wait-n tk))
               (sub (cond ((not online-p) "offline")
                          ((equal hkey "local") "Local")
                          (t (format "%s · %s"
                                     (or (plist-get nd :link-label) "P2P")
                                     (or (plist-get nd :rtt-str) ""))))))
          (egaf-box
           :key rid :id rid :width 'fill :padding '(7 9) :radius 5.0
           :direction 'row :gap 8.0 :align 'center :justify 'between
           :overflow 'hidden :cursor 'hand
           :bg (if selected (egaf-mesh--tok tk :selected) "#00000000")
           :border (when selected (list 1.0 (egaf-mesh--tok tk :accent)))
           :hover (unless selected (list :bg (egaf-mesh--tok tk :hover)))
           :on-click (lambda (_e) (egaf-mesh--select-machine app nd))
           (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
             (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
               (egaf-mesh--dot dot-c)
               (egaf-text dname :size 12.0
                          :weight (if selected 'semibold 'medium)
                          :color (egaf-mesh--tok tk :text) :ellipsis t))
             (egaf-text sub :size 10.5 :font "tabular"
                        :color (egaf-mesh--tok tk :text-3) :ellipsis t))
           (when (and (not (equal hkey "local")) selected)
             (egaf-mesh--close-btn
              tk (intern (format "mesh-rail-disc-%s" slug))
              (lambda (ev)
                (egaf-stop-propagation ev)
                (egaf-mesh--disconnect-machine app hkey))
              (format "Disconnect %s" dname))))))
      nodes)))
   (egaf-hstack :width 'fill :height 34.0 :padding '(0 10)
                :align 'center :justify 'between
                :border-top (list 1.0 (egaf-mesh--tok tk :divider))
     (egaf-text "TAB switch host" :size 10.5
                :color (egaf-mesh--tok tk :text-3) :ellipsis t)
     (egaf-hstack :no-stretch t :flex-shrink 0.0 :gap 2.0 :align 'center
       (egaf-mesh--chrome-icon
        "◧" tk :id 'mesh-btn-dock
        :tooltip "Dock as sidebar (S)"
        :on-click (lambda (_e) (egaf-mesh--toggle-dock-or-expand app)))
       (egaf-ui-appearance-button
        :app app :id 'mesh-btn-appearance :compact t :radius 4.0
        :on-open-settings (lambda ()
                            (egaf-ui-preferences-open
                             app :title "Mesh 工作台偏好设置")))
       (let ((th (egaf-get app :theme 'emacs)))
         (egaf-mesh--chrome-icon
          "" tk :id 'mesh-btn-theme
          :icon (egaf-theme-icon th)
          :tooltip (format "切换主题：%s (t)" (egaf-theme-label th))
          :on-click (lambda (_e) (egaf-cycle-palette app))))
       (egaf-mesh--chrome-icon
        "" tk :id 'mesh-btn-prefs
        :icon 'settings
        :tooltip "偏好设置 (,)"
        :on-click (lambda (_e)
                    (egaf-ui-preferences-open
                     app :title "Mesh 工作台偏好设置")))))))

;; ---------------------------------------------------------------------------
;; Selected Machine Body: `+ Terminal | Dired | + Web` + `Terminals | Services | Pages`
;; ---------------------------------------------------------------------------

(defun egaf-mesh--short-cwd (path)
  "Abbreviate remote or local home prefix in PATH (`/home/u/x' -> `~/x')."
  (let ((p (string-trim (or path "~"))))
    (cond
     ((string-empty-p p) "~")
     ((string-match "\\`/\\(?:home\\|Users\\)/[^/]+\\(/.*\\|\\'\\)" p)
      (let ((rest (match-string 1 p)))
        (if (or (null rest) (string-empty-p rest)) "~" (concat "~" rest))))
     ((string-match "\\`/root\\(/.*\\|\\'\\)" p)
      (let ((rest (match-string 1 p)))
        (if (or (null rest) (string-empty-p rest)) "~" (concat "~" rest))))
     (t p))))

(defun egaf-mesh--render-pty-row (app p inbox active-ptys live-cwds tk compact-p)
  "Render one unified persistent Terminal / CLI AI row."
  (let* ((nd (or (plist-get p :node) "local"))
         (pid-id (or (plist-get p :pty-id) ""))
         (lbl (or (plist-get p :label) pid-id))
         (fg (or (plist-get p :fg-process) ""))
         (title (if (and (not (string-empty-p fg))
                         (not (equal (downcase fg) (downcase lbl)))
                         (not (member fg '("zsh" "bash" "sh" "fish" "-zsh" "-bash"))))
                    (format "%s · %s" lbl fg)
                  lbl))
         (pkey (format "%s:%s" nd pid-id))
         (cwd (or (cdr (assoc pkey live-cwds))
                  (plist-get p :cwd)
                  "~"))
         (wait-p (plist-get p :waiting))
         (alive-p (plist-get p :alive))
         (summary (string-trim (or (plist-get p :summary) "")))
         (active-p (member pkey active-ptys))
         (ib-item (and wait-p
                       (cl-find-if (lambda (it)
                                     (and (equal (plist-get it :node) nd)
                                          (equal (plist-get it :target-id) pid-id)))
                                   inbox)))
         (dot-c (cond (wait-p  (egaf-mesh--tok tk :dot-warn))
                      (alive-p (egaf-mesh--tok tk :dot-ok))
                      (t       (egaf-mesh--tok tk :text-3))))
         (sub (if (and wait-p (not (string-empty-p summary)))
                  summary
                (egaf-mesh--short-cwd cwd)))
         (hpad (if compact-p '(7 10) '(8 12))))
    (egaf-box
     :key (intern (format "mesh-pty-row-%s-%s" nd pid-id))
     :width 'fill :padding hpad :gap 8.0
     :direction 'row :align 'center :justify 'between
     :overflow 'hidden :cursor 'hand
     :bg (if active-p (egaf-mesh--tok tk :selected) "#00000000")
     :border-left (when active-p (list 2.0 (egaf-mesh--tok tk :accent)))
     :hover (unless active-p (list :bg (egaf-mesh--tok tk :hover)))
     :on-click (lambda (_e)
                 (egaf-mesh--open-in-work-pane
                  app (lambda ()
                        (egfx-mesh-set-active-node nd)
                        (egfx-mesh-open-pty nd pid-id lbl nil cwd
                                            (plist-get p :is-agent)))))
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
         (egaf-mesh--dot dot-c)
         (egaf-text title :size 12.0 :weight 'medium
                    :color (egaf-mesh--tok tk :text) :ellipsis t))
       (egaf-text sub :size 10.5 :font "tabular"
                  :color (if wait-p
                             (egaf-mesh--tok tk :dot-warn)
                           (egaf-mesh--tok tk :text-3))
                  :ellipsis t))
     (egaf-hstack :no-stretch t :flex-shrink 0.0 :gap 4.0 :align 'center
       (when (and ib-item (equal (plist-get ib-item :kind) "approval"))
         (egaf-mesh--pill-btn
          "Approve" tk :id 'mesh-btn-approve :tone 'ok
          :tooltip "Send `y' approval"
          :on-click (lambda (ev)
                      (egaf-stop-propagation ev)
                      (egaf-mesh--run-inbox-action-async
                       (plist-get ib-item :id) "approve"
                       (lambda () (egaf-mesh-refresh))))))
       (egaf-mesh--close-btn
        tk (intern (format "mesh-kill-pty-%s" pid-id))
        (lambda (ev)
          (egaf-stop-propagation ev)
          (egaf-mesh--kill-pty-async
           nd pid-id (lambda () (egaf-mesh-refresh))))
        (format "Kill terminal %s" lbl))))))

(defun egaf-mesh--render-service-row (app hkey p tk compact-p)
  "Render one verified HTTP service row for HKEY."
  (let* ((pt (or (alist-get 'port p) 0))
         (proc (string-trim (or (alist-get 'process p) "")))
         (ttl (string-trim (or (alist-get 'title p) "")))
         (mounted (alist-get 'mounted_local_port p))
         (mounted-p (and (integerp mounted) (> mounted 0)))
         (local-p (equal hkey "local"))
         (main-lbl (cond ((not (string-empty-p ttl)) ttl)
                         ((not (string-empty-p proc)) proc)
                         (t (format "HTTP :%d" pt))))
         (sub-lbl (cond ((and (not (string-empty-p ttl))
                              (not (string-empty-p proc)))
                         (format ":%d · %s" pt proc))
                        (t (format "localhost:%d" pt))))
         (row-id (intern (format "mesh-open-port-%d" pt)))
         (hpad (if compact-p '(7 10) '(8 12))))
    (egaf-box
     :key row-id :id row-id
     :width 'fill :padding hpad :gap 8.0
     :direction 'row :align 'center :justify 'between
     :overflow 'hidden :cursor 'hand
     :hover (list :bg (egaf-mesh--tok tk :hover))
     :on-click (lambda (_e) (egaf-mesh--open-host-web app hkey pt))
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-text main-lbl :size 12.0 :weight 'medium
                  :color (egaf-mesh--tok tk :text) :ellipsis t)
       (egaf-text sub-lbl :size 10.5 :font "tabular"
                  :color (egaf-mesh--tok tk :text-3) :ellipsis t))
     (unless local-p
       (egaf-mesh--pill-btn
        (if mounted-p (format "127.0.0.1:%d" mounted) "Local")
        tk
        :id (intern (format "mesh-mount-port-%d" pt))
        :tone (when mounted-p 'ok)
        :tooltip (if mounted-p
                     "Unmount local 127.0.0.1 P2P port forward"
                   (format "Forward %s:%d to local 127.0.0.1:%d" hkey pt pt))
        :on-click (lambda (ev)
                    (egaf-stop-propagation ev)
                    (egaf-mesh--toggle-mount-port-async
                     hkey pt mounted-p
                     (lambda (_r) (egaf-mesh-refresh))
                     (lambda (err)
                       (when (egaf-live-p app)
                         (egaf-ui-notify app err :variant 'danger))))))))))

(defun egaf-mesh--render-page-row (app hkey wt active-tids active-urls tk compact-p)
  "Render one `1:1'-synced live browser tab row."
  (let* ((tid (or (plist-get wt :tab-id) (plist-get wt :id) ""))
         (ttl (or (plist-get wt :title) "Untitled"))
         (url (or (plist-get wt :url) ""))
         (active-p (or (and (not (string-empty-p tid))
                            (member tid active-tids))
                       (and (not (string-empty-p url))
                            (member url active-urls))))
         (hpad (if compact-p '(7 10) '(8 12))))
    (egaf-box
     :key (intern (format "mesh-tab-row-%s" tid))
     :width 'fill :padding hpad :gap 8.0
     :direction 'row :align 'center :justify 'between
     :overflow 'hidden :cursor 'hand
     :bg (if active-p (egaf-mesh--tok tk :selected) "#00000000")
     :border-left (when active-p (list 2.0 (egaf-mesh--tok tk :accent)))
     :hover (unless active-p (list :bg (egaf-mesh--tok tk :hover)))
     :on-click (lambda (_e) (egaf-mesh--focus-host-tab app wt hkey))
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-text ttl :size 12.0 :weight 'medium
                  :color (egaf-mesh--tok tk :text) :ellipsis t)
       (egaf-text (egaf-mesh--short-domain url) :size 10.5
                  :color (egaf-mesh--tok tk :text-3) :ellipsis t))
     (egaf-mesh--close-btn
      tk (intern (format "mesh-close-tab-%s" tid))
      (lambda (ev)
        (egaf-stop-propagation ev)
        (egaf-mesh--close-host-tab app wt))
      "Close browser tab"))))

(defun egaf-mesh--render-empty-row (text tk compact-p)
  "Render quiet single-line placeholder TEXT when a list has 0 items."
  (egaf-box
   :width 'fill :padding (if compact-p '(8 10) '(10 12))
   (egaf-text text :size 11.0 :color (egaf-mesh--tok tk :text-3) :ellipsis t)))

(defun egaf-mesh--render-machine-pane (app nd snap vw tk compact-p)
  "Render minimalist active machine workbench (`+ Term | Dired | + Web' + 3 lists)."
  (let* ((hkey (egaf-mesh--node-host-key nd))
         (local-p (equal hkey "local"))
         (dname (egaf-mesh--node-display-name nd))
         (online-p (egaf-mesh--node-online-p nd))
         (ptys-all (plist-get snap :ptys))
         (host-ptys (cl-remove-if-not
                     (lambda (p) (equal (or (plist-get p :node) "local") hkey))
                     ptys-all))
         (http-ports (egaf-mesh--http-ports nd))
         (exp-ws (if local-p "default" (format "remote:%s" (downcase hkey))))
         (host-tabs (cl-remove-if-not
                     (lambda (wt)
                       (equal (downcase (or (plist-get wt :workspace) "default"))
                              exp-ws))
                     (plist-get snap :web-tabs)))
         (inbox (plist-get snap :inbox))
         (act-ctx (egaf-mesh--active-work-context app))
         (active-ptys (plist-get act-ctx :pty-keys))
         (active-pty-cwds (plist-get act-ctx :pty-cwds))
         (active-tids (plist-get act-ctx :tab-ids))
         (active-urls (plist-get act-ctx :urls))
         (term-lbl (if (< vw 265.0) "Term" "Terminal"))
         (web-lbl (if (< vw 265.0) "Web" "Browser"))
         (pad (if compact-p '(8 10) '(14 18)))
         (meta-line
          (if online-p
              (format "%s · CPU %.0f%% · %s"
                      (or (plist-get nd :os) "unix")
                      (or (plist-get nd :cpu) 0.0)
                      (or (plist-get nd :mem-str) ""))
            (or (and (not (string-empty-p (or (plist-get nd :last-error) "")))
                     (plist-get nd :last-error))
                "Connection offline"))))
    (egaf-scroll
     :id 'mesh-main-scroll :width 'fill :flex 1.0 :padding pad
     (egaf-vstack :width 'fill :gap (if compact-p 9.0 12.0)
       ;; Machine headline (wide mode) or concise 1-line telemetry strip (sidebar)
       (if (not compact-p)
           (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
             (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
               (egaf-text dname :size 15.0 :weight 'semibold
                          :color (egaf-mesh--tok tk :text) :ellipsis t)
               (egaf-text meta-line :size 11.5 :font "tabular"
                          :color (egaf-mesh--tok tk :text-3) :ellipsis t))
             (when (and (not local-p) (not online-p))
               (egaf-mesh--pill-btn
                "Reconnect" tk :id 'mesh-btn-reconnect :tone 'warn
                :on-click (lambda (_e) (egaf-mesh--reconnect-machine app hkey)))))
         (egaf-hstack :width 'fill :align 'center :justify 'between :gap 6.0
           (egaf-text meta-line :size 10.5 :font "tabular"
                      :color (if online-p
                                 (egaf-mesh--tok tk :text-3)
                               (egaf-mesh--tok tk :dot-err))
                      :ellipsis t)
           (when (and (not local-p) (not online-p))
             (egaf-mesh--pill-btn
              "Reconnect" tk :id 'mesh-btn-reconnect :tone 'warn
              :on-click (lambda (_e) (egaf-mesh--reconnect-machine app hkey))))))

       ;; 3 uniform peer launch actions: `Terminal' | `Dired' | `Browser'
       ;; Active highlight lives exclusively on live items in Terminals / Pages below.
       (egaf-grid
        :id 'mesh-action-bar :width 'fill :gap 6.0
        :cols '((:fr 1) (:fr 1) (:fr 1))
        (egaf-mesh--action-btn
         term-lbl tk :id 'mesh-btn-new-term
         :tooltip "Open a new 120 FPS persistent GPU terminal on this machine"
         :on-click (lambda (_e)
                     (egaf-mesh--spawn-new-terminal app hkey host-ptys)))
        (egaf-mesh--action-btn
         "Dired" tk :id 'mesh-btn-open-dired
         :tooltip "Open native Emacs Dired on this machine (/mesh:<host>:<path>)"
         :on-click (lambda (_e)
                     (egaf-mesh--open-host-dired app hkey host-ptys)))
        (egaf-mesh--action-btn
         web-lbl tk :id 'mesh-btn-open-web
         :tooltip "Open or focus 120 FPS in-Emacs browser for this machine"
         :on-click (lambda (_e)
                     (egaf-mesh--open-host-web app hkey))))

       ;; 1. Terminals (shells + CLI AI agents unified with live fg_process)
       (egaf-mesh--section
        'mesh-sec-terminals "Terminals" (length host-ptys) nil
        (if host-ptys
            (mapcar (lambda (p)
                      (egaf-mesh--render-pty-row
                       app p inbox active-ptys active-pty-cwds tk compact-p))
                    host-ptys)
          (list (egaf-mesh--render-empty-row
                 "No active terminals" tk compact-p)))
        tk compact-p)

       ;; 2. Pages (`1:1' live browser tabs for this machine — always above fold)
       (egaf-mesh--section
        'mesh-sec-pages "Pages" (length host-tabs)
        (egaf-mesh--pill-btn
         "URL" tk :id 'mesh-btn-prompt-url
         :tooltip "Enter URL or search query"
         :on-click (lambda (_e) (egaf-mesh--prompt-open-url app hkey)))
        (if host-tabs
            (mapcar (lambda (wt)
                      (egaf-mesh--render-page-row
                       app hkey wt active-tids active-urls tk compact-p))
                    host-tabs)
          (list (egaf-mesh--render-empty-row
                 "No open browser tabs" tk compact-p)))
        tk compact-p)

       ;; 3. Services (verified HTTP ports; capped at 4 by default with All/Less toggle)
       (when (or http-ports online-p)
         (let* ((svc-total (length http-ports))
                (show-all (egaf-get app :show-all-services nil))
                (shown-ports (if (or show-all (<= svc-total 4))
                                 http-ports
                               (seq-take http-ports 4)))
                (toggle-pill
                 (when (> svc-total 4)
                   (egaf-mesh--pill-btn
                    (if show-all "Less" (format "All %d" svc-total))
                    tk :id 'mesh-btn-toggle-services
                    :tooltip (if show-all
                                 "Collapse to top 4 HTTP services"
                               (format "Show all %d listening HTTP services"
                                       svc-total))
                    :on-click (lambda (_e)
                                (egaf-update app :show-all-services #'not))))))
           (egaf-mesh--section
            'mesh-sec-services "Services" svc-total toggle-pill
            (if shown-ports
                (mapcar (lambda (p)
                          (egaf-mesh--render-service-row
                           app hkey p tk compact-p))
                        shown-ports)
              (list (egaf-mesh--render-empty-row
                     "No HTTP web ports listening" tk compact-p)))
            tk compact-p)))))))

;; ---------------------------------------------------------------------------
;; Root Entry Renderers (`egaf-mesh' & `egaf-mesh-sidebar')
;; ---------------------------------------------------------------------------

(defun egaf-mesh--render-add-sheet (app nodes tk compact-p)
  "Render in-panel graphical Add Machine form with optional SSH config import."
  (let* ((busy (egaf-get app :connecting-host nil))
         (ssh-open (egaf-get app :add-ssh-open nil))
         (live-names (mapcar #'egaf-mesh--node-host-key nodes))
         (ssh-all (egaf-get app :ssh-entries nil))
         (ssh-cands (cl-remove-if
                     (lambda (e) (member (plist-get e :alias) live-names))
                     ssh-all))
         (pad (if compact-p '(10 10) '(14 18))))
    (egaf-vstack
     :key 'mesh-add-sheet :id 'mesh-add-sheet
     :width 'fill :padding pad :gap 8.0
     :bg (egaf-mesh--tok tk :rail)
     :border-bottom (list 1.0 (egaf-mesh--tok tk :border))
     ;; Header
     (egaf-hstack :width 'fill :align 'center :justify 'between :gap 6.0
       (egaf-text "Add Machine" :size 12.0 :weight 'semibold
                  :color (egaf-mesh--tok tk :text) :ellipsis t)
       (egaf-mesh--close-btn
        tk 'mesh-btn-add-close
        (lambda (_e) (egaf-mesh--toggle-add-form app 'close))
        "Close (ESC)"))
     ;; Field 1: Host or IP
     (egaf-ui-input
      app :add-host
      :key 'mesh-add-host-in :id 'mesh-add-host
      :label "Host or IP" :width 'fill
      :placeholder "192.168.1.50 or user@host"
      :on-submit (lambda (_v) (egaf-mesh--submit-add-form app)))
     ;; Field 2 & 3: User + Port (responsive 2-col grid, 0px overflow at 248px)
     (egaf-grid
      :key 'mesh-add-user-port :width 'fill :gap 6.0
      :cols '((:fr 1) 66)
      (egaf-ui-input
       app :add-user
       :key 'mesh-add-user-in :id 'mesh-add-user
       :label "User" :width 'fill
       :placeholder "ubuntu"
       :on-submit (lambda (_v) (egaf-mesh--submit-add-form app)))
      (egaf-ui-input
       app :add-port
       :key 'mesh-add-port-in :id 'mesh-add-port
       :label "Port" :width 'fill
       :placeholder "22"
       :on-submit (lambda (_v) (egaf-mesh--submit-add-form app))))
     ;; Quiet onboarding reassurance
     (egaf-text "Auto-setup · asks password once if needed"
                :size 10.5 :color (egaf-mesh--tok tk :text-3) :ellipsis t)
     ;; Primary Connect + Cancel row
     (egaf-grid
      :key 'mesh-add-actions :width 'fill :gap 6.0
      :cols '((:fr 1) (:fr 1))
      (egaf-mesh--action-btn
       (if busy "Connecting…" "Connect") tk
       :id 'mesh-btn-add-submit :primary t
       :tooltip "Connect and auto-deploy Mesh peer (RET)"
       :on-click (lambda (_e)
                   (unless busy (egaf-mesh--submit-add-form app))))
      (egaf-mesh--action-btn
       "Cancel" tk
       :id 'mesh-btn-add-cancel
       :tooltip "Close Add Machine form (ESC)"
       :on-click (lambda (_e) (egaf-mesh--toggle-add-form app 'close))))
     ;; Optional collapsible `~/.ssh/config' quick-import (unconnected hosts only)
     (when ssh-cands
       (egaf-vstack
        :key 'mesh-add-ssh-sec :width 'fill :gap 4.0
        :padding '(4 0 0 0)
        :border-top (list 1.0 (egaf-mesh--tok tk :divider))
        (egaf-hstack :width 'fill :height 24.0 :align 'center :justify 'between :gap 6.0
          (egaf-text (format "SSH Config (%d)" (length ssh-cands))
                     :size 11.0 :weight 'medium
                     :color (egaf-mesh--tok tk :text-2) :ellipsis t)
          (egaf-mesh--pill-btn
           (if ssh-open "Hide" "Import") tk :id 'mesh-btn-ssh-toggle
           :tooltip "Toggle unconnected machines found in ~/.ssh/config"
           :on-click (lambda (_e) (egaf-update app :add-ssh-open #'not))))
        (when ssh-open
          (egaf-scroll
           :id 'mesh-add-ssh-scroll :width 'fill :max-height 156.0
           (apply
            #'egaf-vstack :width 'fill :gap 3.0
            (mapcar
             (lambda (e)
               (let* ((al (plist-get e :alias))
                      (hn (plist-get e :hostname))
                      (us (plist-get e :user))
                      (pt (plist-get e :port))
                      (sub (cond
                            ((and (not (string-empty-p us))
                                  (not (string-empty-p hn)))
                             (if (and (not (string-empty-p pt)) (not (equal pt "22")))
                                 (format "%s@%s:%s" us hn pt)
                               (format "%s@%s" us hn)))
                            ((not (string-empty-p hn)) hn)
                            (t "~/.ssh/config"))))
                 (egaf-box
                  :key (intern (format "mesh-ssh-row-%s" al))
                  :width 'fill :padding '(5 8) :radius 5.0
                  :direction 'row :gap 6.0 :align 'center :justify 'between
                  :overflow 'hidden :cursor 'hand
                  :bg (egaf-mesh--tok tk :surface)
                  :border (list 1.0 (egaf-mesh--tok tk :border))
                  :hover (list :bg (egaf-mesh--tok tk :hover))
                  :tooltip "Fill form fields from ~/.ssh/config"
                  :on-click (lambda (_ev)
                              (egaf-batch
                                (egaf-set app :add-host al)
                                (when (not (string-empty-p us))
                                  (egaf-set app :add-user us))
                                (egaf-set app :add-port (if (string-empty-p pt) "22" pt))))
                  (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                    (egaf-text al :size 11.5 :weight 'medium
                               :color (egaf-mesh--tok tk :text) :ellipsis t)
                    (egaf-text sub :size 10.0 :font "tabular"
                               :color (egaf-mesh--tok tk :text-3) :ellipsis t))
                  (egaf-mesh--pill-btn
                   "Connect" tk :tone 'accent
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-mesh--connect-target app al))))))
             ssh-cands)))))))))

(defun egaf-mesh--render-root (app st vw _vh force-compact)
  "Render minimalist Mesh v5 UI across narrow sidebar or wide view."
  (let* ((tk (egaf-mesh--tokens app st))
         (snap (or (egaf-get app :snapshot) (egaf-mesh--fallback-snapshot)))
         (nodes (or (plist-get snap :nodes)
                    (plist-get (egaf-mesh--fallback-snapshot) :nodes)))
         (inbox (plist-get snap :inbox))
         (sel-nd (egaf-mesh--selected-node app nodes))
         (sel-id (plist-get sel-nd :id))
         (add-open (egaf-get app :add-open nil))
         (compact-p (or force-compact (< vw 820.0))))
    (if compact-p
        (egaf-vstack :width 'fill :height 'fill :bg (egaf-mesh--tok tk :bg)
          (egaf-mesh--render-compact-header app sel-nd nodes inbox tk)
          (when add-open
            (egaf-mesh--render-add-sheet app nodes tk t))
          (when (and (not add-open) (egaf-get app :fleet-open nil))
            (egaf-mesh--render-host-grid app nodes sel-id inbox vw tk))
          (egaf-mesh--render-machine-pane app sel-nd snap vw tk t))
      (egaf-hstack :width 'fill :height 'fill :bg (egaf-mesh--tok tk :bg)
        (egaf-mesh--render-left-rail app nodes sel-id inbox tk)
        (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
          (when add-open
            (egaf-mesh--render-add-sheet app nodes tk nil))
          (egaf-mesh--render-machine-pane app sel-nd snap (- vw 212.0) tk nil))))))

(defun egaf-mesh--render (app st vw vh)
  "Render full-window `egaf-mesh' view."
  (egaf-mesh--render-root app st vw vh nil))

(defun egaf-mesh--render-sidebar (app st vw vh)
  "Render docked Left/Right `egaf-mesh-sidebar' view."
  (egaf-mesh--render-root app st vw vh t))

(provide 'egaf-mesh-ui)
;;; egaf-mesh-ui.el ends here
