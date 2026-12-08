;;; egfx-browser-popup.el --- Shared floating child-frame popup helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal shared child-frame management for `egfx-browser' floating overlays
;; (`egfx-browser-menu' transient card and `egfx-browser-hub' unified card):
;;   - `egfx-browser-panel-style' preference (`popup', `split', `same-window')
;;   - Hidden-at-creation borderless child-frame allocation
;;   - Theme-derived background, border, and fringe face synchronization
;;   - Unwrapped pixel-bounds measurement and atomic geometry/centering
;;   - Safe teardown with parent frame / window focus restoration and `egfx'
;;     occlusion refresh

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defcustom egfx-browser-panel-style 'popup
  "Presentation style for browser Hub panels (Bookmarks, History, Downloads).
- `popup': centered floating `child-frame' Hub (`egfx-browser-hub') without
  resizing the underlying WebView (automatically falls back to a buffer on
  non-GUI frames).
- `split': full `tabulated-list-mode' manager buffer via `pop-to-buffer'.
- `same-window': full `tabulated-list-mode' manager buffer in the current
  window via `switch-to-buffer'."
  :type '(choice (const :tag "Centered floating Hub (default)" popup)
                 (const :tag "Split window manager buffer" split)
                 (const :tag "Same-window manager buffer" same-window))
  :group 'egfx-browser)

(defcustom egfx-browser-popover-auto-search t
  "When non-nil, opening the floating Browser Hub starts live fuzzy search.
You can immediately type (including OS IME) to filter tabs, bookmarks, history,
or downloads, use `C-n'/`C-p'/arrows to move, `TAB'/`S-TAB' to switch sections,
and `RET' to open.  When nil, the Hub opens in single-key navigation mode
\(`1-9', `j'/`k', `TAB', `d', `E') and `/` starts fuzzy search."
  :type 'boolean
  :group 'egfx-browser)

(defun egfx-browser--display-panel-buffer (buf)
  "Display manager buffer BUF honoring `egfx-browser-panel-style'."
  (if (eq egfx-browser-panel-style 'same-window)
      (switch-to-buffer buf)
    (pop-to-buffer buf))
  buf)

(defun egfx-browser--popup-apply-theme (frame bg border-color)
  "Apply background BG and BORDER-COLOR faces to live child FRAME."
  (when (and (framep frame) (frame-live-p frame))
    (when bg
      (set-frame-parameter frame 'background-color bg))
    (when (and border-color (facep 'child-frame-border))
      (set-face-background 'child-frame-border border-color frame))
    (when (and border-color (facep 'internal-border))
      (set-face-background 'internal-border border-color frame))
    (when (and bg (facep 'fringe))
      (set-face-background 'fringe bg frame))))

(cl-defun egfx-browser--popup-make-frame
    (parent &key width height bg fg border-color (fringe 10)
            (minibuffer nil) extra-params)
  "Create an initially hidden floating child frame over PARENT.
WIDTH and HEIGHT are initial character cell dimensions; BG, FG, and
BORDER-COLOR style the surface and 1px frame border; FRINGE sets both
left and right fringe widths in pixels; MINIBUFFER selects the child
frame's minibuffer parameter; EXTRA-PARAMS is an alist prepended to the
frame parameters."
  (let* ((params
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
             (vertical-scroll-bars . nil)
             (horizontal-scroll-bars . nil)
             (menu-bar-lines . 0)
             (tool-bar-lines . 0)
             (tab-bar-lines . 0)
             (background-color . ,bg)
             (foreground-color . ,fg)
             (background-mode . ,(frame-parameter parent 'background-mode))
             (width . ,width)
             (height . ,height)
             (z-group . above))))
         (frame
          (let ((default-frame-alist nil)
                (window-system-default-frame-alist nil)
                (after-make-frame-functions nil))
            (make-frame params))))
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
               (x (max pad (min (max pad (- pw fw pad))
                                (+ wl (/ (- (- wr wl) fw) 2)))))
               (y (max pad (min (max pad (- ph fh pad))
                                (+ wt (/ (- (- wb wt) fh) 2)))))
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

(provide 'egfx-browser-popup)
;;; egfx-browser-popup.el ends here
