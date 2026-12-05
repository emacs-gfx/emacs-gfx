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

(defconst egfx-browser--menu-prefixes
  '(egfx-browser-menu
    egfx-browser-session-menu
    egfx-browser-privacy-menu
    egfx-browser-tools-menu)
  "Transient prefix commands owned by `egfx-browser'.")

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
    (let ((parent (frame-parent frame)))
      (when (and (framep parent) (frame-live-p parent))
        (let* ((pw (frame-pixel-width parent))
               (ph (frame-pixel-height parent))
               (fw (frame-pixel-width frame))
               (fh (frame-pixel-height frame))
               (x (max 8 (/ (- pw fw) 2)))
               (y (max 8 (/ (- ph fh) 2)))
               (cur-pos (frame-position frame)))
          (unless (and (consp cur-pos) (= (car cur-pos) x) (= (cdr cur-pos) y))
            (set-frame-position frame x y))
          (when (eq (selected-frame) frame)
            (select-frame parent))
          (egfx-refresh))))))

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
               (ch (frame-char-height frame))
               (frame-resize-pixelwise t))
          (egfx-browser--menu-sanitize-buffer buf)
          (egfx-browser--menu-style-buffer buf bg)
          (let* ((hl-h (or (and (fboundp 'window-header-line-height)
                                (window-header-line-height win))
                           0))
                 (top-pad (if (> hl-h 0) hl-h (max 8 (round (* 0.55 ch)))))
                 ;; Measure true unwrapped pixel bounds (including `(space :align-to N)').
                 (txt-sz (window-text-pixel-size win nil nil max-px-w max-px-h nil))
                 (px-w (min max-px-w
                            (max 240 (if (consp txt-sz) (+ (car txt-sz) 12) 240))))
                 (px-h (min max-px-h
                            (if (and (consp txt-sz) (> (cdr txt-sz) 0))
                                (+ top-pad (cdr txt-sz) top-pad)
                              (+ top-pad (* 6 ch) top-pad)))))
            (unless (and (= (frame-text-width frame) px-w)
                         (= (frame-text-height frame) px-h))
              (set-frame-size frame px-w px-h t))
            (let* ((fw (frame-pixel-width frame))
                   (fh (frame-pixel-height frame))
                   (x (max 8 (/ (- pw fw) 2)))
                   (y (max 8 (/ (- ph fh) 2)))
                   (cur-pos (frame-position frame)))
              (unless (and (consp cur-pos) (= (car cur-pos) x) (= (cdr cur-pos) y))
                (set-frame-position frame x y)))
            (unless (frame-visible-p frame)
              (make-frame-visible frame))
            (when (eq (selected-frame) frame)
              (select-frame parent))
            (set-window-parameter win 'window-preserved-size
                                  (list buf (window-body-width win t)
                                        (window-body-height win t)))
            (egfx-refresh)))))))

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
      (when (and (framep egfx-browser--menu-frame)
                 (frame-live-p egfx-browser--menu-frame))
        (let ((parent (frame-parent egfx-browser--menu-frame)))
          (ignore-errors (delete-frame egfx-browser--menu-frame t))
          (when (and (framep parent) (frame-live-p parent))
            (select-frame parent))))
      (setq egfx-browser--menu-frame nil)
      (run-at-time 0 nil #'egfx-refresh))))

(defun egfx-browser--menu-on-exit ()
  "Clean up any browser menu child frame once `transient' finishes exiting."
  (egfx-browser--menu-cleanup-if-closed)
  (when (and (framep egfx-browser--menu-frame)
             (frame-live-p egfx-browser--menu-frame))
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
                           (frame-live-p egfx-browser--menu-frame)
                           (eq (frame-parent egfx-browser--menu-frame) parent))
                      egfx-browser--menu-frame
                    (when (and (framep egfx-browser--menu-frame)
                               (frame-live-p egfx-browser--menu-frame))
                      (ignore-errors (delete-frame egfx-browser--menu-frame t)))
                    (let ((default-frame-alist nil)
                          (window-system-default-frame-alist nil)
                          (after-make-frame-functions nil))
                      (make-frame
                       `((parent-frame . ,parent)
                         (egfx-browser-menu-frame . t)
                         (undecorated . t)
                         (fullscreen . nil)
                         (no-accept-focus . t)
                         (no-focus-on-map . t)
                         (no-other-frame . t)
                         (skip-taskbar . t)
                         (desktop-dont-save . t)
                         (unsplittable . t)
                         (no-special-glyphs . t)
                         (minibuffer . ,(minibuffer-window parent))
                         (visibility . nil)
                         (cursor-type . nil)
                         (font . ,(face-attribute 'default :font parent))
                         (left-fringe . 12)
                         (right-fringe . 12)
                         (border-width . 0)
                         (internal-border-width . 1)
                         (child-frame-border-width . 1)
                         (vertical-scroll-bars . nil)
                         (horizontal-scroll-bars . nil)
                         (menu-bar-lines . 0)
                         (tool-bar-lines . 0)
                         (tab-bar-lines . 0)
                         (background-color . ,bg)
                         (foreground-color . ,fg)
                         (background-mode . ,(frame-parameter parent 'background-mode))
                         (width . ,max-cols)
                         (height . ,max-rows)
                         (z-group . above))))))
           (win (frame-root-window frame)))
      (setq egfx-browser--menu-frame frame)
      (when (facep 'child-frame-border)
        (set-face-background 'child-frame-border border-color frame))
      (when (facep 'internal-border)
        (set-face-background 'internal-border border-color frame))
      (when (facep 'fringe)
        (set-face-background 'fringe bg frame))
      (egfx-browser--menu-sanitize-buffer buffer)
      (egfx-browser--menu-style-buffer buffer bg)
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
  "Return dynamic label showing active dark mode state and engine."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (let* ((eff (and (derived-mode-p 'egfx-browser-mode)
                     (egfx-browser--dark-mode-effective (current-buffer))))
           (eng (egfx-browser--dark-mode-effective-engine))
           (tag (pcase eff
                  ('dark (if (eq eng 'native) "dark/nat" "dark/dr"))
                  ('light "light")
                  (_ (format "%s" egfx-browser-dark-mode)))))
      (format "Dark mode [%s]" tag))))

(defun egfx-browser--menu-dark-engine-label ()
  "Return dynamic label showing active dark mode rendering engine."
  (format "Dark engine [%s]" (egfx-browser--dark-mode-effective-engine)))

(defun egfx-browser--menu-font-label ()
  "Return dynamic label showing custom web font state."
  (with-current-buffer (egfx-browser--menu-target-buffer)
    (format "Custom font [%s]"
            (if (and (derived-mode-p 'egfx-browser-mode)
                     (egfx-browser--font-override-effective (current-buffer)))
                "ON"
              "off"))))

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
  (format "Switch tab UI style [%s]" egfx-browser-tab-style))

;; ---------------------------------------------------------------------------
;; Sub-menus (Direct Prefixes: `M' Tabs & Sessions, `A' Privacy, `G' Tools)
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-session-menu ()
  "Manage `egfx-browser' tab UI styles and named sessions (direct prefix `M')."
  [["Tab UI Layout (M ...)"
    ("y" egfx-browser-tab-style-set
     :description egfx-browser--menu-tab-style-label)
    ("b" "Toggle vertical sidebar (s-b)" egfx-browser-sidebar-toggle)
    ("p" "Open floating tab popover" egfx-browser-tabs-popover)]
   ["Named Sessions"
    ("s" "Save current tabs as session" egfx-browser-session-save)
    ("r" "Restore saved session (lazy)" egfx-browser-session-restore)
    ("l" "List saved sessions" egfx-browser-session-list)
    ("d" "Delete a saved session" egfx-browser-session-delete)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-session-menu))

(transient-define-prefix egfx-browser-privacy-menu ()
  "Manage privacy, content blocking, profiles, User-Agent, and proxy (`A')."
  [["Content Blocker & Data (A ...)"
    ("a" egfx-browser-adblock-toggle-site
     :description egfx-browser--menu-adblock-label)
    ("t" "Toggle adblock globally" egfx-browser-adblock-toggle)
    ("i" "Import EasyList / hosts file" egfx-browser-adblock-import-file)
    ("s" "Show adblock status" egfx-browser-adblock-status)
    ("c" "Inspect site cookies & storage" egfx-browser-site-cookies)
    ("X" "Clear browsing data" egfx-browser-clear-data)]
   ["Profiles (isolated cookies + DB)"
    ("P" "Switch active profile" egfx-browser-profile-switch)
    ("O" "Open tab in profile" egfx-browser-open-in-profile)
    ("N" "Create new profile" egfx-browser-profile-create)
    ("L" "List profiles" egfx-browser-profile-list)
    ("K" "Delete profile" egfx-browser-profile-delete)]
   ["Reuse Desktop Logins & Import"
    ("I" "Import current site cookies (Chrome...)" egfx-browser-import-site-cookies)
    ("B" "Import browser cookies (Chrome/Arc/...)" egfx-browser-import-browser-cookies)
    ("S" "Sync configured domain cookies" egfx-browser-sync-domain-cookies)
    ("F" "Import cookies.txt / storageState" egfx-browser-import-cookies-file)
    ("M" "Import Chrome/Edge/Arc bookmarks" egfx-browser-import-browser-bookmarks)]
   ["Network & Permissions"
    ("u" "Set User-Agent (C-u global)" egfx-browser-set-user-agent)
    ("p" "Set HTTP / SOCKS5 proxy" egfx-browser-set-proxy)
    ("r" "Show remembered permissions" egfx-browser-permissions)
    ("R" "Reset site permissions" egfx-browser-reset-permissions)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-privacy-menu))

(transient-define-prefix egfx-browser-tools-menu ()
  "Export, DevTools, Console REPL, UserScripts, and integration tools (`G')."
  [["Export & Capture (G ...)"
    ("p" "Print page" egfx-browser-print)
    ("P" "Export PDF" egfx-browser-export-pdf)
    ("s" "Screenshot PNG (C-u full)" egfx-browser-screenshot)
    ("h" "Save page HTML" egfx-browser-save-page)
    ("v" "View HTML source (C-u DOM)" egfx-browser-view-source)]
   ["DevTools, Scripts & Emacs"
    ("c" "Browser Console REPL" egfx-browser-console)
    ("d" "DevTools (<f12>)" egfx-browser-devtools)
    ("i" "Page security & info (I)" egfx-browser-page-info)
    ("u" "List UserScripts / Styles" egfx-browser-userscripts)
    ("U" "Reload UserScripts / Styles" egfx-browser-userscripts-reload)
    ("b" egfx-browser-browse-url-install
     :description egfx-browser--menu-browse-url-label)]
   ["Appearance & Typography"
    ("f" "Set custom fonts (preset/custom)" egfx-browser-font-set)
    ("F" egfx-browser-font-toggle
     :description egfx-browser--menu-font-label)
    ("r" "Reset site font override" egfx-browser-font-reset-site)
    ("D" egfx-browser-dark-mode-engine-set
     :description egfx-browser--menu-dark-engine-label)
    ("R" "Reset site dark mode override" egfx-browser-dark-mode-reset-site)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-tools-menu))

;; ---------------------------------------------------------------------------
;; Top-Level 1:1 Mirror Command Cheatsheet (`?' / `C-c ;' / header-line `≡')
;; Every key below is bound identically in `egfx-browser-mode-map'.
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-menu ()
  "Interactive 1:1 keybinding cheatsheet & command menu for `egfx-browser'.
Every key displayed here also works directly without opening `?' first."
  [["Navigate"
    ("o" "Open / Search (Omnibar)" egfx-browser-goto)
    ("O" "Edit URL (s-l)" egfx-browser-edit-url)
    ("l" "Back (s-[)" egfx-browser-back)
    ("r" "Forward (s-])" egfx-browser-forward)
    ("L" "Tab history jump" egfx-browser-tab-history)
    ("g" "Reload / Wake (C-u hard)" egfx-browser-reload)
    ("S" "Stop loading" egfx-browser-stop)
    ("[ [" "Previous page" egfx-browser-prev-page)
    ("] ]" "Next page" egfx-browser-next-page)]
   ["Tabs (s-1..9 / C-TAB)"
    ("t" "New tab (s-t)" egfx-browser-open)
    ("T" "New background tab" egfx-browser-open-background)
    ("E" "Private (incognito) tab" egfx-browser-open-private)
    ("] t" "Next tab (C-TAB / s-})" egfx-browser-tab-next)
    ("[ t" "Prev tab (C-S-TAB / s-{)" egfx-browser-tab-previous)
    ("v" egfx-browser-tabs
     :description egfx-browser--menu-tabs-label)
    ("V" "Switch open tab" egfx-browser-switch-tab)
    ("u" "Undo closed tab (s-T)" egfx-browser-undo-close)
    ("c" "Duplicate tab" egfx-browser-duplicate)
    ("x" egfx-browser-toggle-pin
     :description egfx-browser--menu-pin-label)
    ("z" "Suspend tab (free RAM)" egfx-browser-suspend)
    ("q" "Close tab (s-w)" egfx-browser-close)
    ("Q" "Close all unpinned" egfx-browser-close-all)]
   ["Page & View"
    ("d" egfx-browser-dark-mode-toggle
     :description egfx-browser--menu-dark-label)
    ("a" egfx-browser-font-toggle
     :description egfx-browser--menu-font-label)
    ("R" egfx-browser-reader-mode
     :description egfx-browser--menu-reader-label)
    ("m" egfx-browser-toggle-mute
     :description egfx-browser--menu-mute-label)
    ("f" "Link Hints (follow)" egfx-browser-hint-follow)
    ("F" "Link Hints (background)" egfx-browser-hint-follow-background)
    ("i" "Focus text input (M-i)" egfx-browser-focus-input)
    ("C-z" egfx-browser-toggle-passthrough
     :description egfx-browser--menu-pass-label)
    ("+" egfx-browser-zoom-in
     :description egfx-browser--menu-zoom-label)
    ("-" "Zoom out" egfx-browser-zoom-out)
    ("0" "Zoom reset (100%)" egfx-browser-zoom-reset)
    ("/" "Find in page (N/P next/prev)" egfx-browser-find)]]
  [["Library"
    ("b" egfx-browser-bookmark-toggle
     :description egfx-browser--menu-bookmark-label)
    ("B" "Bookmarks manager" egfx-browser-bookmarks)
    ("H" "History manager" egfx-browser-history)
    ("D" "Downloads manager" egfx-browser-downloads)]
   ["Emacs & Copy (y ...)"
    ("e" "Edit text field in Emacs" egfx-browser-edit-field)
    ("w" "Copy current URL" egfx-browser-copy-url)
    ("y f" "Hint copy link URL" egfx-browser-hint-yank)
    ("y s" "Copy page selection (M-w)" egfx-browser-copy-selection)
    ("y o" "Clip -> Org" egfx-browser-clip-org)
    ("y m" "Clip -> Markdown" egfx-browser-clip-markdown)
    ("y l" "Store Org link" egfx-browser-org-store-link)
    ("&" "Open external browser" egfx-browser-open-external)]
   ["Sub-Menus & Tools (direct!)"
    ("M" "Tab UI & Sessions..." egfx-browser-session-menu)
    ("A" egfx-browser-privacy-menu
     :description egfx-browser--menu-privacy-label)
    ("G" "Export / DevTools / Scripts..." egfx-browser-tools-menu)
    ("I" "Page security & info" egfx-browser-page-info)
    ("<f12>" "DevTools" egfx-browser-devtools)]]
  (interactive)
  (egfx-browser--menu-setup 'egfx-browser-menu))

(provide 'egfx-browser-menu)
;;; egfx-browser-menu.el ends here
