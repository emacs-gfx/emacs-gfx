;;; egfx-browser-popup.el --- Shared floating child-frame popup helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal shared child-frame management for `egfx-browser' floating overlays
;; (`egfx-browser-menu' transient card, `egfx-browser-hub' unified Hub, and
;; centered floating inspector cards) plus unified panel/workspace display:
;;   - `egfx-browser-panel-style' preference (`popup', `split', `same-window')
;;   - `egfx-browser-workspace-dock' preference (`auto', `bottom', `right', `default')
;;   - Hidden-at-creation borderless child-frame allocation and hide-and-reuse
;;   - Theme-derived background, border, and fringe face synchronization
;;   - Unwrapped pixel-bounds measurement and atomic geometry/centering
;;   - Reusable centered floating inspector card (`egfx-browser--popup-show-info-card')

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function egfx-browser--chrome-palette "egfx-browser-tabs" ())
(declare-function egfx-browser--color-blend "egfx-browser-tabs" (c1 c2 alpha))
(declare-function egfx-browser--color-luminance "egfx-browser-tabs" (color))
(declare-function egfx-browser--button-pill-colors "egfx-browser-tabs" (pal kind))
(declare-function egfx-browser--target-browser-window "egfx-browser-tabs" ())
(declare-function egfx-browser--align-right-buffer-spec "egfx-browser-tabs" (right-str &optional pad-px))
(declare-function egfx-browser--popover-live-p "egfx-browser-hub" ())
(declare-function egfx-browser--popover-close "egfx-browser-hub" ())

(defvar tooltip-help-message)
(defvar tooltip-timeout-id)
(defvar egfx-browser--tooltip-cleanup-timer nil
  "Short post-event timer draining any queued `HELP_EVENT' after popup close.")

(defun egfx-browser--popup-dismiss-tooltip (&optional post-tick)
  "Cancel any active or pending Emacs tooltip cleanly.
When POST-TICK is non-nil, also schedule a 20 ms follow-up pass so any C
`HELP_EVENT' queued in `kbd_buffer' just before hiding a popup child frame
cannot re-arm `tooltip-timeout-id' over the underlying WebView."
  (let ((had-help (bound-and-true-p tooltip-help-message))
        (hid-via-show-help nil))
    (setq tooltip-help-message nil)
    (cond
     ((eq show-help-function #'tooltip-show-help)
      (ignore-errors (funcall show-help-function nil))
      (setq hid-via-show-help t))
     ((and (functionp show-help-function)
           (or had-help (not (eq show-help-function #'tooltip-show-help-non-mode))))
      (ignore-errors (funcall show-help-function nil))))
    (unless hid-via-show-help
      (when (fboundp 'tooltip-cancel-delayed-tip)
        (ignore-errors (tooltip-cancel-delayed-tip)))
      (when (display-graphic-p)
        (if (fboundp 'tooltip-hide)
            (ignore-errors (tooltip-hide))
          (when (fboundp 'x-hide-tip)
            (ignore-errors (x-hide-tip)))))))
  (when (and post-tick (not noninteractive))
    (when (timerp egfx-browser--tooltip-cleanup-timer)
      (cancel-timer egfx-browser--tooltip-cleanup-timer))
    (setq egfx-browser--tooltip-cleanup-timer
          (run-at-time 0.02 nil
                       (lambda ()
                         (setq egfx-browser--tooltip-cleanup-timer nil)
                         (egfx-browser--popup-dismiss-tooltip nil))))))

(defcustom egfx-browser-panel-style 'popup
  "Presentation style for browser Hub and inspector panels.
Covers Bookmarks (`B'), History (`H'), Downloads (`D'), Page Info (`I'),
Permissions (`A r'), Site Cookies (`A c'), and UserScripts (`G u'):
- `popup': centered floating `child-frame' overlay without resizing the
  underlying WebView (falls back to a buffer on non-GUI frames).
- `split': full manager/info buffer in another window via `pop-to-buffer'.
- `same-window': full manager/info buffer in the current window via
  `switch-to-buffer'."
  :type '(choice (const :tag "Centered floating overlay (default)" popup)
                 (const :tag "Split window buffer" split)
                 (const :tag "Same-window buffer" same-window))
  :group 'egfx-browser)

(defcustom egfx-browser-workspace-dock 'auto
  "Default docking position for side-by-side browser workspace buffers.
Applies to `*Browser Console*', `*Browser Edit:*', `*Browser Source:*', and
`*egfx-browser-doctor*':
- `auto': dock Console at bottom (30% height, DevTools style) and Edit /
  Source / Doctor on the right (42% width) for side-by-side work (default).
- `bottom': dock all workspace panels at the bottom side-window.
- `right': dock all workspace panels in a right side-window.
- `default': delegate directly to Emacs `display-buffer' / `pop-to-buffer'."
  :type '(choice (const :tag "Auto (Console bottom, Edit/Source right)" auto)
                 (const :tag "Dock all at bottom" bottom)
                 (const :tag "Dock all on right" right)
                 (const :tag "Emacs default display-buffer" default))
  :group 'egfx-browser)

(defcustom egfx-browser-popover-auto-search t
  "Obsolete legacy text-Hub option; EGAF Omni-Switcher always searches live.
When non-nil, opening the legacy text Browser Hub starts live fuzzy search."
  :type 'boolean
  :group 'egfx-browser)
(make-obsolete-variable 'egfx-browser-popover-auto-search nil "0.8.0")

(defun egfx-browser--display-panel-buffer (buf)
  "Display manager or inspector buffer BUF honoring `egfx-browser-panel-style'."
  (if (eq egfx-browser-panel-style 'same-window)
      (switch-to-buffer buf)
    (pop-to-buffer buf))
  buf)

(defun egfx-browser--display-workspace-buffer (buf role &optional select-p)
  "Display side-by-side workspace buffer BUF for ROLE with predictable docking.
ROLE is one of `console', `edit', `source', or `report'.  When SELECT-P is
non-nil, select the displayed window."
  (let* ((side (pcase egfx-browser-workspace-dock
                 ('bottom 'bottom)
                 ('right  'right)
                 ('auto   (if (eq role 'console) 'bottom 'right))
                 (_       nil)))
         (win nil))
    (if (null side)
        (setq win (if select-p
                      (progn (pop-to-buffer buf) (get-buffer-window buf))
                    (display-buffer buf)))
      (let* ((alist (if (eq side 'bottom)
                        `((side . bottom)
                          (slot . 0)
                          (window-height . 0.30))
                      `((side . right)
                        (slot . 0)
                        (window-width . 0.42)))))
        (egfx-with-sync-inhibited
          (setq win (display-buffer-in-side-window buf alist))
          (when (and select-p (window-live-p win))
            (select-window win))
          (unless noninteractive
            (redisplay t)))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh))))
    buf))

(defun egfx-browser--popup-opaque-color (color &optional bg)
  "Normalize COLOR to opaque `#RRGGBB' for Emacs frame/face APIs.
Emacs on Windows (`w32') rejects 8-digit `#RRGGBBAA' colors; alpha-composite
onto BG when an alpha channel is present."
  (if (and (stringp color)
           (string-match
            "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\'"
            color))
      (let* ((r (string-to-number (match-string 1 color) 16))
             (g (string-to-number (match-string 2 color) 16))
             (b (string-to-number (match-string 3 color) 16))
             (a (/ (float (string-to-number (match-string 4 color) 16)) 255.0))
             (bg-hex (and (stringp bg)
                          (string-match
                           "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)"
                           bg)))
             (br (if bg-hex (string-to-number (match-string 1 bg) 16) 128))
             (bgc (if bg-hex (string-to-number (match-string 2 bg) 16) 128))
             (bb (if bg-hex (string-to-number (match-string 3 bg) 16) 128))
             (inv (- 1.0 a)))
        (format "#%02x%02x%02x"
                (min 255 (max 0 (round (+ (* r a) (* br inv)))))
                (min 255 (max 0 (round (+ (* g a) (* bgc inv)))))
                (min 255 (max 0 (round (+ (* b a) (* bb inv)))))))
    color))

(defun egfx-browser--popup-apply-theme (frame bg border-color)
  "Apply background BG and BORDER-COLOR faces to live child FRAME."
  (when (and (framep frame) (frame-live-p frame))
    (let* ((obg (egfx-browser--popup-opaque-color bg))
           (obdr (egfx-browser--popup-opaque-color border-color obg)))
      (when obg
        (set-frame-parameter frame 'background-color obg))
      (when (and obdr (facep 'child-frame-border))
        (set-face-background 'child-frame-border obdr frame))
      (when (and obdr (facep 'internal-border))
        (set-face-background 'internal-border obdr frame))
      (when (and obg (facep 'fringe))
        (set-face-background 'fringe obg frame)))))

(cl-defun egfx-browser--popup-make-frame
    (parent &key width height bg fg border-color (fringe 10)
            (minibuffer nil) extra-params)
  "Create an initially hidden floating child frame over PARENT.
WIDTH and HEIGHT are initial character cell dimensions; BG, FG, and
BORDER-COLOR style the surface and 1px frame border; FRINGE sets both
left and right fringe widths in pixels; MINIBUFFER selects the child
frame's minibuffer parameter; EXTRA-PARAMS is an alist prepended to the
frame parameters."
  (let* ((obg (egfx-browser--popup-opaque-color bg))
         (ofg (egfx-browser--popup-opaque-color fg obg))
         (params
          (append
           extra-params
           `((parent-frame . ,parent)
             (undecorated . t)
             (fullscreen . nil)
             (no-accept-focus . t)
             (no-focus-on-map . t)
             (no-other-frame . t)
             (skip-taskbar . t)
             (desktop-dont-save . t)
             (unsplittable . t)
             (no-special-glyphs . t)
             (minibuffer . ,minibuffer)
             (visibility . nil)
             (cursor-type . nil)
             (font . ,(face-attribute 'default :font parent))
             (left-fringe . ,fringe)
             (right-fringe . ,fringe)
             (border-width . 0)
             (internal-border-width . 1)
             (child-frame-border-width . 1)
             (scroll-bar-width . 0)
             (scroll-bar-height . 0)
             (vertical-scroll-bars . nil)
             (horizontal-scroll-bars . nil)
             (menu-bar-lines . 0)
             (tool-bar-lines . 0)
             (tab-bar-lines . 0)
             (background-color . ,obg)
             (foreground-color . ,ofg)
             (background-mode . ,(frame-parameter parent 'background-mode))
             (width . ,width)
             (height . ,height)
             (z-group . above))))
         (frame
          (let ((default-frame-alist nil)
                (window-system-default-frame-alist nil)
                (after-make-frame-functions nil))
            (make-frame params))))
    (let ((rw (frame-root-window frame)))
      (when (window-live-p rw)
        (ignore-errors (set-window-scroll-bars rw 0 nil 0 nil t))
        (ignore-errors (set-window-fringes rw fringe fringe nil t))))
    (egfx-browser--popup-apply-theme frame bg border-color)
    frame))

(defun egfx-browser--popup-center-frame (frame &optional anchor-window margin)
  "Center floating child FRAME over ANCHOR-WINDOW (or its parent frame).
Clamps position within MARGIN pixels (default 8) of parent bounds,
returns focus to the parent frame if needed, and refreshes `egfx' occlusion."
  (when (and (framep frame) (frame-live-p frame))
    (let ((parent (frame-parent frame)))
      (when (and (framep parent) (frame-live-p parent))
        (let* ((pad (or margin 8))
               (pw (frame-pixel-width parent))
               (ph (frame-pixel-height parent))
               (edges (if (and (window-live-p anchor-window)
                               (eq (window-frame anchor-window) parent))
                          (window-pixel-edges anchor-window)
                        (list 0 0 pw ph)))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (fw (frame-pixel-width frame))
               (fh (frame-pixel-height frame))
               (aw (- wr wl))
               (ah (- wb wt))
               (cx-l (if (>= aw (+ fw (* 2 pad))) wl 0))
               (cx-w (if (>= aw (+ fw (* 2 pad))) aw pw))
               (cy-t (if (>= ah (+ fh (* 2 pad))) wt 0))
               (cy-h (if (>= ah (+ fh (* 2 pad))) ah ph))
               (x (max pad (min (max pad (- pw fw pad))
                                (+ cx-l (/ (- cx-w fw) 2)))))
               (y (max pad (min (max pad (- ph fh pad))
                                (+ cy-t (/ (- cy-h fh) 2)))))
               (cur-pos (frame-position frame)))
          (unless (and (consp cur-pos) (= (car cur-pos) x) (= (cdr cur-pos) y))
            (set-frame-position frame x y))
          (when (eq (selected-frame) frame)
            (select-frame parent))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))))))

(defun egfx-browser--popup-position-top-right (frame &optional anchor-window margin top-offset)
  "Position floating child FRAME at the top-right of ANCHOR-WINDOW.
Places FRAME below ANCHOR-WINDOW's `header-line' with right MARGIN (default 12)
and TOP-OFFSET (default 10) pixels, keeps focus on parent, and syncs `egfx'."
  (when (and (framep frame) (frame-live-p frame))
    (let ((parent (frame-parent frame)))
      (when (and (framep parent) (frame-live-p parent))
        (let* ((pad (or margin 12))
               (tpad (or top-offset 10))
               (pw (frame-pixel-width parent))
               (ph (frame-pixel-height parent))
               (anchored (and (window-live-p anchor-window)
                              (eq (window-frame anchor-window) parent)))
               (edges (if anchored
                          (window-pixel-edges anchor-window)
                        (list 0 0 pw ph)))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (hl-h (if (and anchored (fboundp 'window-header-line-height))
                         (or (window-header-line-height anchor-window) 0)
                       0))
               (fw (frame-pixel-width frame))
               (fh (frame-pixel-height frame))
               (x (max pad (min (max pad (- pw fw pad))
                                (- wr fw pad))))
               (y (max pad (min (max pad (- ph fh pad))
                                (+ wt hl-h tpad))))
               (cur-pos (frame-position frame)))
          (unless (and (consp cur-pos) (= (car cur-pos) x) (= (cdr cur-pos) y))
            (set-frame-position frame x y))
          (when (eq (selected-frame) frame)
            (select-frame parent))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))))))

(cl-defun egfx-browser--popup-measure-size (frame &key max-width max-height ignore-eol)
  "Measure root window text pixel dimensions `(WIDTH . HEIGHT)' for FRAME."
  (when (and (framep frame) (frame-live-p frame))
    (let ((win (frame-root-window frame)))
      (when (window-live-p win)
        (window-text-pixel-size win nil nil max-width max-height ignore-eol)))))

(cl-defun egfx-browser--popup-apply-geometry
    (frame px-w px-h &key anchor-window (margin 8) (tolerance 0)
           force reveal use-pixel-size)
  "Resize, center, and optionally reveal child FRAME in one atomic pass.
When USE-PIXEL-SIZE is non-nil, compares against `frame-pixel-width' and
`frame-pixel-height'; otherwise compares against `frame-text-width' and
`frame-text-height'.  Skips resize when deltas are within TOLERANCE unless
FORCE is non-nil."
  (when (and (framep frame) (frame-live-p frame))
    (let* ((parent (frame-parent frame))
           (frame-resize-pixelwise t)
           (cur-w (if use-pixel-size (frame-pixel-width frame) (frame-text-width frame)))
           (cur-h (if use-pixel-size (frame-pixel-height frame) (frame-text-height frame)))
           (resized (or force
                        (> (abs (- px-w cur-w)) tolerance)
                        (> (abs (- px-h cur-h)) tolerance))))
      (when resized
        (set-frame-size frame px-w px-h t))
      (egfx-browser--popup-center-frame frame anchor-window margin)
      (when (and reveal (not (frame-visible-p frame)))
        (make-frame-visible frame)
        ;; On GTK3/X11/Windows, reusing a hidden child frame after a newer tab
        ;; created a sibling WebView widget leaves the child frame below the new
        ;; WebView unless explicitly restacked above its siblings.
        (unless (eq system-type 'darwin)
          (ignore-errors (raise-frame frame)))
        (when (and (framep parent) (frame-live-p parent)
                   (eq (selected-frame) frame))
          (select-frame parent))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh)))
      resized)))

(defun egfx-browser--popup-hide-frame (frame &optional restore-window)
  "Hide floating child FRAME cleanly and restore parent focus + occlusion.
Reusing a hidden child frame instead of calling `delete-frame' avoids the
macOS NS `EmacsWindow dealloc' CoreAnimation crash during `C-g' unwinds and
makes subsequent opens instantaneous."
  (egfx-browser--popup-dismiss-tooltip t)
  (let ((parent (and (framep frame) (frame-live-p frame) (frame-parent frame))))
    (when (and (framep frame) (frame-live-p frame) (frame-visible-p frame))
      (ignore-errors (make-frame-invisible frame t)))
    (when (and (framep parent) (frame-live-p parent))
      (select-frame parent))
    (when (and (window-live-p restore-window)
               (eq (window-frame restore-window) (selected-frame)))
      (select-window restore-window))
    (when (fboundp 'egfx-refresh)
      (run-at-time 0 nil #'egfx-refresh))))

(defun egfx-browser--popup-delete-frame (frame &optional restore-window)
  "Hide floating child FRAME cleanly (alias for `egfx-browser--popup-hide-frame')."
  (egfx-browser--popup-hide-frame frame restore-window))

;; ---------------------------------------------------------------------------
;; Reusable Centered Floating Inspector Card (`Page Info', `Permissions', ...)
;; ---------------------------------------------------------------------------

(defconst egfx-browser--info-card-buffer-name " *Browser Inspector*"
  "Hidden buffer backing the floating centered inspector card.")

(defvar egfx-browser--info-card-frame nil
  "Reusable floating `child-frame' displaying the current inspector card.")

(defvar egfx-browser--info-card-source-window nil
  "Browser window restored when the floating inspector card closes.")

(defvar egfx-browser--info-card-exit-fn nil
  "Active transient-map exit function for the floating inspector card.")

(defvar egfx-browser--info-card-replacing nil
  "Non-nil while replacing an active inspector card in place without hiding it.")

(defun egfx-browser--info-card-live-p ()
  "Return non-nil when the floating inspector card (EGAF or fallback) is visible."
  (or (and (fboundp 'egfx-browser--info-egaf-live-p)
           (egfx-browser--info-egaf-live-p))
      (and (framep egfx-browser--info-card-frame)
           (frame-live-p egfx-browser--info-card-frame)
           (frame-visible-p egfx-browser--info-card-frame))))

(defun egfx-browser--info-card-close ()
  "Hide the floating inspector card and restore focus + `egfx' occlusion."
  (when (and (fboundp 'egfx-browser--info-egaf-close)
             (fboundp 'egfx-browser--info-egaf-live-p)
             (egfx-browser--info-egaf-live-p))
    (egfx-browser--info-egaf-close))
  (unless egfx-browser--info-card-replacing
    (let ((exit-fn egfx-browser--info-card-exit-fn)
          (frame egfx-browser--info-card-frame)
          (sw egfx-browser--info-card-source-window))
      (setq egfx-browser--info-card-exit-fn nil
            egfx-browser--info-card-source-window nil)
      (when (functionp exit-fn)
        (let ((egfx-browser--info-card-replacing t))
          (funcall exit-fn)))
      (egfx-browser--popup-hide-frame frame sw))))

(defun egfx-browser--info-card-palette ()
  "Return theme color plist for the floating inspector card."
  (or (and (fboundp 'egfx-browser--chrome-palette)
           (ignore-errors (egfx-browser--chrome-palette)))
      (let ((bg (or (face-background 'default nil t) "#1e2227"))
          (fg (or (face-foreground 'default nil t) "#e5e7eb"))
          (fgd (or (face-foreground 'shadow nil t) "#9ca3af"))
          (acc (or (face-foreground 'link nil t) "#60a5fa"))
          (err (or (face-foreground 'error nil t) "#f87171"))
          (warn (or (face-foreground 'warning nil t) "#fbbf24")))
      (list :toolbar-bg bg :pill-bg bg :pill-hover bg :hover-bg bg :tab-hover bg
            :fg fg :fg-muted fg :fg-dim fgd :accent acc
            :sep fgd :err err :warn warn))))

(defun egfx-browser--info-card-tone-color (tone pal)
  "Resolve semantic TONE (`:ok', `:warn', `:err', `:accent', `:dim') in PAL."
  (pcase tone
    (:ok     (or (face-foreground 'success nil t) (plist-get pal :accent)))
    (:warn   (or (plist-get pal :warn) (face-foreground 'warning nil t) "#fbbf24"))
    (:err    (or (plist-get pal :err) (face-foreground 'error nil t) "#f87171"))
    (:accent (plist-get pal :accent))
    (:dim    (plist-get pal :fg-dim))
    (_       (plist-get pal :fg))))

(defun egfx-browser--info-card-render (title subtitle sections actions buffer-fn card-w)
  "Render inspector card content into `egfx-browser--info-card-buffer-name'.
Return `(BUFFER . PALETTE)'."
  (let* ((pal (egfx-browser--info-card-palette))
         (bg (plist-get pal :toolbar-bg))
         (sel-bg (plist-get pal :hover-bg))
         (fg (plist-get pal :fg))
         (fgm (plist-get pal :fg-muted))
         (fgd (plist-get pal :fg-dim))
         (acc (plist-get pal :accent))
         (sep (plist-get pal :sep))
         (buf (get-buffer-create egfx-browser--info-card-buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (setq-local mode-line-format nil)
        (setq-local header-line-format nil)
        (setq-local cursor-type nil)
        (setq-local cursor-in-non-selected-windows nil)
        (setq-local truncate-lines t)
        (setq-local fringe-indicator-alist '((truncation nil nil)))
        (when (boundp 'display-line-numbers)
          (setq-local display-line-numbers nil))
        (setq-local face-remapping-alist `((default (:background ,bg :foreground ,fg))))
        (erase-buffer)
        ;; Header row: Title + optional subtitle + right-aligned `↗ Full'
        (let* ((full-map (when (functionp buffer-fn)
                           (let ((m (make-sparse-keymap))
                                 (bfn buffer-fn))
                             (define-key m [down-mouse-1] #'ignore)
                             (define-key m [mouse-1]
                                         (lambda (_e)
                                           (interactive "e")
                                           (let ((sw egfx-browser--info-card-source-window))
                                             (egfx-browser--info-card-close)
                                             (when (window-live-p sw) (select-window sw))
                                             (funcall bfn))))
                             m)))
               (full-btn (if (functionp buffer-fn)
                             (propertize "↗ Full"
                                         'face `(:background ,bg :foreground ,acc :weight semibold
                                                             :box (:line-width (0 . 4) :color ,bg))
                                         'mouse-face `(:background ,sel-bg :foreground ,fg :weight semibold
                                                                   :box (:line-width (0 . 4) :color ,sel-bg))
                                         'help-echo "Expand to full Emacs buffer (E)"
                                         'keymap full-map)
                           ""))
               (sub-str (if (and (stringp subtitle) (not (string-empty-p subtitle)))
                            (propertize (concat "  " (truncate-string-to-width subtitle 28 nil nil "…"))
                                        'face `(:background ,bg :foreground ,fgd
                                                            :box (:line-width (0 . 4) :color ,bg)))
                          "")))
          (insert
           (propertize (concat " " (or title "Info"))
                       'face `(:background ,bg :foreground ,fg :weight bold
                                           :box (:line-width (0 . 4) :color ,bg)))
           sub-str)
          (unless (string-empty-p full-btn)
            (insert
             (propertize " "
                         'display (if (fboundp 'egfx-browser--align-right-buffer-spec)
                                      (egfx-browser--align-right-buffer-spec full-btn 6)
                                    '(space :align-to (- right 8)))
                         'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg)))
             full-btn))
          (insert (propertize "\n" 'face `(:background ,bg :extend t))))
        (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                            'face `(:background ,bg :foreground ,sep :extend t)))
        ;; Body sections
        (let ((first-sec t))
          (dolist (sec sections)
            (let ((sec-title (car sec))
                  (items (cdr sec)))
              (unless first-sec
                (insert (propertize "\n" 'face `(:background ,bg :extend t))))
              (setq first-sec nil)
              (when (and (stringp sec-title) (not (string-empty-p sec-title)))
                (insert (propertize (concat " " sec-title)
                                    'face `(:background ,bg :foreground ,acc :weight semibold
                                                        :box (:line-width (0 . 2) :color ,bg)))
                        (propertize "\n" 'face `(:background ,bg :extend t))))
              (dolist (it items)
                (cond
                 ((stringp it)
                  (insert (propertize
                           (concat "  " (truncate-string-to-width it (- card-w 4) nil nil "…"))
                           'face `(:background ,bg :foreground ,fgm
                                               :box (:line-width (0 . 2) :color ,bg)))
                          (propertize "\n" 'face `(:background ,bg :extend t))))
                 ((consp it)
                  (let* ((lbl (format "  %-14s " (or (car it) "")))
                         (rest (cdr it))
                         (val (if (consp rest) (car rest) rest))
                         (tone (and (consp rest) (cadr rest)))
                         (vcol (egfx-browser--info-card-tone-color tone pal))
                         (vbudget (max 12 (- card-w 19)))
                         (vstr (truncate-string-to-width (format "%s" (or val "")) vbudget nil nil "…")))
                    (insert
                     (propertize lbl 'face `(:background ,bg :foreground ,fgd
                                                         :box (:line-width (0 . 2) :color ,bg)))
                     (propertize vstr 'face `(:background ,bg :foreground ,vcol
                                                          :weight ,(if (memq tone '(:ok :warn :err :accent))
                                                                       'semibold 'normal)
                                                          :box (:line-width (0 . 2) :color ,bg)))
                     (propertize "\n" 'face `(:background ,bg :extend t))))))))))
        ;; Footer separator + clickable action pills
        (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                            'face `(:background ,bg :foreground ,sep :extend t)))
        (insert (propertize " " 'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg))))
        (let ((col 1)
              (max-col (- card-w 2))
              (all-acts (append actions
                                (when (functionp buffer-fn)
                                  (list (list "E" "Full"
                                              (lambda ()
                                                (let ((sw egfx-browser--info-card-source-window)
                                                      (bfn buffer-fn))
                                                  (egfx-browser--info-card-close)
                                                  (when (window-live-p sw) (select-window sw))
                                                  (funcall bfn))))))
                                (list (list "q" "Close" #'egfx-browser--info-card-close)))))
          (dolist (act all-acts)
            (let* ((k (nth 0 act))
                   (lbl (nth 1 act))
                   (fn (nth 2 act))
                   (amap (let ((m (make-sparse-keymap))
                               (cb fn))
                           (define-key m [down-mouse-1] #'ignore)
                           (define-key m [mouse-1]
                                       (lambda (_e)
                                         (interactive "e")
                                         (funcall cb)))
                           m))
                   (pill (concat
                          (propertize k 'face `(:background ,bg :foreground ,acc :weight bold
                                                            :box (:line-width (0 . 4) :color ,bg)))
                          (propertize (concat " " lbl "  ")
                                      'face `(:background ,bg :foreground ,fgd
                                                          :box (:line-width (0 . 4) :color ,bg)))))
                   (pw (string-width pill)))
              (add-text-properties
               0 (length pill)
               (list 'mouse-face `(:background ,sel-bg :foreground ,fg
                                               :box (:line-width (0 . 4) :color ,sel-bg))
                     'help-echo (format "%s (%s)" lbl k)
                     'keymap amap)
               pill)
              (when (and (> col 1) (> (+ col pw) max-col))
                (insert (propertize "\n" 'face `(:background ,bg :extend t))
                        (propertize " " 'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg))))
                (setq col 1))
              (insert pill)
              (setq col (+ col pw)))))
        (goto-char (point-min))))
    (cons buf pal)))

(cl-defun egfx-browser--popup-show-info-card
    (&key title subtitle sections actions buffer-fn)
  "Display a centered floating inspector card over the active browser window.
TITLE and SUBTITLE form the card header; SECTIONS is a list of
`(SECTION-HEADER . ITEMS)' where each item is a string or `(LABEL . VALUE)'
or `(LABEL VALUE TONE)'; ACTIONS is a list of `(KEY LABEL FN)'; BUFFER-FN
is a zero-arg function opening the full Emacs buffer when pressing `E'."
  ;; Dismiss any open Browser Hub or toast so overlays never stack.
  (when (and (fboundp 'egfx-browser--popover-live-p)
             (egfx-browser--popover-live-p)
             (fboundp 'egfx-browser--popover-close))
    (egfx-browser--popover-close))
  (when (egfx-browser--session-toast-live-p)
    (egfx-browser--session-toast-close))
  (if (and (fboundp 'egfx-browser--shell-active-p)
           (fboundp 'egfx-browser--info-egaf-show)
           (egfx-browser--shell-active-p))
      (egfx-browser--info-egaf-show
       :title title :subtitle subtitle :sections sections
       :actions actions :buffer-fn buffer-fn)
    (let* ((parent (selected-frame))
         (sw (if (fboundp 'egfx-browser--target-browser-window)
                 (egfx-browser--target-browser-window)
               (selected-window)))
         (card-w (min 68 (max 44 (- (frame-width parent) 6))))
         (rendered (egfx-browser--info-card-render
                    title subtitle sections actions buffer-fn card-w))
         (buf (car rendered))
         (pal (cdr rendered))
         (bg (plist-get pal :toolbar-bg))
         (fg (plist-get pal :fg))
         (sep (plist-get pal :sep)))
    (if (not (display-graphic-p))
        (if (functionp buffer-fn) (funcall buffer-fn) (egfx-browser--display-panel-buffer buf))
      (setq egfx-browser--info-card-source-window sw)
      (if (and (framep egfx-browser--info-card-frame)
               (frame-live-p egfx-browser--info-card-frame))
          (progn
            (unless (eq (frame-parent egfx-browser--info-card-frame) parent)
              (set-frame-parameter egfx-browser--info-card-frame 'parent-frame parent))
            (egfx-browser--popup-apply-theme egfx-browser--info-card-frame bg sep))
        (setq egfx-browser--info-card-frame
              (egfx-browser--popup-make-frame
               parent
               :width card-w
               :height 16
               :bg bg
               :fg fg
               :border-color sep
               :fringe 10
               :minibuffer nil)))
      (let* ((f egfx-browser--info-card-frame)
             (win (frame-root-window f))
             (cw (frame-char-width f))
             (ch (frame-char-height f)))
        (set-window-dedicated-p win nil)
        (set-window-buffer win buf)
        (set-window-dedicated-p win t)
        (let* ((px-w (+ (* card-w cw) 20))
               (sz (egfx-browser--popup-measure-size f :ignore-eol t))
               (lines (with-current-buffer buf (count-lines (point-min) (point-max))))
               (fallback-h (+ (* (+ lines 2) (+ ch 4)) 16))
               (content-h (if (and (consp sz) (> (cdr sz) 0))
                              (+ (cdr sz) (max 10 (/ ch 2)))
                            fallback-h))
               (px-h (min (* 28 ch) content-h)))
          (egfx-browser--popup-apply-geometry
           f px-w px-h
           :anchor-window sw
           :margin 12
           :force t
           :reveal t
           :use-pixel-size t))
        (select-frame parent)
        (when (window-live-p sw) (select-window sw))
        ;; Single-key navigation, scrolling, and quick actions
        (let ((kmap (make-sparse-keymap))
              (scroll-fn
               (lambda (delta)
                 (lambda ()
                   (interactive)
                   (when (egfx-browser--info-card-live-p)
                     (let ((w (frame-root-window egfx-browser--info-card-frame)))
                       (when (window-live-p w)
                         (with-selected-window w
                           (ignore-errors (scroll-up delta))))))))))
          (let ((jump-fn
                 (lambda (to-end)
                   (lambda ()
                     (interactive)
                     (when (egfx-browser--info-card-live-p)
                       (let ((w (frame-root-window egfx-browser--info-card-frame)))
                         (when (window-live-p w)
                           (with-selected-window w
                             (goto-char (if to-end (point-max) (point-min)))
                             (set-window-start w (if to-end (max (point-min) (- (point-max) 200)) (point-min)))))))))))
            (define-key kmap (kbd "j") (funcall scroll-fn 2))
            (define-key kmap (kbd "n") (funcall scroll-fn 2))
            (define-key kmap (kbd "C-n") (funcall scroll-fn 2))
            (define-key kmap (kbd "<down>") (funcall scroll-fn 2))
            (define-key kmap (kbd "SPC") (funcall scroll-fn 8))
            (define-key kmap (kbd "<next>") (funcall scroll-fn 8))
            (define-key kmap (kbd "C-v") (funcall scroll-fn 8))
            (define-key kmap (kbd "k") (funcall scroll-fn -2))
            (define-key kmap (kbd "p") (funcall scroll-fn -2))
            (define-key kmap (kbd "C-p") (funcall scroll-fn -2))
            (define-key kmap (kbd "<up>") (funcall scroll-fn -2))
            (define-key kmap (kbd "DEL") (funcall scroll-fn -8))
            (define-key kmap (kbd "<backspace>") (funcall scroll-fn -8))
            (define-key kmap (kbd "<prior>") (funcall scroll-fn -8))
            (define-key kmap (kbd "M-v") (funcall scroll-fn -8))
            (define-key kmap (kbd "<home>") (funcall jump-fn nil))
            (define-key kmap (kbd "M-<") (funcall jump-fn nil))
            (define-key kmap (kbd "<end>") (funcall jump-fn t))
            (define-key kmap (kbd "M->") (funcall jump-fn t)))
          (dolist (act actions)
            (let ((k (nth 0 act))
                  (fn (nth 2 act)))
              (define-key kmap (kbd k)
                          (lambda ()
                            (interactive)
                            (funcall fn)))))
          (when (functionp buffer-fn)
            (let ((bfn buffer-fn))
              (define-key kmap (kbd "E")
                          (lambda ()
                            (interactive)
                            (let ((sw0 egfx-browser--info-card-source-window))
                              (egfx-browser--info-card-close)
                              (when (window-live-p sw0) (select-window sw0))
                              (funcall bfn))))))
          (dolist (qkey '("q" "<escape>" "C-g" "I"))
            (define-key kmap (kbd qkey)
                        (lambda ()
                          (interactive)
                          (egfx-browser--info-card-close))))
          (when (functionp egfx-browser--info-card-exit-fn)
            (let ((old egfx-browser--info-card-exit-fn)
                  (egfx-browser--info-card-replacing t))
              (setq egfx-browser--info-card-exit-fn nil)
              (funcall old)))
          (setq egfx-browser--info-card-exit-fn
                (set-transient-map
                 kmap
                 (lambda ()
                   (and (egfx-browser--info-card-live-p)
                        (or (eq (lookup-key kmap (this-command-keys-vector)) this-command)
                            (let ((ev last-input-event))
                              (and (listp ev)
                                   (let* ((pos (event-start ev))
                                          (w (and (consp pos) (posn-window pos))))
                                     (and (window-live-p w)
                                          (eq (window-frame w) egfx-browser--info-card-frame))))))))
                 #'egfx-browser--info-card-close)))
        f)))))

;; ---------------------------------------------------------------------------
;; Non-Blocking Top-Right Session Restore Toast Popup
;; ---------------------------------------------------------------------------

(defconst egfx-browser--session-toast-buffer-name " *Browser Session Restore*"
  "Hidden buffer backing the top-right startup session restore popup.")

(defvar egfx-browser--session-toast-frame nil
  "Reusable top-right floating `child-frame' prompting to restore a session.")

(defvar egfx-browser--session-toast-timer nil
  "Auto-dismiss timer for the startup session restore toast.")

(defvar egfx-browser--session-toast-anchor-window nil
  "Anchor browser window for repositioning the session restore toast.")

(defvar egfx-browser--session-toast-pending nil
  "Non-nil while the startup session restore toast is scheduled to appear.
Prevents continuous WAL autosave from clobbering the saved session on disk
during `egfx-browser--startup-session-toast-delay' before the toast renders.")

(defun egfx-browser--session-toast-live-p ()
  "Return non-nil when the top-right session restore popup is visible."
  (or (and (fboundp 'egfx-browser--toast-egaf-live-p)
           (egfx-browser--toast-egaf-live-p))
      (and (framep egfx-browser--session-toast-frame)
           (frame-live-p egfx-browser--session-toast-frame)
           (frame-visible-p egfx-browser--session-toast-frame))))

(defun egfx-browser--session-toast-active-p ()
  "Return non-nil when the startup session restore toast is pending or visible."
  (or egfx-browser--session-toast-pending
      (egfx-browser--session-toast-live-p)))

(defun egfx-browser--session-toast-on-resize (frame)
  "Keep the top-right session restore toast anchored when FRAME resizes."
  (when (and (egfx-browser--session-toast-live-p)
             (eq frame (frame-parent egfx-browser--session-toast-frame)))
    (egfx-browser--popup-position-top-right
     egfx-browser--session-toast-frame
     egfx-browser--session-toast-anchor-window
     12 10)))

(defun egfx-browser--session-toast-close (&optional suppress-flush)
  "Hide the top-right session restore popup cleanly without stealing focus.
When SUPPRESS-FLUSH is nil and a pending or visible toast was pausing
continuous WAL autosave, flush current open tabs now that the prompt closed."
  (let ((was-active (egfx-browser--session-toast-active-p)))
    (setq egfx-browser--session-toast-pending nil)
    (when (fboundp 'egfx-browser--toast-egaf-close)
      (egfx-browser--toast-egaf-close suppress-flush))
    (egfx-browser--popup-dismiss-tooltip t)
    (when (timerp egfx-browser--session-toast-timer)
      (cancel-timer egfx-browser--session-toast-timer)
      (setq egfx-browser--session-toast-timer nil))
    (remove-hook 'window-size-change-functions #'egfx-browser--session-toast-on-resize)
    (let ((frame egfx-browser--session-toast-frame))
      (setq egfx-browser--session-toast-anchor-window nil)
      (when (and (framep frame) (frame-live-p frame) (frame-visible-p frame))
        (ignore-errors (make-frame-invisible frame t))
        (when (fboundp 'egfx-refresh)
          (run-at-time 0 nil #'egfx-refresh))))
    (when (and was-active
               (not suppress-flush)
               (fboundp 'egfx-browser--all-buffers)
               (egfx-browser--all-buffers)
               (fboundp 'egfx-browser--session-mark-dirty))
      (egfx-browser--session-mark-dirty t))))

(defun egfx-browser--session-toast-contrast-fg (bg-hex)
  "Return legible button foreground (`#ffffff' or `#111827') over BG-HEX."
  (let ((lum (and (fboundp 'egfx-browser--color-luminance)
                  (egfx-browser--color-luminance bg-hex))))
    (if (and lum (>= lum 0.56)) "#111827" "#ffffff")))

(defun egfx-browser--session-toast-render (count restore-fn card-w)
  "Render session restore toast for COUNT tabs into its hidden buffer.
Clicking Restore invokes RESTORE-FN after hiding the popup.
Return `(BUFFER . PALETTE)'."
  (let* ((pal (egfx-browser--info-card-palette))
         (bg (plist-get pal :toolbar-bg))
         (hov-bg (or (plist-get pal :hover-bg) bg))
         (fg (plist-get pal :fg))
         (fgm (or (plist-get pal :fg-muted) fg))
         (fgd (plist-get pal :fg-dim))
         (acc (or (plist-get pal :accent) "#2563eb"))
         (err (or (plist-get pal :err) "#dc2626"))
         (pri (if (fboundp 'egfx-browser--button-pill-colors)
                  (egfx-browser--button-pill-colors pal 'primary)
                (let ((afg (egfx-browser--session-toast-contrast-fg acc)))
                  (list :bg acc :fg afg :hover-bg acc :hover-fg afg))))
         (sec (if (fboundp 'egfx-browser--button-pill-colors)
                  (egfx-browser--button-pill-colors pal 'secondary)
                (list :bg (or (plist-get pal :pill-bg) hov-bg)
                      :fg fgm
                      :hover-bg (or (plist-get pal :pill-hover) hov-bg)
                      :hover-fg fg)))
         (pri-bg (plist-get pri :bg))
         (pri-fg (plist-get pri :fg))
         (pri-hbg (plist-get pri :hover-bg))
         (pri-hfg (plist-get pri :hover-fg))
         (sec-bg (plist-get sec :bg))
         (sec-fg (plist-get sec :fg))
         (sec-hbg (plist-get sec :hover-bg))
         (sec-hfg (plist-get sec :hover-fg))
         (buf (get-buffer-create egfx-browser--session-toast-buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (close-map (let ((m (make-sparse-keymap)))
                         (define-key m [down-mouse-1] #'ignore)
                         (define-key m [mouse-1]
                                     (lambda (_e)
                                       (interactive "e")
                                       (egfx-browser--session-toast-close)))
                         m))
            (restore-map (let ((m (make-sparse-keymap))
                               (fn restore-fn))
                           (define-key m [down-mouse-1] #'ignore)
                           (define-key m [mouse-1]
                                       (lambda (_e)
                                         (interactive "e")
                                         (egfx-browser--session-toast-close t)
                                         (when (functionp fn)
                                           (funcall fn))))
                           m)))
        (setq-local mode-line-format nil)
        (setq-local header-line-format " ")
        (setq-local cursor-type nil)
        (setq-local cursor-in-non-selected-windows nil)
        (setq-local truncate-lines t)
        (setq-local fringe-indicator-alist '((truncation nil nil)))
        (when (boundp 'display-line-numbers)
          (setq-local display-line-numbers nil))
        (setq-local face-remapping-alist
                    `((default (:background ,bg :foreground ,fg))
                      (header-line (:background ,bg :foreground ,bg :box nil
                                                :underline nil :overline nil :height 0.45))))
        (erase-buffer)
        ;; Row 1: Title + right-aligned close `×'
        (let ((xbtn (propertize " × "
                                'face `(:background ,bg :foreground ,fgd :weight bold
                                                    :underline nil
                                                    :box (:line-width (0 . 4) :color ,bg))
                                'mouse-face `(:background ,hov-bg :foreground ,err :weight bold
                                                          :underline nil
                                                          :box (:line-width (0 . 4) :color ,hov-bg))
                                'help-echo "Dismiss"
                                'keymap close-map)))
          (insert
           (propertize " Restore previous session?"
                       'face `(:background ,bg :foreground ,fg :weight bold
                                           :box (:line-width (0 . 4) :color ,bg)))
           (propertize " "
                       'display (if (fboundp 'egfx-browser--align-right-buffer-spec)
                                    (egfx-browser--align-right-buffer-spec xbtn 4)
                                  `(space :align-to (- right 4)))
                       'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg)))
           xbtn
           (propertize "\n" 'face `(:background ,bg :extend t))))
        ;; Row 2: Tab count summary (including keyboard shortcut hint)
        (insert
         (propertize (truncate-string-to-width
                      (format " %d saved %s · lazy · M r"
                              count (if (= count 1) "tab" "tabs"))
                      (max 20 (- card-w 2)) nil nil "…")
                     'face `(:background ,bg :foreground ,fgd
                                         :box (:line-width (0 . 2) :color ,bg)))
         (propertize "\n" 'face `(:background ,bg :extend t)))
        ;; Row 3: Primary Restore + Dismiss pill buttons (both use background
        ;; highlight lift on hover with zero underline and zero layout shift).
        (insert
         (propertize " " 'face `(:background ,bg :box (:line-width (0 . 6) :color ,bg)))
         (propertize " Restore "
                     'face `(:background ,pri-bg :foreground ,pri-fg :weight bold
                                         :underline nil
                                         :box (:line-width (4 . 3) :color ,pri-bg))
                     'mouse-face `(:background ,pri-hbg :foreground ,pri-hfg :weight bold
                                               :underline nil
                                               :box (:line-width (4 . 3) :color ,pri-hbg))
                     'help-echo "Restore saved browser tabs lazily in the background"
                     'keymap restore-map)
         (propertize "  " 'face `(:background ,bg :box (:line-width (0 . 6) :color ,bg)))
         (propertize " Dismiss "
                     'face `(:background ,sec-bg :foreground ,sec-fg :weight semibold
                                         :underline nil
                                         :box (:line-width (4 . 3) :color ,sec-bg))
                     'mouse-face `(:background ,sec-hbg :foreground ,sec-hfg :weight semibold
                                               :underline nil
                                               :box (:line-width (4 . 3) :color ,sec-hbg))
                     'help-echo "Keep browsing without restoring previous session"
                     'keymap close-map)
         (propertize "\n" 'face `(:background ,bg :extend t)))
        (goto-char (point-min))))
    (cons buf pal)))

(defun egfx-browser--popup-show-session-toast (count restore-fn &optional anchor-window timeout)
  "Show a non-blocking top-right floating popup offering to restore COUNT tabs.
Clicking Restore closes the popup and calls RESTORE-FN.  ANCHOR-WINDOW
defaults to the active browser window.  Auto-dismisses after TIMEOUT seconds
\(default 20; pass 0 to disable auto-dismiss).  Falls back to a non-blocking
echo-area hint on TTY frames."
  (cond
   ((and (fboundp 'egfx-browser--shell-active-p)
         (fboundp 'egfx-browser--toast-egaf-show)
         (egfx-browser--shell-active-p))
    (egfx-browser--toast-egaf-show count restore-fn anchor-window timeout))
   ((not (display-graphic-p))
    (message "Previous browser session has %d %s — run M-x egfx-browser-session-restore (M r) to restore"
             count (if (= count 1) "tab" "tabs"))
    nil)
   (t
    (let* ((sw (or (and (window-live-p anchor-window) anchor-window)
                   (and (fboundp 'egfx-browser--target-browser-window)
                        (egfx-browser--target-browser-window))
                   (selected-window)))
           (parent (if (window-live-p sw) (window-frame sw) (selected-frame)))
           (card-w (min 38 (max 30 (- (frame-width parent) 6))))
           (rendered (egfx-browser--session-toast-render count restore-fn card-w))
           (buf (car rendered))
           (pal (cdr rendered))
           (bg (plist-get pal :toolbar-bg))
           (fg (plist-get pal :fg))
           (sep (plist-get pal :sep)))
      (when (timerp egfx-browser--session-toast-timer)
        (cancel-timer egfx-browser--session-toast-timer)
        (setq egfx-browser--session-toast-timer nil))
      (setq egfx-browser--session-toast-anchor-window sw)
      (if (and (framep egfx-browser--session-toast-frame)
               (frame-live-p egfx-browser--session-toast-frame))
          (progn
            (unless (eq (frame-parent egfx-browser--session-toast-frame) parent)
              (set-frame-parameter egfx-browser--session-toast-frame 'parent-frame parent))
            (egfx-browser--popup-apply-theme egfx-browser--session-toast-frame bg sep))
        (setq egfx-browser--session-toast-frame
              (egfx-browser--popup-make-frame
               parent
               :width card-w
               :height 4
               :bg bg
               :fg fg
               :border-color sep
               :fringe 10
               :minibuffer nil)))
      (let* ((f egfx-browser--session-toast-frame)
             (win (frame-root-window f))
             (cw (frame-char-width f))
             (ch (frame-char-height f))
             (frame-resize-pixelwise t))
        (set-window-dedicated-p win nil)
        (set-window-buffer win buf)
        (set-window-dedicated-p win t)
        (let* ((px-w (+ (* card-w cw) 20))
               (hl-h (or (and (fboundp 'window-header-line-height)
                              (window-header-line-height win))
                         0))
               (top-pad (if (> hl-h 0) hl-h (max 6 (round (* 0.45 ch)))))
               (sz (egfx-browser--popup-measure-size f :ignore-eol t))
               (fallback-h (+ top-pad (* 3 (+ ch 8)) top-pad))
               (px-h (if (and (consp sz) (> (cdr sz) 0))
                         (+ top-pad (cdr sz) top-pad)
                       fallback-h)))
          (set-frame-size f px-w px-h t)
          (egfx-browser--popup-position-top-right f sw 12 10)
          (unless (frame-visible-p f)
            (make-frame-visible f))
          (unless (eq system-type 'darwin)
            (ignore-errors (raise-frame f)))
          (when (and (framep parent) (frame-live-p parent)
                     (eq (selected-frame) f))
            (select-frame parent))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)
            (run-at-time 0.05 nil
                         (lambda ()
                           (when (egfx-browser--session-toast-live-p)
                             (egfx-refresh))))))
        (add-hook 'window-size-change-functions #'egfx-browser--session-toast-on-resize)
        (let ((secs (if (null timeout) 20 timeout)))
          (when (and (numberp secs) (> secs 0))
            (setq egfx-browser--session-toast-timer
                  (run-at-time secs nil #'egfx-browser--session-toast-close))))
        f)))))

(provide 'egfx-browser-popup)
;;; egfx-browser-popup.el ends here
