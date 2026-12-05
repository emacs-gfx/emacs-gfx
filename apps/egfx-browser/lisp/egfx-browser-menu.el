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
(defvar transient-minimal-frame-width)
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
    egfx-browser-privacy-menu)
  "Transient prefix commands owned by `egfx-browser'.")

(defvar egfx-browser--menu-frame nil
  "Currently active child frame displaying an `egfx-browser' transient menu.")

(defun egfx-browser--menu-active-prefix-p ()
  "Return non-nil when the active `transient' prefix belongs to `egfx-browser'."
  (and (boundp 'transient--prefix)
       transient--prefix
       (fboundp 'oref)
       (memq (ignore-errors (oref transient--prefix command))
             egfx-browser--menu-prefixes)))

(defun egfx-browser--menu-measure-buffer (buffer)
  "Return `(COLS . ROWS)' needed to display BUFFER without wrapping."
  (with-current-buffer buffer
    (let ((rows 0)
          (cols 0))
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let ((len (- (line-end-position) (line-beginning-position))))
            (when (> len cols)
              (setq cols len)))
          (setq rows (1+ rows))
          (forward-line 1)))
      (cons (max 32 (+ cols 2)) (max 4 rows)))))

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
               (y (max 8 (/ (- ph fh) 2))))
          (set-frame-position frame x y)
          (when (eq (selected-frame) frame)
            (select-frame parent))
          (egfx-refresh))))))

