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
  "Obsolete legacy `transient' display option for TTY or `text' engine fallback.
GUI frames with EGAF active use the built-in EGAF GPU Command Palette."
  :type '(choice (const :tag "Floating child frame (no page resize)" child-frame)
                 (const :tag "Bottom side window (default transient)" side-window))
  :group 'egfx-browser)
(make-obsolete-variable 'egfx-browser-menu-display 'egfx-browser-chrome-engine "0.8.0")

(declare-function egfx-browser--shell-active-p "egfx-browser-shell" (&optional window))
(declare-function egfx-browser--cmd-egaf-open "egfx-browser-shell" (&optional view))
(declare-function egfx-browser--effective-chrome-layout "egfx-browser-tabs" ())
(declare-function egfx-browser-chrome-layout-set "egfx-browser-tabs" (layout))
(declare-function egfx-browser-password-fill "egfx-browser-passwords" (&optional choose))
(declare-function egfx-browser-password-generate "egfx-browser-passwords" (&optional passphrase length))
(declare-function egfx-browser-passwords "egfx-browser-passwords" (&optional query))
(declare-function egfx-browser-import-passwords-csv "egfx-browser-passwords" (file))
(declare-function egfx-browser-sync-status "egfx-browser-sync" ())
(declare-function egfx-browser-sync-now "egfx-browser-sync" ())
(declare-function egfx-browser-sync-join "egfx-browser-sync" (sync-key &optional backend target device-name))
(declare-function egfx-browser-send-tab-to-device "egfx-browser-sync" (&optional target-device url title))

(declare-function egfx-mesh "egfx-mesh" ())
(declare-function egfx-mesh-shell "egfx-mesh" (&optional node name cwd))
(declare-function egfx-mesh-find-file "egfx-mesh" (node path &optional line col))
(declare-function egfx-mesh-rg "egfx-mesh" (query &optional node dir glob))
(declare-function egfx-mesh-inbox "egfx-mesh" ())
(declare-function egfx-mesh-open-cockpit "egfx-mesh" ())

