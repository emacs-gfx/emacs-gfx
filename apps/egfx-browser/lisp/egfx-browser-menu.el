;;; egfx-browser-menu.el --- Built-in transient command menu for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Magit-style interactive command menu (`egfx-browser-menu') built on GNU
;; Emacs's built-in `transient' library (zero external dependencies).
;;
;; Displays live page state (dark mode, Reader Mode, audio mute, pin, adblock,
;; zoom, active profile, passthrough) alongside categorized one-key actions so
;; users never need to memorize low-frequency shortcuts.

;;; Code:

(require 'cl-lib)
(require 'transient)
(require 'egfx)
(require 'egfx-browser-popup)
(require 'egfx-browser-app)

(defvar transient-display-buffer-action)
(defvar transient-mode-line-format)
(defvar transient--prefix)
(defvar transient--window)

(defcustom egfx-browser-menu-display 'child-frame
  "How `egfx-browser-menu' displays its `transient' popup.
- `child-frame': Float the menu in a centered child frame over the current
  Emacs frame so web pages and playing videos never shrink or reflow
  (falls back automatically to `side-window' on TTY frames).
- `side-window': Use Emacs's default `transient' bottom side window
  (`transient-display-buffer-action')."
  :type '(choice (const :tag "Floating child frame (no page resize)" child-frame)
                 (const :tag "Bottom side window (default transient)" side-window))
  :group 'egfx-browser)

(declare-function egfx-mesh "egfx-mesh" ())
(declare-function egfx-mesh-shell "egfx-mesh" (&optional node name cwd))
(declare-function egfx-mesh-find-file "egfx-mesh" (node path &optional line col))
(declare-function egfx-mesh-rg "egfx-mesh" (query &optional node dir glob))
(declare-function egfx-mesh-inbox "egfx-mesh" ())
(declare-function egfx-mesh-open-cockpit "egfx-mesh" ())

(defconst egfx-browser--menu-prefixes
  '(egfx-browser-menu
    egfx-browser-vimium-menu
    egfx-browser-session-menu
    egfx-browser-privacy-menu
    egfx-browser-tools-menu
    egfx-mesh)
  "Transient prefix commands rendered in `egfx-browser''s floating card.")

(defvar egfx-browser--menu-frame nil
  "Currently active child frame displaying an `egfx-browser' transient menu.")

(defvar egfx-browser--menu-source-buffer nil
  "Browser buffer active when `egfx-browser-menu' was invoked.")

(defun egfx-browser--menu-target-buffer ()
  "Return the browser buffer targeted by the active `egfx-browser' menu."
  (cond
   ((derived-mode-p 'egfx-browser-mode) (current-buffer))
   ((and (boundp 'transient--original-buffer)
         (bufferp transient--original-buffer)
         (buffer-live-p transient--original-buffer)
         (with-current-buffer transient--original-buffer
           (derived-mode-p 'egfx-browser-mode)))
    transient--original-buffer)
   ((and (bufferp egfx-browser--menu-source-buffer)
         (buffer-live-p egfx-browser--menu-source-buffer)
         (with-current-buffer egfx-browser--menu-source-buffer
           (derived-mode-p 'egfx-browser-mode)))
    egfx-browser--menu-source-buffer)
   (t (current-buffer))))

(defun egfx-browser--menu-active-prefix-p ()
  "Return non-nil when the active `transient' prefix belongs to `egfx-browser'."
  (and (boundp 'transient--prefix)
       transient--prefix
       (fboundp 'oref)
       (memq (ignore-errors (oref transient--prefix command))
             egfx-browser--menu-prefixes)))

(defun egfx-browser--menu-sanitize-buffer (buffer)
  "Strip transient's bottom separator line and trailing blank lines in BUFFER."
  (with-current-buffer buffer
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (while (and (> (point) (point-min))
                    (let* ((bol (line-beginning-position))
                           (line (buffer-substring-no-properties bol (point))))
                      (or (string-match-p "\\`[ \t]*\\'" line)
                          (and (string-match-p "\\`_+[ \t]*\\'" line)
                               (get-text-property bol 'display)))))
          (let ((bol (line-beginning-position)))
            (delete-region (max (point-min) (if (> bol (point-min)) (1- bol) bol))
                           (point))))))))

(defun egfx-browser--menu-style-buffer (buffer bg)
  "Apply borderless, non-wrapping child-frame styling to transient BUFFER."
  (with-current-buffer buffer
    (setq-local transient-mode-line-format nil)
    (setq-local cursor-type nil)
    (setq-local cursor-in-non-selected-windows nil)
    (setq-local mode-line-format nil)
    (setq-local truncate-lines t)
    (setq-local header-line-format " ")
    (setq-local face-remapping-alist
                `((header-line (:background ,bg :foreground ,bg :box nil :underline nil :overline nil :height 0.55))))))

(defun egfx-browser--menu-center-frame (frame)
  "Center floating menu child FRAME inside its parent and sync `egfx' occlusion."
  (when (and (framep frame)
             (frame-live-p frame)
             (frame-parameter frame 'egfx-browser-menu-frame))
    (egfx-browser--popup-center-frame frame nil 8)))

(defun egfx-browser--menu-fit-and-show (frame)
  "Sanitize, pixel-fit, center, and reveal menu child FRAME in one atomic step.
All sizing and positioning happen before `make-frame-visible' so the popup
appears once at its final geometry with zero post-map reflow or jitter."
  (when (and (framep frame)
             (frame-live-p frame)
             (frame-parameter frame 'egfx-browser-menu-frame))
    (let* ((parent (frame-parent frame))
           (win (frame-root-window frame))
           (buf (and (window-live-p win) (window-buffer win))))
      (when (and (framep parent) (frame-live-p parent) (buffer-live-p buf))
        (let* ((bg (or (frame-parameter frame 'background-color)
                       (face-background 'default parent t)))
               (pw (frame-pixel-width parent))
               (ph (frame-pixel-height parent))
               (max-px-w (max 240 (- pw 24)))
               (max-px-h (max 120 (- ph 24)))
               (ch (frame-char-height frame)))
          (egfx-browser--menu-sanitize-buffer buf)
          (egfx-browser--menu-style-buffer buf bg)
          (let* ((hl-h (or (and (fboundp 'window-header-line-height)
                                (window-header-line-height win))
                           0))
                 (top-pad (if (> hl-h 0) hl-h (max 8 (round (* 0.55 ch)))))
                 ;; Measure true unwrapped pixel bounds (including `(space :align-to N)').
                 (txt-sz (egfx-browser--popup-measure-size
                          frame :max-width max-px-w :max-height max-px-h))
                 (px-w (min max-px-w
                            (max 240 (if (consp txt-sz) (+ (car txt-sz) 12) 240))))
                 (px-h (min max-px-h
                            (if (and (consp txt-sz) (> (cdr txt-sz) 0))
                                (+ top-pad (cdr txt-sz) top-pad)
                              (+ top-pad (* 6 ch) top-pad)))))
            (egfx-browser--popup-apply-geometry
             frame px-w px-h :margin 8 :reveal t)
            (set-window-parameter win 'window-preserved-size
                                  (list buf (window-body-width win t)
                                        (window-body-height win t)))))))))

(defun egfx-browser--menu-fit-window-around (orig-fn window)
  "Own `transient--fit-window-to-buffer' for our floating child frame.
Prevents upstream `fit-frame-to-buffer' from clobbering pixel padding and
causing a visible two-pass resize jump after display."
  (if (and (window-live-p window)
           (frame-parameter (window-frame window) 'egfx-browser-menu-frame))
      (egfx-browser--menu-fit-and-show (window-frame window))
    (funcall orig-fn window)))

(defun egfx-browser--menu-on-frame-resize (frame)
  "Re-center menu child frame only when its parent Emacs FRAME resizes."
  (when (and (framep egfx-browser--menu-frame)
             (frame-live-p egfx-browser--menu-frame)
             (eq frame (frame-parent egfx-browser--menu-frame)))
    (egfx-browser--menu-center-frame egfx-browser--menu-frame)))

(defun egfx-browser--menu-cleanup-if-closed ()
  "Delete the floating menu child frame if no `egfx-browser' transient is active."
  (let ((still-shown (and (egfx-browser--menu-active-prefix-p)
                          (boundp 'transient--window)
                          (window-live-p transient--window)
                          (framep egfx-browser--menu-frame)
                          (frame-live-p egfx-browser--menu-frame)
                          (eq (window-frame transient--window)
                              egfx-browser--menu-frame))))
    (unless still-shown
      (remove-hook 'window-size-change-functions #'egfx-browser--menu-on-frame-resize)
      (remove-hook 'transient-exit-hook #'egfx-browser--menu-on-exit)
      (when (advice-member-p #'egfx-browser--menu-fit-window-around
                             'transient--fit-window-to-buffer)
        (advice-remove 'transient--fit-window-to-buffer
                       #'egfx-browser--menu-fit-window-around))
      (let ((frame egfx-browser--menu-frame))
        (egfx-browser--popup-hide-frame frame)))))

(defun egfx-browser--menu-on-exit ()
  "Clean up any browser menu child frame once `transient' finishes exiting."
  (egfx-browser--menu-cleanup-if-closed)
  (when (and (framep egfx-browser--menu-frame)
             (frame-live-p egfx-browser--menu-frame)
             (frame-visible-p egfx-browser--menu-frame))
    (run-at-time 0 nil #'egfx-browser--menu-cleanup-if-closed)))

(defun egfx-browser--menu-display-default (buffer alist)
  "Delegate BUFFER display to the global `transient-display-buffer-action'."
  (let* ((def (default-value 'transient-display-buffer-action))
         (fns (if (listp (car def)) (car def) (list (car def))))
         (merged (append (cdr def) alist)))
    (cl-some (lambda (fn) (funcall fn buffer merged)) fns)))

(defun egfx-browser--menu-display-buffer (buffer alist)
  "Display `egfx-browser' transient BUFFER in an initially hidden child frame.
The frame stays invisible until `egfx-browser--menu-fit-window-around' runs
at the end of `transient--show', measuring final unwrapped pixel bounds,
centering, and revealing it in a single atomic paint."
  (if (not (and (eq egfx-browser-menu-display 'child-frame)
                (display-graphic-p)
                (egfx-browser--menu-active-prefix-p)))
      (egfx-browser--menu-display-default buffer alist)
    (let* ((cur (selected-frame))
           (parent (or (and (frame-parameter cur 'egfx-browser-menu-frame)
                            (frame-parent cur))
                       (frame-parent cur)
                       cur))
           (orig-win (frame-selected-window parent))
           (max-cols (max 36 (- (frame-width parent) 6)))
           (max-rows (max 6 (- (frame-height parent) 4)))
           (bg (or (face-background 'default parent t)
                   (frame-parameter parent 'background-color)))
           (fg (or (face-foreground 'default parent t)
                   (frame-parameter parent 'foreground-color)))
           (border-color (or (face-foreground 'mode-line-inactive parent t)
                             (face-foreground 'shadow parent t)
                             "#6b7280"))
           (frame (if (and (framep egfx-browser--menu-frame)
                           (frame-live-p egfx-browser--menu-frame))
                      (progn
                        (unless (eq (frame-parent egfx-browser--menu-frame) parent)
                          (set-frame-parameter egfx-browser--menu-frame 'parent-frame parent))
                        egfx-browser--menu-frame)
                    (egfx-browser--popup-make-frame
                     parent
                     :width max-cols
                     :height max-rows
                     :bg bg
                     :fg fg
                     :border-color border-color
                     :fringe 12
                     :minibuffer (minibuffer-window parent)
                     :extra-params '((egfx-browser-menu-frame . t)))))
           (win (frame-root-window frame)))
      (setq egfx-browser--menu-frame frame)
      (egfx-browser--popup-apply-theme frame bg border-color)
      (egfx-browser--menu-sanitize-buffer buffer)
      (egfx-browser--menu-style-buffer buffer bg)
      (set-window-dedicated-p win nil)
      (set-window-buffer win buffer)
      (set-window-parameter win 'mode-line-format 'none)
      (set-window-parameter win 'header-line-format " ")
      (set-window-parameter win 'no-delete-other-windows t)
      (when (cdr (assq 'dedicated alist))
        (set-window-dedicated-p win t))
      (unless (advice-member-p #'egfx-browser--menu-fit-window-around
                               'transient--fit-window-to-buffer)
        (advice-add 'transient--fit-window-to-buffer :around
                    #'egfx-browser--menu-fit-window-around))
      (add-hook 'window-size-change-functions #'egfx-browser--menu-on-frame-resize)
      (add-hook 'transient-exit-hook #'egfx-browser--menu-on-exit)
      (select-frame parent)
      (when (window-live-p orig-win)
        (select-window orig-win))
      win)))

(defun egfx-browser--menu-setup (prefix)
  "Prepare browser state and open `transient' PREFIX without bottom divider line."
  (egfx-browser--menu-prepare)
  (let ((transient-mode-line-format
         (if (and (eq egfx-browser-menu-display 'child-frame)
                  (display-graphic-p))
             nil
           (default-value 'transient-mode-line-format))))
    (transient-setup prefix)))

(defun egfx-browser--menu-prepare ()
  "Ensure browser buffer focus and buffer-local `transient' display action."
  (egfx-browser--prefs-ensure-hydrated)
  (when (fboundp 'egfx-browser--ensure-keymap-synced)
    (egfx-browser--ensure-keymap-synced))
  (when (and (fboundp 'egfx-browser--session-toast-live-p)
             (egfx-browser--session-toast-live-p)
             (fboundp 'egfx-browser--session-toast-close))
    (egfx-browser--session-toast-close))
  (when (derived-mode-p 'egfx-browser-mode)
    (setq egfx-browser--menu-source-buffer (current-buffer))
    (when egfx-browser--web-focused
      (egfx-browser-focus-emacs))
    (setq-local transient-mode-line-format
                (if (and (eq egfx-browser-menu-display 'child-frame)
                         (display-graphic-p))
                    nil
                  (default-value 'transient-mode-line-format)))
    (setq-local transient-display-buffer-action
                '(egfx-browser--menu-display-buffer
                  (dedicated . t)
                  (inhibit-same-window . t)
                  (inhibit-switch-frame . t)))))

;; ---------------------------------------------------------------------------
;; Live Dynamic Labels for Transient Entries
;; ---------------------------------------------------------------------------

(defun egfx-browser--menu-dark-label ()
  "Return dynamic label showing active color scheme, Dark Reader, and scope."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let* ((in-br (derived-mode-p 'egfx-browser-mode))
           (eff (and in-br (egfx-browser--dark-mode-effective (current-buffer))))
           (src (and in-br (egfx-browser--dark-mode-source (current-buffer))))
           (dr egfx-browser-dark-reader)
           (scope (pcase src
                    ('site ", site")
                    ('tab ", tab")
                    (_ (format ", %s" egfx-browser-color-scheme))))
           (tag (pcase eff
                  ('dark (concat (if dr "dark/dr" "dark/nat") scope))
                  ('light (concat "light" scope))
                  (_ (format "%s" egfx-browser-color-scheme)))))
      (format "Color scheme [%s]" tag))))

(defun egfx-browser--menu-dark-engine-label ()
  "Return dynamic label showing active Dark Reader setting."
  (format "Dark Reader [%s]" (or egfx-browser-dark-reader 'off)))

(defun egfx-browser--menu-font-label ()
  "Return dynamic label showing custom web font state and scope."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let* ((in-br (derived-mode-p 'egfx-browser-mode))
           (on (and in-br (egfx-browser--font-override-effective (current-buffer))))
           (src (and in-br (egfx-browser--font-override-source (current-buffer))))
           (scope (pcase src
                    ('site "site")
                    ('tab "tab")
                    (_ (if (eq egfx-browser-font-override 'never) "never" "global")))))
      (format "Custom font [%s, %s]" (if on "ON" "off") scope))))

(defun egfx-browser--menu-reader-label ()
  "Return dynamic label showing Reader Mode state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Reader mode [%s]" (if egfx-browser--reader-active "ON" "off"))))

(defun egfx-browser--menu-mute-label ()
  "Return dynamic label showing audio mute state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Audio [%s]" (cond
                          (egfx-browser--muted "muted")
                          (egfx-browser--playing-audio "playing")
                          (t "on")))))

(defun egfx-browser--menu-pass-label ()
  "Return dynamic label showing raw-key passthrough state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Passthrough [%s]" (if egfx-browser--passthrough "ON" "off"))))

(defun egfx-browser--menu-zoom-label ()
  "Return dynamic label showing current zoom percentage."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Zoom in [%d%%]" (round (* 100.0 (or egfx-browser--zoom 1.0))))))

(defun egfx-browser--menu-bookmark-label ()
  "Return dynamic ASCII-width label showing bookmark state for the current page."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let ((bm (and (not egfx-browser--private)
                   (egfx-browser--store-bookmark-p egfx-browser--url))))
      (format "Bookmark [%s]" (if bm "saved" "off")))))

(defun egfx-browser--menu-browse-url-label ()
  "Return dynamic label showing `browse-url' routing installation state."
  (format "Install browse-url (C-u off) [%s]"
          (if (eq browse-url-browser-function #'egfx-browser-browse-url)
              "ON"
            "off")))

(defun egfx-browser--menu-pin-label ()
  "Return dynamic label showing pinned state for the current tab."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Pin tab [%s]" (if egfx-browser--pinned "ON" "off"))))

(defun egfx-browser--menu-adblock-label ()
  "Return dynamic label showing per-site content blocker state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let ((state (cond
                  ((not egfx-browser-adblock-enabled) "OFF")
                  ((egfx-browser--adblock-site-allowed-p
                    egfx-browser--url egfx-browser--profile-dir)
                   "paused")
                  (t "ON"))))
      (format "Site adblock [%s]" state))))

(defun egfx-browser--menu-privacy-label ()
  "Return dynamic label showing active profile and proxy summary."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let ((prof (if (derived-mode-p 'egfx-browser-mode)
                    (or egfx-browser--profile-name "default")
                  (egfx-browser--active-profile-name)))
          (px (or (and (derived-mode-p 'egfx-browser-mode) egfx-browser--proxy)
                  egfx-browser-proxy)))
      (if px
          (format "Privacy / Profile [%s, proxy]..." prof)
        (format "Privacy / Profile [%s]..." prof)))))

(defun egfx-browser--menu-tabs-label ()
  "Return dynamic label showing configured tab UI style."
  (format "Tabs UI [%s]" egfx-browser-tab-style))

(defun egfx-browser--menu-tab-style-label ()
  "Return dynamic label for switching `egfx-browser-tab-style'."
  (format "Tab bar [%s]" egfx-browser-tab-style))

(defun egfx-browser--menu-header-line-label ()
  "Return dynamic label for toggling top header bar visibility."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Header bar [%s]"
            (if (and (boundp 'egfx-browser--show-header-line)
                     egfx-browser--show-header-line)
                "shown"
              "hidden"))))

(defun egfx-browser--menu-remote-control-label ()
  "Return dynamic label for toggling `egfx-browser-remote-control'."
  (format "AI / CLI access [%s]"
          (if (and (boundp 'egfx-browser-remote-control)
                   egfx-browser-remote-control)
              "ON"
            "OFF")))

(defun egfx-browser--menu-active-remote ()
  "Return active connected remote host alist for the target buffer, or nil."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (or (and (fboundp 'egfx-browser--active-online-remote-entry)
             (egfx-browser--active-online-remote-entry (current-buffer)))
        (and (fboundp 'egfx-browser--client-read-live-remotes)
             (car (egfx-browser--client-read-live-remotes))))))

(defun egfx-browser--menu-remote-connected-p ()
  "Return non-nil when at least one remote host link is currently active."
  (and (egfx-browser--menu-active-remote) t))

(defun egfx-browser--menu-remote-label ()
  "Return dynamic label for connecting or inspecting active remote host."
  (if-let* ((rem (egfx-browser--menu-active-remote))
            (host (alist-get 'host rem)))
      (let ((rtt (alist-get 'rtt_ms rem)))
        (if (numberp rtt)
            (format "Remote [%s, %dms]" host (round rtt))
          (format "Remote [%s, connected]" host)))
    "Connect remote host..."))

(defun egfx-browser--menu-remote-route-label ()
  "Return dynamic label showing active remote network routing mode."
  (let* ((rem (egfx-browser--menu-active-remote))
         (em (or (and rem (alist-get 'egress_mode rem)) "split")))
    (format "Network route [%s]" em)))

(defun egfx-browser--menu-keep-alive-label ()
  "Return dynamic label showing 24/7 Keep Alive state for current tab."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (if (and (fboundp 'egfx-browser--keep-alive-p)
             (egfx-browser--keep-alive-p (current-buffer)))
        (if-let* ((rem (egfx-browser--menu-active-remote))
                  (host (alist-get 'host rem)))
            (format "Keep alive 24/7 [ON, %s]" host)
          "Keep alive 24/7 [ON]")
      "Keep alive 24/7 [OFF]")))

(defun egfx-browser--menu-kernel-section-label ()
  "Return dynamic heading for kernel-backed automation commands."
  (if (and (fboundp 'egfx-browser--client-kernel-ready-p)
           (egfx-browser--client-kernel-ready-p))
      "Keep Alive, Memory & Actions"
    "Keep Alive, Memory & Actions [needs Rust kernel]"))

(defun egfx-browser--menu-quick-action-label ()
  "Return dynamic label showing quick-action recording state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (if (and (boundp 'egfx-browser--syscall-recording)
             egfx-browser--syscall-recording)
        "Save quick action [REC]"
      "Record quick action")))

;; ---------------------------------------------------------------------------
;; Sub-menus (Direct Prefixes: `M' Workspace/Remote/Memory, `A' Privacy, `G' Tools)
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-session-menu ()
  "Manage workspaces, remote hosts, page memory, and background automation (`M')."
  [["Workspace & Remote (M ...)"
    ("c" egfx-browser-remote-connect
     :description egfx-browser--menu-remote-label)
    ("e" egfx-browser-remote-egress-toggle
     :description egfx-browser--menu-remote-route-label
     :if egfx-browser--menu-remote-connected-p)
    ("F" "Open remote file..." egfx-browser-remote-open-file
     :if egfx-browser--menu-remote-connected-p)
    ("D" "Download to remote..." egfx-browser-remote-download
     :if egfx-browser--menu-remote-connected-p)
    ("x" "Disconnect remote" egfx-browser-remote-disconnect
     :if egfx-browser--menu-remote-connected-p)
    ("S" "Switch workspace" egfx-browser-session-switch)
    ("f" "Duplicate workspace" egfx-browser-session-fork)
    ("r" "Restore local session" egfx-browser-session-restore)
    ("v" "Save local session" egfx-browser-session-save)
    ("l" "List local sessions" egfx-browser-session-list)
    ("X" "Delete local session" egfx-browser-session-delete)
    ("y" egfx-browser-tab-style-set
     :description egfx-browser--menu-tab-style-label)
    ("b" "Toggle sidebar (s-b)" egfx-browser-sidebar-toggle)
    ("h" egfx-browser-toggle-header-line
     :description egfx-browser--menu-header-line-label)]
   [:description egfx-browser--menu-kernel-section-label
    ("g" egfx-browser-keep-alive-toggle
     :description egfx-browser--menu-keep-alive-label)
    ("P" "Background pages" egfx-browser-process-list)
    ("/" "Search page memory" egfx-browser-memory-search)
    ("=" "Changes since last visit" egfx-browser-memory-diff)
    ("w" "Watch page changes" egfx-browser-watch-add)
    ("W" "Watched pages" egfx-browser-watch-list)
    ("a" egfx-browser-syscall-record
     :description egfx-browser--menu-quick-action-label)
    ("A" "Run quick action" egfx-browser-syscall-run)
    ("R" egfx-browser-remote-control-toggle
     :description egfx-browser--menu-remote-control-label)]
   ["Terminal, Files & Cockpit"
    :if (lambda () (or (fboundp 'egfx-mesh) (not (null (locate-library "egfx-mesh")))))
    ("m" "Unified Mesh Hub..." egfx-mesh)
    ("t" "Open terminal" egfx-mesh-shell)
    ("E" "Edit file..." egfx-mesh-find-file)
    ("s" "Search code (rg)..." egfx-mesh-rg)
    ("i" "Attention Inbox" egfx-mesh-inbox)
    ("d" "120 FPS Cockpit" egfx-mesh-open-cockpit)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-session-menu))

(transient-define-prefix egfx-browser-privacy-menu ()
  "Manage per-site data, active profile isolation, login import, and network (`A')."
  [["This Site (A ...)"
    ("c" "Site cookies & storage" egfx-browser-site-cookies)
    ("x" "Clear this site data" egfx-browser-clear-site-data)
    ("D" "Forget this site (all)" egfx-browser-forget-site)
    ("a" egfx-browser-adblock-toggle-site
     :description egfx-browser--menu-adblock-label)
    ("r" "Remembered permissions" egfx-browser-permissions)
    ("R" "Reset site permissions" egfx-browser-reset-permissions)]
   ["Active Profile (isolated)"
    ("X" "Clear profile browsing data" egfx-browser-clear-data)
    ("P" "Switch active profile" egfx-browser-profile-switch)
    ("O" "Open tab in profile" egfx-browser-open-in-profile)
    ("N" "Create new profile" egfx-browser-profile-create)
    ("L" "List profiles" egfx-browser-profile-list)
    ("K" "Delete profile" egfx-browser-profile-delete)]]
  [["Logins, Cookies & Bookmarks"
    ("E" "Export cookies / storageState" egfx-browser-export-cookies)
    ("I" "Import current site cookies (Chrome...)" egfx-browser-import-site-cookies)
    ("B" "Import browser cookies (Chrome/Arc/...)" egfx-browser-import-browser-cookies)
    ("S" "Sync configured domain cookies" egfx-browser-sync-domain-cookies)
    ("F" "Import cookies.txt / storageState" egfx-browser-import-cookies-file)
    ("M" "Import Chrome/Firefox bookmarks" egfx-browser-import-browser-bookmarks)]
   ["Content Blocker & Network"
    ("t" "Toggle adblock globally" egfx-browser-adblock-toggle)
    ("i" "Import EasyList / hosts file" egfx-browser-adblock-import-file)
    ("s" "Show adblock status" egfx-browser-adblock-status)
    ("u" "Set User-Agent (C-u global)" egfx-browser-set-user-agent)
    ("p" "Set HTTP / SOCKS5 proxy" egfx-browser-set-proxy)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-privacy-menu))

(transient-define-prefix egfx-browser-tools-menu ()
  "Export, DevTools, Console REPL, UserScripts, and integration tools (`G')."
  [["Export & Capture (G ...)"
    ("o" "Open local file (PDF/HTML/...)" egfx-browser-open-file)
    ("p" "Print page" egfx-browser-print)
    ("P" "Export PDF" egfx-browser-export-pdf)
    ("s" "Screenshot PNG (C-u full)" egfx-browser-screenshot)
    ("h" "Save page HTML" egfx-browser-save-page)
    ("v" "View HTML source (C-u DOM)" egfx-browser-view-source)]
   ["DevTools, Scripts & Emacs"
    ("c" "Browser Console REPL" egfx-browser-console)
    ("d" "DevTools (<f12>, C-u detach)" egfx-browser-devtools)
    ("i" "Page security & info (I)" egfx-browser-page-info)
    ("u" "List UserScripts / Styles" egfx-browser-userscripts)
    ("U" "Reload UserScripts / Styles" egfx-browser-userscripts-reload)
    ("b" egfx-browser-browse-url-install
     :description egfx-browser--menu-browse-url-label)]
   ["Appearance & Settings"
    ("f" "Set custom fonts (preset/custom)" egfx-browser-font-set)
    ("F" egfx-browser-font-toggle
     :description egfx-browser--menu-font-label)
    ("r" "Reset site font override" egfx-browser-font-reset-site)
    ("D" egfx-browser-dark-reader-set
     :description egfx-browser--menu-dark-engine-label)
    ("R" "Reset site color scheme" egfx-browser-color-scheme-reset-site)
    ("x" "Reset all overrides (this site)" egfx-browser-reset-site)
    ("S" "Settings & site overrides (,)" egfx-browser-settings)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-tools-menu))

;; ---------------------------------------------------------------------------
;; Top-Level 1:1 Mirror Command Cheatsheet (`?' / `C-c ;' / header-line `≡')
;; Dynamically reflects `egfx-browser-keymap-style', `egfx-browser-keybindings',
;; and direct user overrides in `egfx-browser-mode-map'.
;; ---------------------------------------------------------------------------

(defconst egfx-browser--vimium-menu-specs
  '(;; 0: Navigate
    (("o" "Open / Search (current tab)" egfx-browser-goto)
     ("O" "Open / Search (new tab)" egfx-browser-open)
     ("H" "Back (s-[)" egfx-browser-back)
     ("L" "Forward (s-])" egfx-browser-forward)
     ("r" "Reload / Wake (C-u hard)" egfx-browser-reload)
     ("S" "Stop loading" egfx-browser-stop)
     ("g e" "Edit URL (s-l)" egfx-browser-edit-url)
     ("g u" "Go up URL hierarchy" egfx-browser-url-up)
     ("g U" "Go to URL root" egfx-browser-url-root)
     ("[ [" "Previous page" egfx-browser-prev-page)
     ("] ]" "Next page" egfx-browser-next-page)
     ("g s" "View HTML source" egfx-browser-view-source))
    ;; 1: Tabs
    (("t" "New tab (s-t)" egfx-browser-open)
     ("E" "Private (incognito) tab" egfx-browser-open-private)
     ("K" "Next tab (gt / C-TAB)" egfx-browser-tab-next)
     ("J" "Prev tab (gT / C-S-TAB)" egfx-browser-tab-previous)
     ("^" "Previously visited tab" egfx-browser-tab-previous-visited)
     ("T" "Search open tabs" egfx-browser-switch-tab)
     ("v" egfx-browser-tabs :description egfx-browser--menu-tabs-label)
     ("x" "Close tab (s-w)" egfx-browser-close)
     ("X" "Restore closed tab (s-T)" egfx-browser-undo-close)
     ("y t" "Duplicate tab" egfx-browser-duplicate)
     ("M-p" egfx-browser-toggle-pin :description egfx-browser--menu-pin-label)
     ("< <" "Move tab left" egfx-browser-tab-move-left)
     ("> >" "Move tab right" egfx-browser-tab-move-right)
     ("z z" "Suspend tab (free RAM)" egfx-browser-suspend)
     ("Q" "Close all unpinned" egfx-browser-close-all))
    ;; 2: Scroll, Hints & Find
    (("d" "Scroll half-page down (j/k)" egfx-browser-scroll-half-page-down)
     ("u" "Scroll half-page up (h/l)" egfx-browser-scroll-half-page-up)
     ("g g" "Scroll to top" egfx-browser-scroll-top)
     ("G" "Scroll to bottom" egfx-browser-scroll-bottom)
     ("f" "Link Hints (follow)" egfx-browser-hint-follow)
     ("F" "Link Hints (background)" egfx-browser-hint-follow-background)
     ("g i" "Focus text input (M-i)" egfx-browser-focus-input)
     ("i" egfx-browser-toggle-passthrough :description egfx-browser--menu-pass-label)
     ("/" "Find in page (n/N next/prev)" egfx-browser-find)
     ("+" egfx-browser-zoom-in :description egfx-browser--menu-zoom-label)
     ("-" "Zoom out" egfx-browser-zoom-out)
     ("0" "Zoom reset (100%)" egfx-browser-zoom-reset))
    ;; 3: Library & Page
    (("b" "Bookmarks (Hub / B)" egfx-browser-bookmarks)
     ("g b" egfx-browser-bookmark-toggle :description egfx-browser--menu-bookmark-label)
     ("g h" "History" egfx-browser-history)
     ("g D" "Downloads" egfx-browser-downloads)
     ("g d" egfx-browser-color-scheme-toggle :description egfx-browser--menu-dark-label)
     ("g a" egfx-browser-font-toggle :description egfx-browser--menu-font-label)
     ("R" egfx-browser-reader-mode :description egfx-browser--menu-reader-label)
     ("W" "Picture-in-Picture (C-u frame)" egfx-browser-toggle-pip)
     ("m" egfx-browser-toggle-mute :description egfx-browser--menu-mute-label))
    ;; 4: Emacs & Copy
    (("e" "Edit text field in Emacs" egfx-browser-edit-field)
     ("y y" "Copy current URL" egfx-browser-copy-url)
     ("y f" "Hint copy link URL" egfx-browser-hint-yank)
     ("y c" "Hint copy code block" egfx-browser-hint-copy-code)
     ("y s" "Copy page selection (M-w)" egfx-browser-copy-selection)
     ("y o" "Clip -> Org" egfx-browser-clip-org)
     ("y m" "Clip -> Markdown" egfx-browser-clip-markdown)
     ("y l" "Store Org link" egfx-browser-org-store-link)
     ("&" "Open external browser" egfx-browser-open-external))
    ;; 5: Sub-Menus & Tools
    (("M" "Workspace, Remote & Memory..." egfx-browser-session-menu)
     ("A" egfx-browser-privacy-menu :description egfx-browser--menu-privacy-label)
     ("g G" "Export / DevTools / Scripts..." egfx-browser-tools-menu)
     ("," "Settings & site overrides" egfx-browser-settings)
     ("I" "Page security & info" egfx-browser-page-info)
     ("<f12>" "DevTools (C-u detach)" egfx-browser-devtools)))
  "Column suffix specifications for `egfx-browser-vimium-menu'.")

(defconst egfx-browser--default-menu-specs
  '(;; 0: Navigate
    (("o" "Open / Search (Omnibar)" egfx-browser-goto)
     ("O" "Edit URL (s-l)" egfx-browser-edit-url)
     ("l" "Back (s-[)" egfx-browser-back)
     ("r" "Forward (s-])" egfx-browser-forward)
     ("L" "Tab history jump" egfx-browser-tab-history)
     ("g" "Reload / Wake (C-u hard)" egfx-browser-reload)
     ("S" "Stop loading" egfx-browser-stop)
     ("[ [" "Previous page" egfx-browser-prev-page)
     ("] ]" "Next page" egfx-browser-next-page))
    ;; 1: Tabs
    (("t" "New tab (s-t)" egfx-browser-open)
     ("T" "New background tab" egfx-browser-open-background)
     ("E" "Private (incognito) tab" egfx-browser-open-private)
     ("] t" "Next tab (C-TAB / s-})" egfx-browser-tab-next)
     ("[ t" "Prev tab (C-S-TAB / s-{)" egfx-browser-tab-previous)
     ("v" egfx-browser-tabs :description egfx-browser--menu-tabs-label)
     ("V" "Switch open tab" egfx-browser-switch-tab)
     ("u" "Undo closed tab (s-T)" egfx-browser-undo-close)
     ("c" "Duplicate tab" egfx-browser-duplicate)
     ("x" egfx-browser-toggle-pin :description egfx-browser--menu-pin-label)
     ("z" "Suspend tab (free RAM)" egfx-browser-suspend)
     ("q" "Close tab (s-w)" egfx-browser-close)
     ("Q" "Close all unpinned" egfx-browser-close-all))
    ;; 2: Page & View
    (("d" egfx-browser-color-scheme-toggle :description egfx-browser--menu-dark-label)
     ("a" egfx-browser-font-toggle :description egfx-browser--menu-font-label)
     ("R" egfx-browser-reader-mode :description egfx-browser--menu-reader-label)
     ("W" "Picture-in-Picture (C-u frame)" egfx-browser-toggle-pip)
     ("m" egfx-browser-toggle-mute :description egfx-browser--menu-mute-label)
     ("f" "Link Hints (follow)" egfx-browser-hint-follow)
     ("F" "Link Hints (background)" egfx-browser-hint-follow-background)
     ("i" "Focus text input (M-i)" egfx-browser-focus-input)
     ("C-z" egfx-browser-toggle-passthrough :description egfx-browser--menu-pass-label)
     ("+" egfx-browser-zoom-in :description egfx-browser--menu-zoom-label)
     ("-" "Zoom out" egfx-browser-zoom-out)
     ("0" "Zoom reset (100%)" egfx-browser-zoom-reset)
     ("/" "Find in page (N/P next/prev)" egfx-browser-find))
    ;; 3: Library
    (("b" egfx-browser-bookmark-toggle :description egfx-browser--menu-bookmark-label)
     ("B" "Bookmarks" egfx-browser-bookmarks)
     ("H" "History" egfx-browser-history)
     ("D" "Downloads" egfx-browser-downloads))
    ;; 4: Emacs & Copy
    (("e" "Edit text field in Emacs" egfx-browser-edit-field)
     ("w" "Copy current URL" egfx-browser-copy-url)
     ("y f" "Hint copy link URL" egfx-browser-hint-yank)
     ("y c" "Hint copy code block" egfx-browser-hint-copy-code)
     ("y s" "Copy page selection (M-w)" egfx-browser-copy-selection)
     ("y o" "Clip -> Org" egfx-browser-clip-org)
     ("y m" "Clip -> Markdown" egfx-browser-clip-markdown)
     ("y l" "Store Org link" egfx-browser-org-store-link)
     ("&" "Open external browser" egfx-browser-open-external))
    ;; 5: Sub-Menus & Tools
    (("M" "Workspace, Remote & Memory..." egfx-browser-session-menu)
     ("A" egfx-browser-privacy-menu :description egfx-browser--menu-privacy-label)
     ("G" "Export / DevTools / Scripts..." egfx-browser-tools-menu)
     ("," "Settings & site overrides" egfx-browser-settings)
     ("I" "Page security & info" egfx-browser-page-info)
     ("<f12>" "DevTools (C-u detach)" egfx-browser-devtools)))
  "Column suffix specifications for `egfx-browser-menu'.")

(defvar egfx-browser--menu-resolved-cache nil
  "Per-invocation cache `(PREFIX . RESOLVED-GROUPS)' for dynamic transient columns.")

(defun egfx-browser--menu-spec-command (spec)
  "Extract the command symbol from transient suffix SPEC."
  (if (stringp (nth 1 spec))
      (nth 2 spec)
    (nth 1 spec)))

(defun egfx-browser--menu-key-vec (key-str)
  "Convert kbd string KEY-STR into a key vector, or nil."
  (let ((parsed (and (stringp key-str) (ignore-errors (kbd key-str)))))
    (and parsed (> (length parsed) 0) (vconcat parsed))))

(defun egfx-browser--menu-vec-conflicts-p (vec used-vecs)
  "Return non-nil if VEC equals or prefix-collides with any vector in USED-VECS."
  (let ((vlen (length vec)))
    (cl-some
     (lambda (u)
       (let ((m (min vlen (length u))))
         (and (> m 0)
              (let ((same t)
                    (i 0))
                (while (and same (< i m))
                  (unless (equal (aref vec i) (aref u i))
                    (setq same nil))
                  (setq i (1+ i)))
                same))))
     used-vecs)))

(defun egfx-browser--menu-displayable-vec-p (vec)
  "Return non-nil when key vector VEC is a keyboard chord usable in `transient'."
  (and (vectorp vec)
       (> (length vec) 0)
       (not (egfx-browser--key-is-escape-p vec))
       (cl-every
        (lambda (ev)
          (not (or (eq ev 'remap)
                   (and (symbolp ev)
                        (string-match-p
                         "\\`\\(?:.*-\\)?\\(?:mouse\\|wheel\\|drag\\|double-mouse\\|triple-mouse\\)"
                         (symbol-name ev))))))
        (append vec nil))))

(defun egfx-browser--menu-collect-own-bindings (keymap &optional prefix)
  "Collect `(VEC . CMD)' pairs directly defined on KEYMAP (ignoring its parent)."
  (let ((acc nil))
    (when (keymapp keymap)
      (let ((saved-parent (keymap-parent keymap)))
        (unwind-protect
            (progn
              (set-keymap-parent keymap nil)
              (map-keymap
               (lambda (ev def)
                 (let ((vec (vconcat prefix (vector ev))))
                   (cond
                    ((keymapp def)
                     (setq acc (nconc acc (egfx-browser--menu-collect-own-bindings def vec))))
                    ((and (symbolp def) (not (null def))
                          (egfx-browser--menu-displayable-vec-p vec))
                     (setq acc (nconc acc (list (cons vec def))))))))
               keymap))
          (set-keymap-parent keymap saved-parent))))
    acc))

(defun egfx-browser--menu-collect-user-keys (active-map)
  "Return hash table `CMD -> (KEY-STR ...)' of active user-customized bindings."
  (let ((tbl (make-hash-table :test #'eq))
        (candidates nil))
    ;; 1. Direct bindings added on `egfx-browser-mode-map' (keymap-set / use-package :bind).
    (dolist (pair (egfx-browser--menu-collect-own-bindings egfx-browser-mode-map))
      (push pair candidates))
    ;; 2. Declarative overrides from `egfx-browser-keybindings'.
    (dolist (entry egfx-browser-keybindings)
      (when (and (consp entry) (cdr entry))
        (when-let* ((vec (egfx-browser--key-vec (if (stringp (car entry))
                                                    (car entry)
                                                  (key-description (car entry))))))
          (when (egfx-browser--menu-displayable-vec-p vec)
            (push (cons vec (cdr entry)) candidates)))))
    ;; Preserve declaration order (direct mode-map first, then keybindings alist).
    (dolist (pair (nreverse candidates))
      (let ((vec (car pair))
            (cmd (cdr pair)))
        (when (eq (lookup-key active-map vec) cmd)
          (let ((kstr (key-description vec)))
            (unless (member kstr (gethash cmd tbl))
              (puthash cmd (append (gethash cmd tbl) (list kstr)) tbl))))))
    tbl))

(defun egfx-browser--menu-key-score (vec)
  "Lower score means nicer primary shortcut for `transient' display."
  (let* ((kstr (key-description vec))
         (len (length vec))
         (has-super (string-match-p "\\bs-" kstr))
         (has-meta (string-match-p "\\bM-" kstr))
         (has-ctrl (string-match-p "\\bC-" kstr))
         (is-special (string-match-p "<.*>" kstr)))
    (+ (* len 10)
       (if has-super 100 0)
       (if has-meta 40 0)
       (if has-ctrl 20 0)
       (if is-special 15 0))))

(defun egfx-browser--menu-fallback-key (cmd active-map used-vecs)
  "Find the best active non-conflicting key for CMD in ACTIVE-MAP, or nil."
  (let* ((raw (where-is-internal cmd (list active-map)))
         (cands nil))
    (dolist (k raw)
      (let ((vec (vconcat k)))
        (when (and (egfx-browser--menu-displayable-vec-p vec)
                   (eq (lookup-key active-map vec) cmd)
                   (not (egfx-browser--menu-vec-conflicts-p vec used-vecs)))
          (push vec cands))))
    (when cands
      (setq cands (sort cands (lambda (a b)
                                (< (egfx-browser--menu-key-score a)
                                   (egfx-browser--menu-key-score b)))))
      (key-description (car cands)))))

(defun egfx-browser--menu-resolve-groups (groups-spec &optional active-map)
  "Resolve GROUPS-SPEC against ACTIVE-MAP so `?' mirrors user keybindings 1:1.
Two-pass allocation reserves user-overridden keys across all columns before
assigning preset defaults so cross-column prefix overrides (e.g. binding `<'
over `< <') never collide."
  (when (fboundp 'egfx-browser--ensure-keymap-synced)
    (egfx-browser--ensure-keymap-synced))
  (let* ((kmap (or active-map (egfx-browser--active-mode-map)))
         (user-tbl (egfx-browser--menu-collect-user-keys kmap))
         (ng (length groups-spec))
         (resolved (make-vector ng nil))
         (used-vecs nil))
    ;; Initialize per-group mutable vectors of resolved specs (nil = unresolved).
    (dotimes (gi ng)
      (aset resolved gi (make-vector (length (nth gi groups-spec)) nil)))
    ;; Pass 1: Claim keys for commands that have explicit user overrides.
    (let ((claimed-cmds (make-hash-table :test #'eq)))
      (dotimes (gi ng)
        (let ((items (nth gi groups-spec))
              (rvec (aref resolved gi)))
          (cl-loop for spec in items
                   for ii from 0
                   do (let* ((cmd (egfx-browser--menu-spec-command spec))
                             (ukeys (and (not (gethash cmd claimed-cmds))
                                         (gethash cmd user-tbl))))
                        (when ukeys
                          (let ((pick (cl-find-if
                                       (lambda (ks)
                                         (let ((v (egfx-browser--menu-key-vec ks)))
                                           (and v (not (egfx-browser--menu-vec-conflicts-p v used-vecs)))))
                                       ukeys)))
                            (when pick
                              (puthash cmd t claimed-cmds)
                              (push (egfx-browser--menu-key-vec pick) used-vecs)
                              (aset rvec ii (cons pick (cdr spec)))))))))))
    ;; Pass 2: Assign remaining entries (default key if still bound -> fallback -> omit).
    (dotimes (gi ng)
      (let ((items (nth gi groups-spec))
            (rvec (aref resolved gi)))
        (cl-loop for spec in items
                 for ii from 0
                 when (null (aref rvec ii))
                 do (let* ((def-key (car spec))
                           (def-vec (egfx-browser--menu-key-vec def-key))
                           (cmd (egfx-browser--menu-spec-command spec))
                           (bound-at-def (and def-vec (lookup-key kmap def-vec)))
                           (chosen
                            (cond
                             ;; Default key still points to this exact command & doesn't collide
                             ((and def-vec
                                   (eq bound-at-def cmd)
                                   (not (egfx-browser--menu-vec-conflicts-p def-vec used-vecs)))
                              def-key)
                             ;; Command has another live key in active-map
                             ((egfx-browser--menu-fallback-key cmd kmap used-vecs))
                             ;; Completely unbound key with no collision: still invocable via menu
                             ((and def-vec
                                   (null bound-at-def)
                                   (not (egfx-browser--menu-vec-conflicts-p def-vec used-vecs)))
                              def-key)
                             (t nil))))
                      (when chosen
                        (push (egfx-browser--menu-key-vec chosen) used-vecs)
                        (aset rvec ii (cons chosen (cdr spec))))))))
    (cl-loop for gi below ng
             collect (delq nil (append (aref resolved gi) nil)))))

(defun egfx-browser--menu-group-children (prefix groups-spec group-idx)
  "Build dynamic `transient' children for GROUP-IDX of PREFIX."
  (when (or (= group-idx 0)
            (not (eq (car-safe egfx-browser--menu-resolved-cache) prefix)))
    (setq egfx-browser--menu-resolved-cache
          (cons prefix (egfx-browser--menu-resolve-groups groups-spec))))
  (transient-parse-suffixes prefix (nth group-idx (cdr egfx-browser--menu-resolved-cache))))

(transient-define-prefix egfx-browser-vimium-menu ()
  "Interactive 1:1 Vimium keybinding cheatsheet & command menu for `egfx-browser'.
Dynamically reflects `egfx-browser-keybindings' and `egfx-browser-mode-map'."
  [["Navigate (Vimium)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 0))]
   ["Tabs (g0/g$ first/last)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 1))]
   ["Scroll, Hints & Find"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 2))]]
  [["Library & Page"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 3))]
   ["Emacs & Copy (y ...)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 4))]
   ["Sub-Menus & Tools"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-vimium-menu egfx-browser--vimium-menu-specs 5))]]
  (interactive)
  (setq egfx-browser--menu-resolved-cache nil)
  (egfx-browser--menu-setup 'egfx-browser-vimium-menu))

(transient-define-prefix egfx-browser-menu ()
  "Interactive 1:1 keybinding cheatsheet & command menu for `egfx-browser'.
Every key displayed here mirrors `egfx-browser-mode-map' (including user
overrides via `egfx-browser-keybindings' or `keymap-set').  Automatically opens
`egfx-browser-vimium-menu' when `egfx-browser-keymap-style' is `vimium'."
  [["Navigate"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 0))]
   ["Tabs (s-1..9 / C-TAB)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 1))]
   ["Page & View"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 2))]]
  [["Library (Hub / C-u full)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 3))]
   ["Emacs & Copy (y ...)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 4))]
   ["Sub-Menus & Tools (direct!)"
    :class transient-column
    :setup-children (lambda (_) (egfx-browser--menu-group-children
                                 'egfx-browser-menu egfx-browser--default-menu-specs 5))]]
  (interactive)
  (setq egfx-browser--menu-resolved-cache nil)
  (egfx-browser--menu-setup
   (if (eq egfx-browser-keymap-style 'vimium)
       'egfx-browser-vimium-menu
     'egfx-browser-menu)))

(provide 'egfx-browser-menu)
;;; egfx-browser-menu.el ends here