(defun egfx-browser--menu-on-frame-resize (frame)
  "Re-center menu child FRAME after `transient' fits its buffer."
  (when (and (framep frame)
             (frame-live-p frame)
             (frame-parameter frame 'egfx-browser-menu-frame))
    (egfx-browser--menu-center-frame frame)))

(defun egfx-browser--menu-on-exit ()
  "Clean up any browser menu child frame and clear `egfx' occlusion holes."
  (let ((still-shown (and (boundp 'transient--window)
                          (window-live-p transient--window)
                          (framep egfx-browser--menu-frame)
                          (eq (window-frame transient--window)
                              egfx-browser--menu-frame))))
    (unless still-shown
      (remove-hook 'window-size-change-functions #'egfx-browser--menu-on-frame-resize)
      (remove-hook 'transient-exit-hook #'egfx-browser--menu-on-exit)
      (when (and (framep egfx-browser--menu-frame)
                 (frame-live-p egfx-browser--menu-frame))
        (let ((parent (frame-parent egfx-browser--menu-frame)))
          (ignore-errors (delete-frame egfx-browser--menu-frame t))
          (when (and (framep parent) (frame-live-p parent))
            (select-frame parent))))
      (setq egfx-browser--menu-frame nil)
      (run-at-time 0 nil #'egfx-refresh))))

(defun egfx-browser--menu-display-default (buffer alist)
  "Delegate BUFFER display to the global `transient-display-buffer-action'."
  (let* ((def (default-value 'transient-display-buffer-action))
         (fns (if (listp (car def)) (car def) (list (car def))))
         (merged (append (cdr def) alist)))
    (cl-some (lambda (fn) (funcall fn buffer merged)) fns)))

(defun egfx-browser--menu-display-buffer (buffer alist)
  "Display `egfx-browser' transient BUFFER in a child frame or side window."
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
           (size (egfx-browser--menu-measure-buffer buffer))
           (max-cols (max 36 (- (frame-width parent) 6)))
           (max-rows (max 6 (- (frame-height parent) 4)))
           (cols (min (car size) max-cols))
           (rows (min (cdr size) max-rows))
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
                          (window-system-default-frame-alist nil))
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
                         (width . ,cols)
                         (height . ,rows)
                         (z-group . above))))))
           (win (frame-root-window frame)))
      (setq egfx-browser--menu-frame frame)
      (when (facep 'child-frame-border)
        (set-face-background 'child-frame-border border-color frame))
      (when (facep 'internal-border)
        (set-face-background 'internal-border border-color frame))
      (when (facep 'fringe)
        (set-face-background 'fringe bg frame))
      (with-current-buffer buffer
        (setq-local cursor-type nil)
        (setq-local cursor-in-non-selected-windows nil)
        (setq-local mode-line-format nil)
        (setq-local header-line-format nil)
        (setq-local face-remapping-alist
                    `((header-line (:background ,bg :box nil :underline nil :overline nil :height 0.55))))
        (setq-local transient-minimal-frame-width (min 36 cols)))
      (set-window-buffer win buffer)
      (set-window-parameter win 'mode-line-format 'none)
      (set-window-parameter win 'header-line-format " ")
      (set-window-parameter win 'no-delete-other-windows t)
      (when (cdr (assq 'dedicated alist))
        (set-window-dedicated-p win t))
      (set-frame-size frame cols rows)
      (add-hook 'window-size-change-functions #'egfx-browser--menu-on-frame-resize)
      (add-hook 'transient-exit-hook #'egfx-browser--menu-on-exit)
      (make-frame-visible frame)
      (select-frame parent)
      (when (window-live-p orig-win)
        (select-window orig-win))
      (egfx-browser--menu-center-frame frame)
      (run-at-time 0 nil #'egfx-browser--menu-center-frame frame)
      win)))

(defun egfx-browser--menu-prepare ()
  "Ensure browser buffer focus and buffer-local `transient' display action."
  (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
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
                (inhibit-switch-frame . t))))

;; ---------------------------------------------------------------------------
;; Live Dynamic Labels for Transient Entries
;; ---------------------------------------------------------------------------

(defun egfx-browser--menu-dark-label ()
  "Return dynamic label showing active dark mode state."
  (let* ((eff (and (derived-mode-p 'egfx-browser-mode)
                   (egfx-browser--dark-mode-effective (current-buffer))))
         (tag (pcase eff
                ('dark "dark")
                ('light "light")
                (_ (format "%s" egfx-browser-dark-mode)))))
    (format "Dark mode [%s]" tag)))

(defun egfx-browser--menu-reader-label ()
  "Return dynamic label showing Reader Mode state."
  (format "Reader mode [%s]" (if egfx-browser--reader-active "ON" "off")))

(defun egfx-browser--menu-mute-label ()
  "Return dynamic label showing audio mute state."
  (format "Audio [%s]" (cond
                        (egfx-browser--muted "muted")
                        (egfx-browser--playing-audio "playing")
                        (t "on"))))

(defun egfx-browser--menu-pass-label ()
  "Return dynamic label showing raw-key passthrough state."
  (format "Passthrough [%s]" (if egfx-browser--passthrough "ON" "off")))

(defun egfx-browser--menu-zoom-label ()
  "Return dynamic label showing current zoom percentage."
  (format "Zoom in [%d%%]" (round (* 100.0 (or egfx-browser--zoom 1.0)))))

(defun egfx-browser--menu-bookmark-label ()
  "Return dynamic label showing bookmark state for the current page."
  (let ((bm (and (not egfx-browser--private)
                 (egfx-browser--store-bookmark-p egfx-browser--url))))
    (format "Bookmark [%s]" (if bm "★" "☆"))))

(defun egfx-browser--menu-pin-label ()
  "Return dynamic label showing pinned state for the current tab."
  (format "Pin tab [%s]" (if egfx-browser--pinned "ON" "off")))

(defun egfx-browser--menu-adblock-label ()
  "Return dynamic label showing per-site content blocker state."
  (let ((state (cond
                ((not egfx-browser-adblock-enabled) "OFF")
                ((egfx-browser--adblock-site-allowed-p
                  egfx-browser--url egfx-browser--profile-dir)
                 "paused")
                (t "ON"))))
    (format "Site adblock [%s]" state)))

(defun egfx-browser--menu-privacy-label ()
  "Return dynamic label showing active profile and proxy summary."
  (let ((prof (or egfx-browser--profile-name "default"))
        (px (or egfx-browser--proxy egfx-browser-proxy)))
    (if px
        (format "Privacy / Profile [%s, proxy]..." prof)
      (format "Privacy / Profile [%s]..." prof))))

;; ---------------------------------------------------------------------------
;; Sub-menus (Sessions & Privacy / Profiles / Network)
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-session-menu ()
  "Manage named `egfx-browser' tab sessions."
  ["Browser Sessions"
   ("s" "Save current tabs as session" egfx-browser-session-save)
   ("r" "Restore saved session (lazy)" egfx-browser-session-restore)
   ("l" "List saved sessions" egfx-browser-session-list)
   ("d" "Delete a saved session" egfx-browser-session-delete)]
  (interactive)
  (egfx-browser--menu-prepare)
  (transient-setup 'egfx-browser-session-menu))

(transient-define-prefix egfx-browser-privacy-menu ()
  "Manage privacy, content blocking, profiles, User-Agent, and proxy."
  [["Content Blocker & Data"
    ("a" "Toggle adblock globally" egfx-browser-adblock-toggle)
    ("i" "Import EasyList / hosts file" egfx-browser-adblock-import-file)
    ("s" "Show adblock status" egfx-browser-adblock-status)
    ("c" "Inspect site cookies & storage" egfx-browser-site-cookies)
    ("X" "Clear browsing data" egfx-browser-clear-data)]
   ["Profiles"
    ("P" "Switch active profile" egfx-browser-profile-switch)
    ("O" "Open tab in profile" egfx-browser-open-in-profile)
    ("N" "Create new profile" egfx-browser-profile-create)
    ("L" "List profiles" egfx-browser-profile-list)
    ("K" "Delete profile" egfx-browser-profile-delete)]
   ["Network & Permissions"
    ("u" "Set User-Agent (C-u global)" egfx-browser-set-user-agent)
    ("p" "Set HTTP / SOCKS5 proxy" egfx-browser-set-proxy)
    ("r" "Show remembered permissions" egfx-browser-permissions)
    ("R" "Reset site permissions" egfx-browser-reset-permissions)]]
  (interactive)
  (egfx-browser--menu-prepare)
  (transient-setup 'egfx-browser-privacy-menu))

;; ---------------------------------------------------------------------------
;; Top-Level Browser Command Menu (`?' / `C-c ;' / header-line `≡')
;; ---------------------------------------------------------------------------

(transient-define-prefix egfx-browser-menu ()
  "Interactive command menu for `egfx-browser'."
  [["Navigate & Tabs"
    ("o" "Open / Search (Omnibar)" egfx-browser-goto)
    ("O" "Edit URL" egfx-browser-edit-url)
    ("t" "New tab" egfx-browser-open)
    ("T" "New background tab" egfx-browser-open-background)
    ("v" "Tabs overview" egfx-browser-tabs)
    ("V" "Switch open tab" egfx-browser-switch-tab)
    ("u" "Undo closed tab" egfx-browser-undo-close)
    ("l" "Tab history jump" egfx-browser-tab-history)
    ("g" "Reload / Wake (C-u hard)" egfx-browser-reload)
    ("S" "Stop loading" egfx-browser-stop)]
   ["Page & View"
    ("d" egfx-browser-dark-mode-toggle
     :description egfx-browser--menu-dark-label)
    ("R" egfx-browser-reader-mode
     :description egfx-browser--menu-reader-label)
    ("m" egfx-browser-toggle-mute
     :description egfx-browser--menu-mute-label)
    ("f" "Link Hints (follow)" egfx-browser-hint-follow)
    ("F" "Link Hints (background)" egfx-browser-hint-follow-background)
    ("i" "Focus text input" egfx-browser-focus-input)
    ("z" egfx-browser-toggle-passthrough
     :description egfx-browser--menu-pass-label)
    ("+" egfx-browser-zoom-in
     :description egfx-browser--menu-zoom-label)
    ("-" "Zoom out" egfx-browser-zoom-out)
    ("0" "Zoom reset (100%)" egfx-browser-zoom-reset)]
   ["Emacs & Clip"
    ("e" "Edit text field in Emacs" egfx-browser-edit-field)
    ("w" "Copy current URL" egfx-browser-copy-url)
    ("W" "Copy page selection" egfx-browser-copy-selection)
    ("y" "Hint copy link URL" egfx-browser-hint-yank)
    ("c o" "Clip -> Org" egfx-browser-clip-org)
    ("c m" "Clip -> Markdown" egfx-browser-clip-markdown)
    ("c l" "Store Org link" egfx-browser-org-store-link)
    ("c u" "UserScripts / Styles" egfx-browser-userscripts)
    ("&" "Open in external browser" egfx-browser-open-external)
    ("r" "Toggle browse-url routing" egfx-browser-browse-url-install)]]
  [["Library & Tab Actions"
    ("b" egfx-browser-bookmark-toggle
     :description egfx-browser--menu-bookmark-label)
    ("B" "Bookmarks manager" egfx-browser-bookmarks)
    ("H" "History manager" egfx-browser-history)
    ("D" "Downloads manager" egfx-browser-downloads)
    ("x" egfx-browser-toggle-pin
     :description egfx-browser--menu-pin-label)
    ("Z" "Suspend tab (free RAM)" egfx-browser-suspend)
    ("2" "Duplicate tab" egfx-browser-duplicate)
    ("M" "Sessions..." egfx-browser-session-menu)
    ("Q" "Close all unpinned tabs" egfx-browser-close-all)]
   ["Export & DevTools"
    ("p" "Print page" egfx-browser-print)
    ("P" "Export PDF" egfx-browser-export-pdf)
    ("s" "Screenshot PNG (C-u full)" egfx-browser-screenshot)
    ("h" "Save page HTML" egfx-browser-save-page)
    ("G" "View HTML source" egfx-browser-view-source)
    ("C" "Browser Console REPL" egfx-browser-console)
    ("I" "DevTools (<f12>)" egfx-browser-devtools)
    ("K" "Page security & info" egfx-browser-page-info)]
   ["Privacy & Network"
    ("E" "Open private (incognito) tab" egfx-browser-open-private)
    ("a" egfx-browser-adblock-toggle-site
     :description egfx-browser--menu-adblock-label)
    ("U" "Set User-Agent" egfx-browser-set-user-agent)
    ("X" "Clear browsing data" egfx-browser-clear-data)
    ("A" egfx-browser-privacy-menu
     :description egfx-browser--menu-privacy-label)]]
  (interactive)
  (egfx-browser--menu-prepare)
  (transient-setup 'egfx-browser-menu))

(provide 'egfx-browser-menu)
;;; egfx-browser-menu.el ends here