(defconst egfx-browser--menu-prefixes
  '(egfx-browser-menu
    egfx-browser-vimium-menu
    egfx-browser-group-menu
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
  (if (not (and (eq (with-suppressed-warnings ((obsolete egfx-browser-menu-display))
                      egfx-browser-menu-display)
                    'child-frame)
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

(defun egfx-browser--menu-prefix-to-view (prefix)
  "Map transient PREFIX symbol to EGAF Command Palette view symbol, or nil."
  (pcase prefix
    ((or 'egfx-browser-menu 'egfx-browser-vimium-menu) 'main)
    ('egfx-browser-group-menu 'group)
    ('egfx-browser-session-menu 'session)
    ('egfx-browser-privacy-menu 'privacy)
    ('egfx-browser-tools-menu 'tools)
    (_ nil)))

(defun egfx-browser--menu-use-egaf-p (prefix)
  "Return non-nil when PREFIX should render via the EGAF GPU Command Palette."
  (and (egfx-browser--menu-prefix-to-view prefix)
       (fboundp 'egfx-browser--shell-active-p)
       (egfx-browser--shell-active-p)
       (fboundp 'egfx-browser--cmd-egaf-open)
       (not (eq (with-suppressed-warnings ((obsolete egfx-browser-menu-display))
                  egfx-browser-menu-display)
                'side-window))))

(defun egfx-browser--menu-setup (prefix)
  "Open EGAF GPU Command Palette on GUI frames, or `transient' PREFIX fallback."
  (egfx-browser--menu-prepare)
  (if (egfx-browser--menu-use-egaf-p prefix)
      (egfx-browser--cmd-egaf-open (egfx-browser--menu-prefix-to-view prefix))
    (let* ((disp (with-suppressed-warnings ((obsolete egfx-browser-menu-display))
                   egfx-browser-menu-display))
           (cf-p (and (eq disp 'child-frame)
                      (display-graphic-p)))
           (transient-mode-line-format
            (if cf-p nil (default-value 'transient-mode-line-format)))
           (transient-display-buffer-action
            (if cf-p
                '(egfx-browser--menu-display-buffer
                  (dedicated . t)
                  (inhibit-same-window . t)
                  (inhibit-switch-frame . t))
              (default-value 'transient-display-buffer-action))))
      (transient-setup prefix))))

(defun egfx-browser--menu-prepare ()
  "Ensure browser buffer focus and buffer-local `transient' display action."
  (egfx-browser--prefs-ensure-hydrated)
  (when (fboundp 'egfx-browser--ensure-keymap-synced)
    (egfx-browser--ensure-keymap-synced))
  (when (and (fboundp 'egfx-browser--session-toast-live-p)
             (egfx-browser--session-toast-live-p)
             (fboundp 'egfx-browser--session-toast-close))
    (egfx-browser--session-toast-close))
  (let ((tbuf (cond
               ((derived-mode-p 'egfx-browser-mode) (current-buffer))
               ((fboundp 'egfx-browser--active-browser-buffer)
                (egfx-browser--active-browser-buffer))
               (t nil))))
    (when (buffer-live-p tbuf)
      (with-current-buffer tbuf
        (setq egfx-browser--menu-source-buffer tbuf)
        (when egfx-browser--web-focused
          (egfx-browser-focus-emacs))
        (setq-local transient-mode-line-format
                    (if (and (eq (with-suppressed-warnings ((obsolete egfx-browser-menu-display))
                                   egfx-browser-menu-display)
                                 'child-frame)
                             (display-graphic-p))
                        nil
                      (default-value 'transient-mode-line-format)))
        (setq-local transient-display-buffer-action
                    '(egfx-browser--menu-display-buffer
                      (dedicated . t)
                      (inhibit-same-window . t)
                      (inhibit-switch-frame . t)))))))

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
    (let ((bm (egfx-browser--bookmarked-buffer-p)))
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
  "Return dynamic label showing configured chrome layout."
  (format "Sidebar / Layout [%s]"
          (if (fboundp 'egfx-browser--effective-chrome-layout)
              (egfx-browser--effective-chrome-layout)
            'topbar)))

(defun egfx-browser--menu-group-label ()
  "Return dynamic label showing current tab group or active group count."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let* ((gid (and (boundp 'egfx-browser--group-id) egfx-browser--group-id))
           (grp (and (stringp gid) (not (string-empty-p gid))
                     (fboundp 'egfx-browser--group-get)
                     (egfx-browser--group-get gid)))
           (cnt (if (fboundp 'egfx-browser-group-list)
                    (length (egfx-browser-group-list))
                  0)))
      (cond
       (grp (format "Tab Groups [%s]..." (or (plist-get grp :title) "Group")))
       ((> cnt 0) (format "Tab Groups (%d)..." cnt))
       (t "Tab Groups...")))))

(defun egfx-browser--menu-group-heading ()
  "Return dynamic heading for `egfx-browser-group-menu'."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let* ((gid (and (boundp 'egfx-browser--group-id) egfx-browser--group-id))
           (grp (and (stringp gid) (not (string-empty-p gid))
                     (fboundp 'egfx-browser--group-get)
                     (egfx-browser--group-get gid)))
           (cnt (if (fboundp 'egfx-browser-group-list)
                    (length (egfx-browser-group-list))
                  0)))
      (if grp
          (format "Tab Groups (s / s-g) · current: %s (%d total)"
                  (or (plist-get grp :title) "Group") cnt)
        (format "Tab Groups (s / s-g) · %d active" cnt)))))

(defun egfx-browser--menu-tab-style-label ()
  "Return dynamic label for switching `egfx-browser-chrome-layout'."
  (format "Chrome layout [%s]"
          (if (fboundp 'egfx-browser--effective-chrome-layout)
              (egfx-browser--effective-chrome-layout)
            'topbar)))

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

(defun egfx-browser--menu-cap-proc-p ()
  "Return non-nil when `proc' Keep-Alive capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "proc")))

(defun egfx-browser--menu-cap-memory-p ()
  "Return non-nil when `memory' Page Memory capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "memory")))

(defun egfx-browser--menu-cap-watch-p ()
  "Return non-nil when `watch' Page Watchers capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "watch")))

(defun egfx-browser--menu-cap-vault-p ()
  "Return non-nil when `vault' Encrypted Password Vault capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "vault")))

(defun egfx-browser--menu-cap-sync-p ()
  "Return non-nil when `sync' E2EE Cross-Device Sync capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "sync")))

(defun egfx-browser--menu-cap-syscall-p ()
  "Return non-nil when `syscall' Quick Actions capability is available."
  (and (fboundp 'egfx-browser--client-ui-capability-p)
       (egfx-browser--client-ui-capability-p "syscall")))

(defun egfx-browser--menu-kernel-section-label ()
  "Return dynamic heading for broker-backed automation commands."
  (if (or (egfx-browser--menu-cap-proc-p)
          (egfx-browser--menu-cap-memory-p)
          (egfx-browser--menu-cap-watch-p)
          (egfx-browser--menu-cap-syscall-p))
      "Keep Alive, Memory & Actions"
    "Remote Control (Rust kernel offline)"))

(defun egfx-browser--menu-quick-action-label ()
  "Return dynamic label showing quick-action recording state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (if (and (boundp 'egfx-browser--syscall-recording)
             egfx-browser--syscall-recording)
        "Save quick action [REC]"
      "Record quick action")))

;; ---------------------------------------------------------------------------
;; Sub-menus (Direct Prefixes: `s' Tab Groups, `M' Workspace/Remote, `A' Privacy, `G' Tools)
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-group-menu ()
  "Create, organize, collapse, recolor, and archive colored Tab Groups (`s' / `s-g')."
  [:description egfx-browser--menu-group-heading
   ["Organize Tabs"
    ("n" "New group from current tab" egfx-browser-group-create)
    ("a" "Add current tab to group" egfx-browser-group-add-tab)
    ("r" "Remove current tab from group" egfx-browser-group-remove-tab)
    ("t" "Open new tab in group" egfx-browser-group-new-tab)]
   ["Manage Groups"
    ("c" "Collapse / expand group" egfx-browser-group-toggle-collapse)
    ("R" "Rename group" egfx-browser-group-rename)
    ("C" "Change group color" egfx-browser-group-set-color)
    ("A" "Archive group to bookmarks" egfx-browser-group-archive-to-bookmarks)
    ("u" "Ungroup tabs (keep open)" egfx-browser-group-ungroup)
    ("X" "Close all tabs in group" egfx-browser-group-close)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-group-menu))

(transient-define-prefix egfx-browser-session-menu ()
  "Manage Spaces, recovery snapshots, remote hosts, and background engine (`M')."
  [["Spaces & Recovery (M ...)"
    ("S" "Switch Space" egfx-browser-space-switch)
    ("N" "New Space (Tabs + Profile + Proxy)" egfx-browser-space-create)
    ("C" "Configure Space profile / route" egfx-browser-space-configure)
    ("f" "Duplicate Space" egfx-browser-session-fork)
    ("X" "Delete Space" egfx-browser-session-delete)
    ("r" "Restore previous session" egfx-browser-session-restore)
    ("v" "Save snapshot" egfx-browser-session-save)
    ("l" "Saved snapshots" egfx-browser-session-list)
    ("T" "Send tab to other device" egfx-browser-send-tab-to-device
     :if egfx-browser--menu-cap-sync-p)]
   ["Remote Hosts"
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
     :if egfx-browser--menu-remote-connected-p)]
   [:description egfx-browser--menu-kernel-section-label
    ("g" egfx-browser-keep-alive-toggle
     :description egfx-browser--menu-keep-alive-label
     :if egfx-browser--menu-cap-proc-p)
    ("P" "Background pages" egfx-browser-process-list
     :if egfx-browser--menu-cap-proc-p)
    ("+" "Index current page" egfx-browser-memory-index-page
     :if egfx-browser--menu-cap-memory-p)
    ("/" "Search page memory" egfx-browser-memory-search
     :if egfx-browser--menu-cap-memory-p)
    ("=" "Changes since last visit" egfx-browser-memory-diff
     :if egfx-browser--menu-cap-memory-p)
    ("w" "Watch page changes" egfx-browser-watch-add
     :if egfx-browser--menu-cap-watch-p)
    ("W" "Watched pages" egfx-browser-watch-list
     :if egfx-browser--menu-cap-watch-p)
    ("a" egfx-browser-syscall-record
     :description egfx-browser--menu-quick-action-label
     :if egfx-browser--menu-cap-syscall-p)
    ("A" "Run quick action" egfx-browser-syscall-run
     :if egfx-browser--menu-cap-syscall-p)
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
  [["Passwords & Account Sync"
    ("f" "Autofill password / 2FA (C-c C-p)" egfx-browser-password-fill)
    ("g" "Generate strong password" egfx-browser-password-generate
     :if egfx-browser--menu-cap-vault-p)
    ("w" "Saved passwords vault" egfx-browser-passwords
     :if egfx-browser--menu-cap-vault-p)
    ("V" "Import passwords CSV" egfx-browser-import-passwords-csv
     :if egfx-browser--menu-cap-vault-p)
    ("Y" "Account Sync & devices..." egfx-browser-sync-status
     :if egfx-browser--menu-cap-sync-p)
    ("y" "Sync across devices now" egfx-browser-sync-now
     :if egfx-browser--menu-cap-sync-p)
    ("J" "Join Sync with Sync Key..." egfx-browser-sync-join
     :if egfx-browser--menu-cap-sync-p)]
   ["Logins, Cookies & Bookmarks"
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
    ("U" "Site User-Agent override" egfx-browser-set-site-user-agent)
    ("p" "Set HTTP / SOCKS5 proxy" egfx-browser-set-proxy)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-privacy-menu))

(transient-define-prefix egfx-browser-tools-menu ()
  "Export, DevTools, Console REPL, UserScripts, and integration tools (`G')."
  [["Export & Capture (G ...)"
    ("o" "Open local file (PDF/HTML/...)" egfx-browser-open-file)
    ("p" "Print page" egfx-browser-print)
    ("P" "Export PDF (C-u 1-page)" egfx-browser-export-pdf)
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
     ("s" egfx-browser-group-menu :description egfx-browser--menu-group-label)
     ("x" "Close tab (s-w)" egfx-browser-close)
     ("|" "Split View (side-by-side)" egfx-browser-split-toggle)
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
     ("y M" "Copy Markdown link" egfx-browser-copy-markdown-link)
     ("y O" "Copy Org link" egfx-browser-copy-org-link)
     ("y f" "Hint copy link URL" egfx-browser-hint-yank)
     ("y c" "Hint copy code block" egfx-browser-hint-copy-code)
     ("y T" "Hint copy table" egfx-browser-hint-copy-table)
     ("y p" "Hint copy paragraph/block" egfx-browser-hint-copy-element)
     ("c" "Caret / visual select" egfx-browser-caret-mode)
     ("y s" "Copy page selection (M-w)" egfx-browser-copy-selection)
     ("y a" "Selection actions..." egfx-browser-selection-act)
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
     ("s" egfx-browser-group-menu :description egfx-browser--menu-group-label)
     ("u" "Undo closed tab (s-T)" egfx-browser-undo-close)
     ("c" "Duplicate tab" egfx-browser-duplicate)
     ("x" egfx-browser-toggle-pin :description egfx-browser--menu-pin-label)
     ("z" "Suspend tab (free RAM)" egfx-browser-suspend)
     ("q" "Close tab (s-w)" egfx-browser-close)
     ("|" "Split View (side-by-side)" egfx-browser-split-toggle)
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
     ("y M" "Copy Markdown link" egfx-browser-copy-markdown-link)
     ("y O" "Copy Org link" egfx-browser-copy-org-link)
     ("y f" "Hint copy link URL" egfx-browser-hint-yank)
     ("y c" "Hint copy code block" egfx-browser-hint-copy-code)
     ("y T" "Hint copy table" egfx-browser-hint-copy-table)
     ("y p" "Hint copy paragraph/block" egfx-browser-hint-copy-element)
     ("C" "Caret / visual select" egfx-browser-caret-mode)
     ("y s" "Copy page selection (M-w)" egfx-browser-copy-selection)
     ("y a" "Selection actions..." egfx-browser-selection-act)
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

(defun egfx-browser--menu-spec-eval-entry (spec)
  "Normalize transient suffix SPEC into plist `(:key :label :cmd :subview)'."
  (let* ((k (car spec))
         (second (nth 1 spec))
         (cmd (if (stringp second) (nth 2 spec) second))
         (rest-pl (if (stringp second) (nthcdr 3 spec) (nthcdr 2 spec)))
         (pred (plist-get rest-pl :if))
         (desc-fn (plist-get rest-pl :description)))
    (when (or (null pred)
              (and (functionp pred) (ignore-errors (funcall pred))))
      (let* ((raw-lbl (cond
                       ((stringp second) second)
                       ((functionp desc-fn) (or (ignore-errors (funcall desc-fn)) (symbol-name cmd)))
                       ((stringp desc-fn) desc-fn)
                       (t (symbol-name cmd))))
             (subview (egfx-browser--menu-prefix-to-view cmd)))
        (list :key k :label raw-lbl :cmd cmd :subview subview)))))

(defconst egfx-browser--group-menu-columns
  '(("Organize Tabs"
     ("n" "New group from current tab" egfx-browser-group-create)
     ("a" "Add current tab to group" egfx-browser-group-add-tab)
     ("r" "Remove current tab from group" egfx-browser-group-remove-tab)
     ("t" "Open new tab in group" egfx-browser-group-new-tab))
    ("Manage Groups"
     ("c" "Collapse / expand group" egfx-browser-group-toggle-collapse)
     ("R" "Rename group" egfx-browser-group-rename)
     ("C" "Change group color" egfx-browser-group-set-color)
     ("A" "Archive group to bookmarks" egfx-browser-group-archive-to-bookmarks)
     ("u" "Ungroup tabs (keep open)" egfx-browser-group-ungroup)
     ("X" "Close all tabs in group" egfx-browser-group-close)))
  "Declarative columns for Tab Groups sub-panel (`s' / `s-g').")

(defconst egfx-browser--session-menu-columns
  '(("Spaces & Recovery"
     ("S" "Switch Space" egfx-browser-space-switch)
     ("N" "New Space (Tabs + Profile + Proxy)" egfx-browser-space-create)
     ("C" "Configure Space profile / route" egfx-browser-space-configure)
     ("f" "Duplicate Space" egfx-browser-session-fork)
     ("X" "Delete Space" egfx-browser-session-delete)
     ("r" "Restore previous session" egfx-browser-session-restore)
     ("v" "Save snapshot" egfx-browser-session-save)
     ("l" "Saved snapshots" egfx-browser-session-list)
     ("T" "Send tab to other device" egfx-browser-send-tab-to-device
      :if egfx-browser--menu-cap-sync-p))
    ("Remote, Memory & Actions"
     ("c" egfx-browser-remote-connect :description egfx-browser--menu-remote-label)
     ("e" egfx-browser-remote-egress-toggle :description egfx-browser--menu-remote-route-label
      :if egfx-browser--menu-remote-connected-p)
     ("F" "Open remote file…" egfx-browser-remote-open-file
      :if egfx-browser--menu-remote-connected-p)
     ("D" "Download to remote…" egfx-browser-remote-download
      :if egfx-browser--menu-remote-connected-p)
     ("x" "Disconnect remote" egfx-browser-remote-disconnect
      :if egfx-browser--menu-remote-connected-p)
     ("g" egfx-browser-keep-alive-toggle :description egfx-browser--menu-keep-alive-label
      :if egfx-browser--menu-cap-proc-p)
     ("P" "Background pages" egfx-browser-process-list
      :if egfx-browser--menu-cap-proc-p)
     ("+" "Index current page" egfx-browser-memory-index-page
      :if egfx-browser--menu-cap-memory-p)
     ("/" "Search page memory" egfx-browser-memory-search
      :if egfx-browser--menu-cap-memory-p)
     ("=" "Changes since last visit" egfx-browser-memory-diff
      :if egfx-browser--menu-cap-memory-p)
     ("w" "Watch page changes" egfx-browser-watch-add
      :if egfx-browser--menu-cap-watch-p)
     ("W" "Watched pages" egfx-browser-watch-list
      :if egfx-browser--menu-cap-watch-p)
     ("a" egfx-browser-syscall-record :description egfx-browser--menu-quick-action-label
      :if egfx-browser--menu-cap-syscall-p)
     ("A" "Run quick action" egfx-browser-syscall-run
      :if egfx-browser--menu-cap-syscall-p)
     ("R" egfx-browser-remote-control-toggle :description egfx-browser--menu-remote-control-label)))
  "Declarative columns for Spaces, Remote & Memory sub-panel (`M').")

(defconst egfx-browser--privacy-menu-columns
  '(("This Site & Profile"
     ("c" "Site cookies & storage" egfx-browser-site-cookies)
     ("x" "Clear this site data" egfx-browser-clear-site-data)
     ("D" "Forget this site (all)" egfx-browser-forget-site)
     ("a" egfx-browser-adblock-toggle-site :description egfx-browser--menu-adblock-label)
     ("r" "Remembered permissions" egfx-browser-permissions)
     ("R" "Reset site permissions" egfx-browser-reset-permissions)
     ("P" "Switch active profile" egfx-browser-profile-switch)
     ("O" "Open tab in profile" egfx-browser-open-in-profile)
     ("N" "Create new profile" egfx-browser-profile-create)
     ("L" "List profiles" egfx-browser-profile-list)
     ("K" "Delete profile" egfx-browser-profile-delete)
     ("X" "Clear profile browsing data" egfx-browser-clear-data))
    ("Passwords, Sync & Logins"
     ("f" "Autofill password / 2FA" egfx-browser-password-fill)
     ("g" "Generate strong password" egfx-browser-password-generate
      :if egfx-browser--menu-cap-vault-p)
     ("w" "Saved passwords vault" egfx-browser-passwords
      :if egfx-browser--menu-cap-vault-p)
     ("V" "Import passwords CSV" egfx-browser-import-passwords-csv
      :if egfx-browser--menu-cap-vault-p)
     ("Y" "Account Sync & devices" egfx-browser-sync-status
      :if egfx-browser--menu-cap-sync-p)
     ("y" "Sync across devices now" egfx-browser-sync-now
      :if egfx-browser--menu-cap-sync-p)
     ("J" "Join Sync with Sync Key" egfx-browser-sync-join
      :if egfx-browser--menu-cap-sync-p)
     ("I" "Import current site cookies" egfx-browser-import-site-cookies)
     ("B" "Import browser cookies" egfx-browser-import-browser-cookies)
     ("S" "Sync domain cookies" egfx-browser-sync-domain-cookies)
     ("F" "Import cookies.txt / JSON" egfx-browser-import-cookies-file)
     ("E" "Export cookies / storageState" egfx-browser-export-cookies)
     ("M" "Import browser bookmarks" egfx-browser-import-browser-bookmarks)
     ("t" "Toggle adblock globally" egfx-browser-adblock-toggle)
     ("i" "Import EasyList / hosts" egfx-browser-adblock-import-file)
     ("s" "Show adblock status" egfx-browser-adblock-status)
     ("u" "Set User-Agent (C-u global)" egfx-browser-set-user-agent)
     ("U" "Site User-Agent override" egfx-browser-set-site-user-agent)
     ("p" "Set HTTP / SOCKS5 proxy" egfx-browser-set-proxy)))
  "Declarative columns for Privacy, Profile & Network sub-panel (`A').")

(defconst egfx-browser--tools-menu-columns
  '(("Export, DevTools & Emacs"
     ("o" "Open local file (PDF/HTML)" egfx-browser-open-file)
     ("p" "Print page" egfx-browser-print)
     ("P" "Export PDF (C-u 1-page)" egfx-browser-export-pdf)
     ("s" "Screenshot PNG (C-u full)" egfx-browser-screenshot)
     ("h" "Save page HTML" egfx-browser-save-page)
     ("v" "View HTML source (C-u DOM)" egfx-browser-view-source)
     ("c" "Browser Console REPL" egfx-browser-console)
     ("d" "DevTools (<f12>, C-u detach)" egfx-browser-devtools)
     ("i" "Page security & info (I)" egfx-browser-page-info)
     ("u" "List UserScripts / Styles" egfx-browser-userscripts)
     ("U" "Reload UserScripts / Styles" egfx-browser-userscripts-reload)
     ("b" egfx-browser-browse-url-install :description egfx-browser--menu-browse-url-label))
    ("Appearance & Overrides"
     ("f" "Set custom fonts" egfx-browser-font-set)
     ("F" egfx-browser-font-toggle :description egfx-browser--menu-font-label)
     ("r" "Reset site font override" egfx-browser-font-reset-site)
     ("D" egfx-browser-dark-reader-set :description egfx-browser--menu-dark-engine-label)
     ("R" "Reset site color scheme" egfx-browser-color-scheme-reset-site)
     ("l" egfx-browser-chrome-layout-set :description egfx-browser--menu-tab-style-label)
     ("x" "Reset all overrides (this site)" egfx-browser-reset-site)
     ("S" "Settings & site overrides (,)" egfx-browser-settings)))
  "Declarative columns for Export, DevTools & Settings sub-panel (`G').")

(defun egfx-browser--menu-cmd-key (cmd resolved-groups fallback)
  "Find resolved live key string for CMD in RESOLVED-GROUPS, or FALLBACK."
  (or (cl-loop for grp in resolved-groups
               thereis (cl-loop for spec in grp
                                when (eq (egfx-browser--menu-spec-command spec) cmd)
                                return (car spec)))
      fallback))

(defun egfx-browser--menu-eval-columns (col-specs)
  "Evaluate declarative COL-SPECS into `((TITLE . ITEMS) ...)'."
  (mapcar (lambda (col)
            (cons (car col)
                  (delq nil (mapcar #'egfx-browser--menu-spec-eval-entry (cdr col)))))
          col-specs))

(defun egfx-browser--menu-page-toggles (resolved-groups buf)
  "Build live quick-toggle cards for current browser buffer BUF."
  (with-current-buffer (if (buffer-live-p buf) buf (egfx-browser--menu-target-buffer))
    (let* ((in-br (derived-mode-p 'egfx-browser-mode))
           (eff-dark (and in-br (egfx-browser--dark-mode-effective (current-buffer))))
           (font-on (and in-br (egfx-browser--font-override-effective (current-buffer))))
           (reader-on (and in-br egfx-browser--reader-active))
           (muted (and in-br egfx-browser--muted))
           (playing (and in-br egfx-browser--playing-audio))
           (bm (and in-br (egfx-browser--bookmarked-buffer-p (current-buffer))))
           (zoom-pct (round (* 100.0 (or (and in-br egfx-browser--zoom) 1.0)))))
      (list
       (list :id 'toggle-theme
             :key (egfx-browser--menu-cmd-key 'egfx-browser-color-scheme-toggle resolved-groups "d")
             :label "Theme"
             :state (if (eq eff-dark 'dark) "Dark" "Light")
             :active (eq eff-dark 'dark)
             :tone (if (eq eff-dark 'dark) 'accent 'muted)
             :cmd 'egfx-browser-color-scheme-toggle)
       (list :id 'toggle-font
             :key (egfx-browser--menu-cmd-key 'egfx-browser-font-toggle resolved-groups "a")
             :label "Font"
             :state (if font-on "ON" "off")
             :active font-on
             :tone (if font-on 'ok 'muted)
             :cmd 'egfx-browser-font-toggle)
       (list :id 'toggle-reader
             :key (egfx-browser--menu-cmd-key 'egfx-browser-reader-mode resolved-groups "R")
             :label "Reader"
             :state (if reader-on "ON" "off")
             :active reader-on
             :tone (if reader-on 'accent 'muted)
             :cmd 'egfx-browser-reader-mode)
       (list :id 'toggle-audio
             :key (egfx-browser--menu-cmd-key 'egfx-browser-toggle-mute resolved-groups "m")
             :label "Audio"
             :state (cond (muted "Muted") (playing "Playing") (t "On"))
             :active (or muted playing)
             :tone (cond (muted 'warn) (playing 'ok) (t 'muted))
             :cmd 'egfx-browser-toggle-mute)
       (list :id 'toggle-bm
             :key (egfx-browser--menu-cmd-key 'egfx-browser-bookmark-toggle resolved-groups "b")
             :label "Bookmark"
             :state (if bm "Saved" "Save")
             :active bm
             :tone (if bm 'warn 'muted)
             :cmd 'egfx-browser-bookmark-toggle)
       (list :id 'toggle-zoom
             :kind 'zoom
             :key-out (egfx-browser--menu-cmd-key 'egfx-browser-zoom-out resolved-groups "-")
             :key-reset (egfx-browser--menu-cmd-key 'egfx-browser-zoom-reset resolved-groups "0")
             :key-in (egfx-browser--menu-cmd-key 'egfx-browser-zoom-in resolved-groups "+")
             :label "Zoom"
             :state (format "%d%%" zoom-pct)
             :active (/= zoom-pct 100))))))

(defun egfx-browser--menu-view-data (view &optional buf)
  "Build structured EGAF Command Palette data plist for VIEW on browser BUF.
VIEW is one of `main', `group', `session', `privacy', or `tools'."
  (let ((tbuf (if (and (bufferp buf) (buffer-live-p buf))
                  buf
                (egfx-browser--menu-target-buffer))))
    (with-current-buffer tbuf
      (let* ((egfx-browser--menu-source-buffer tbuf)
             (url (and (derived-mode-p 'egfx-browser-mode) egfx-browser--url))
             (host (or (and (stringp url) (fboundp 'egfx-browser--short-host)
                            (egfx-browser--short-host url))
                       "")))
        (pcase view
          ('group
           (let* ((cols (egfx-browser--menu-eval-columns egfx-browser--group-menu-columns))
                  (items (apply #'append (mapcar #'cdr cols))))
             (list :view 'group
                   :title "Tab Groups"
                   :subtitle (egfx-browser--menu-group-heading)
                   :columns cols
                   :all-items items)))
          ('session
           (let* ((cols (egfx-browser--menu-eval-columns egfx-browser--session-menu-columns))
                  (items (apply #'append (mapcar #'cdr cols))))
             (list :view 'session
                   :title "Spaces, Remote & Memory"
                   :subtitle (format "Active Space: %s"
                                     (if (fboundp 'egfx-browser--active-session)
                                         (egfx-browser--active-session)
                                       "default"))
                   :columns cols
                   :all-items items)))
          ('privacy
           (let* ((cols (egfx-browser--menu-eval-columns egfx-browser--privacy-menu-columns))
                  (items (apply #'append (mapcar #'cdr cols))))
             (list :view 'privacy
                   :title "Privacy, Profile & Network"
                   :subtitle (egfx-browser--menu-privacy-label)
                   :columns cols
                   :all-items items)))
          ('tools
           (let* ((cols (egfx-browser--menu-eval-columns egfx-browser--tools-menu-columns))
                  (items (apply #'append (mapcar #'cdr cols))))
             (list :view 'tools
                   :title "Export, DevTools & Settings"
                   :subtitle (if (string-empty-p host) "Browser tools" host)
                   :columns cols
                   :all-items items)))
          (_
           (let* ((specs (if (eq egfx-browser-keymap-style 'vimium)
                             egfx-browser--vimium-menu-specs
                           egfx-browser--default-menu-specs))
                  (resolved (egfx-browser--menu-resolve-groups specs))
                  (all-raw (delq nil
                                 (cl-loop for grp in resolved
                                          append (mapcar #'egfx-browser--menu-spec-eval-entry grp))))
                  (by-cmd (let ((ht (make-hash-table :test #'eq)))
                            (dolist (it all-raw)
                              (puthash (plist-get it :cmd) it ht))
                            ht))
                  (pick (lambda (cmd &optional clean-lbl hint)
                          (when-let* ((it (gethash cmd by-cmd)))
                            (list :key (plist-get it :key)
                                  :label (or clean-lbl (plist-get it :label))
                                  :hint hint
                                  :cmd cmd
                                  :subview (plist-get it :subview)))))
                  (col-nav
                   (delq nil
                         (list (funcall pick 'egfx-browser-goto "Open / Search")
                               (funcall pick 'egfx-browser-edit-url "Edit URL" "s-l")
                               (funcall pick 'egfx-browser-back "Back" "s-[")
                               (funcall pick 'egfx-browser-forward "Forward" "s-]")
                               (funcall pick 'egfx-browser-tab-history "Tab history")
                               (funcall pick 'egfx-browser-reload "Reload" "C-u hard")
                               (funcall pick 'egfx-browser-hint-follow "Link Hints")
                               (funcall pick 'egfx-browser-hint-follow-background "Link Hints (bg)")
                               (funcall pick 'egfx-browser-find "Find in page"))))
                  (col-tabs
                   (delq nil
                         (list (funcall pick 'egfx-browser-open "New tab" "s-t")
                               (funcall pick 'egfx-browser-open-background "New bg tab")
                               (funcall pick 'egfx-browser-switch-tab "Omni-Switcher")
                               (funcall pick 'egfx-browser-tabs "Toggle Sidebar" "s-b")
                               (funcall pick 'egfx-browser-split-toggle "Split View")
                               (funcall pick 'egfx-browser-toggle-pin
                                        "Pin tab"
                                        (when (and (derived-mode-p 'egfx-browser-mode)
                                                   egfx-browser--pinned)
                                          "ON"))
                               (funcall pick 'egfx-browser-suspend "Suspend tab")
                               (funcall pick 'egfx-browser-undo-close "Undo close" "s-T")
                               (funcall pick 'egfx-browser-close "Close tab" "s-w"))))
                  (col-lib
                   (delq nil
                         (list (funcall pick 'egfx-browser-bookmarks "Bookmarks")
                               (funcall pick 'egfx-browser-history "History")
                               (funcall pick 'egfx-browser-downloads "Downloads")
                               (funcall pick 'egfx-browser-edit-field "Edit field in Emacs")
                               (funcall pick 'egfx-browser-copy-url "Copy URL")
                               (funcall pick 'egfx-browser-hint-yank "Hint copy link")
                               (funcall pick 'egfx-browser-clip-org "Clip -> Org")
                               (funcall pick 'egfx-browser-settings "Settings & overrides")
                               (funcall pick 'egfx-browser-page-info "Page security & info"))))
                  (gid (and (derived-mode-p 'egfx-browser-mode)
                            (boundp 'egfx-browser--group-id)
                            egfx-browser--group-id))
                  (grp (and (stringp gid) (not (string-empty-p gid))
                            (fboundp 'egfx-browser--group-get)
                            (egfx-browser--group-get gid)))
                  (gcnt (if (fboundp 'egfx-browser-group-list)
                            (length (egfx-browser-group-list))
                          0))
                  (prof (if (derived-mode-p 'egfx-browser-mode)
                            (or egfx-browser--profile-name "default")
                          (egfx-browser--active-profile-name)))
                  (rem (egfx-browser--menu-active-remote))
                  (submenus
                   (list
                    (list :key (egfx-browser--menu-cmd-key 'egfx-browser-group-menu resolved "s")
                          :label "Tab Groups"
                          :badge (cond (grp (plist-get grp :title))
                                       ((> gcnt 0) (format "%d" gcnt))
                                       (t nil))
                          :subview 'group
                          :cmd 'egfx-browser-group-menu)
                    (list :key (egfx-browser--menu-cmd-key 'egfx-browser-session-menu resolved "M")
                          :label "Spaces & Remote"
                          :badge (or (and rem (alist-get 'host rem))
                                     (if (fboundp 'egfx-browser--active-session)
                                         (egfx-browser--active-session)
                                       "default"))
                          :subview 'session
                          :cmd 'egfx-browser-session-menu)
                    (list :key (egfx-browser--menu-cmd-key 'egfx-browser-privacy-menu resolved "A")
                          :label "Privacy & Proxy"
                          :badge prof
                          :subview 'privacy
                          :cmd 'egfx-browser-privacy-menu)
                    (list :key (egfx-browser--menu-cmd-key 'egfx-browser-tools-menu resolved "G")
                          :label "Export & DevTools"
                          :badge nil
                          :subview 'tools
                          :cmd 'egfx-browser-tools-menu))))
             (list :view 'main
                   :title "Command Palette"
                   :subtitle (if (string-empty-p host) "egfx-browser" host)
                   :toggles (egfx-browser--menu-page-toggles resolved tbuf)
                   :columns (list (cons "Navigate" col-nav)
                                  (cons "Tabs & Layout" col-tabs)
                                  (cons "Library & Emacs" col-lib))
                   :submenus submenus
                   :all-items all-raw))))))))

(defun egfx-browser--menu-all-search-items (&optional buf)
  "Return flat deduplicated list of ALL commands across main and all sub-panels."
  (let ((seen (make-hash-table :test #'eq))
        (out nil))
    (dolist (pair '((main . "Main")
                    (group . "Groups")
                    (session . "Spaces")
                    (privacy . "Privacy")
                    (tools . "Tools")))
      (let* ((v (car pair))
             (vname (cdr pair))
             (data (egfx-browser--menu-view-data v buf))
             (pfx (pcase v ('group "s ") ('session "M ") ('privacy "A ") ('tools "G ") (_ ""))))
        (dolist (it (plist-get data :all-items))
          (let ((cmd (plist-get it :cmd)))
            (when (and cmd (not (gethash cmd seen))
                       (not (plist-get it :subview)))
              (puthash cmd t seen)
              (push (list :key (concat pfx (plist-get it :key))
                          :label (plist-get it :label)
                          :cmd cmd
                          :section vname)
                    out))))))
    (nreverse out)))

(provide 'egfx-browser-menu)
;;; egfx-browser-menu.el ends here
