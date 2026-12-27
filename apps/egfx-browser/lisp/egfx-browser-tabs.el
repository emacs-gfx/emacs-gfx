;;; egfx-browser-tabs.el --- Tab UI modes, sidebar, popover, lifecycle, and sessions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manages configurable single-row-safe browser tab presentation modes
;; (`sidebar' Arc/Zen vertical sidebar, `popover' floating child-frame card,
;; `compact' Safari single-bar inline tabs, and `none'), theme-derived hex
;; chrome palettes, cached Retina vector SVG icons, closed-tab recovery
;; (`egfx-browser-undo-close'), duplication, pinning, background WebView
;; hibernation/suspension, and lazy-mounted named sessions.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'subr-x)
(require 'egfx)
(require 'egaf)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-favicon)
(require 'egfx-browser-session)
(require 'egfx-browser-client)

(defvar egfx-browser--suspended)
(defvar egfx-browser--pending-load)
(defvar egfx-browser--web-focused)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--pinned)
(defvar egfx-browser--muted)
(defvar egfx-browser--playing-audio)
(defvar egfx-browser--loading)
(defvar egfx-browser--canvas)
(defvar egfx-browser--host-window)
(defvar egfx-browser--title)
(defvar egfx-browser--url)
(defvar egfx-browser--last-active)
(defvar egfx-browser--parent-tab-id)
(defvar egfx-browser--group-id)
(defvar egfx-browser--pinned-home-url)
(defvar egfx-browser--archived-earlier)
(defvar egfx-browser--tab-groups)
(defvar egfx-browser--space-id)
(defvar egfx-browser--space-last-buffer)
(defvar egfx-browser--space-groups-cache)
(defvar egfx-browser--space-split-secondary)
(defvar egfx-browser--split-secondary-buffer nil)
(defvar egfx-browser--outgoing-window-buffer nil)
(defvar egfx-browser--first-paint-pending)
(defvar egfx-browser--manual-suspend-visible)
(defvar egfx-browser--host-mode)
(defvar egfx-browser--kill-refresh-timer)
(defvar egfx-browser-show-load-progress)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" (&optional all-spaces))
(declare-function egfx-browser--buffer-in-space-p "egfx-browser-app" (buf space-id))
(declare-function egfx-browser--active-mode-map "egfx-browser-app" ())
(declare-function egfx-browser--normalize-target "egfx-browser-app" (input))
(declare-function egfx-browser--canvas-of "egfx-browser-app" (buffer))
(declare-function egfx-browser--short-host "egfx-browser-app" (url))
(declare-function egfx-browser--hl-escape "egfx-browser-app" (text))
(declare-function egfx-browser--hl-button "egfx-browser-app"
                  (text face help command &optional hover-face shift-command disabled icon-spec drag-tab-buf))
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--suspend-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser--toggle-pin-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser--open-restored-tab "egfx-browser-app" (entry background))
(declare-function egfx-browser--buffer-session-entry "egfx-browser-app" (buffer active-p))
(declare-function egfx-browser-goto "egfx-browser-app" (url-or-query))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser--open-with-options "egfx-browser-app" (url-or-query &rest args))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser-toggle-mute "egfx-browser-app" ())
(declare-function egfx-browser--transition-cover-on-switch "egfx-browser-app"
                  (win target))
(declare-function egfx-browser--transition-cover-clear "egfx-browser-app"
                  (&optional refresh-p))
(declare-function egfx-browser--transition-cover-detach-to-owned "egfx-browser-app"
                  ())
(declare-function egfx-browser--transition-cover-steal-owned-for "egfx-browser-app"
                  (win prev-buf))
(declare-function egfx-browser--transition-cover-begin-owned "egfx-browser-app"
                  (owned-cv target-buf win))
(declare-function egfx-browser--mount-in-window "egfx-browser-app"
                  (buf win))
(declare-function egfx-browser--release-focus-native "egfx-browser-app"
                  (canvas))
(declare-function egfx-browser--retire-canvas-for-close "egfx-browser-app"
                  (cv))
(declare-function egfx-browser--flush-deferred-close-canvases "egfx-browser-app"
                  ())
(declare-function egfx-browser--spare-discard "egfx-browser-app" ())
(declare-function egfx-browser-bookmark-add "egfx-browser-library"
                  (&optional url title folder tags notes))
(declare-function egfx-browser--primary-browser-window "egfx-browser-shell"
                  (&optional frame))
(declare-function egfx-browser--shell-active-p "egfx-browser-shell" (&optional window))
(declare-function egfx-browser--shell-sync "egfx-browser-shell" (&optional immediate))
(declare-function egfx-browser--shell-hide-hover-preview "egfx-browser-shell" ())
(declare-function egfx-browser--shell-detach-for-idle-teardown "egfx-browser-shell" ())
(declare-function egfx-browser--shell-finish-idle-teardown "egfx-browser-shell" (pair))
(declare-function egfx-browser--shell-sidebar-toggle "egfx-browser-shell" (&optional focus))
(declare-function egfx-browser--shell-sidebar-open-p "egfx-browser-shell" ())
(declare-function egfx-browser--hub-egaf-open "egfx-browser-shell" (&optional section &rest args))
(declare-function egfx-browser-omni-switcher "egfx-browser-shell" ())
(declare-function egfx-browser--split-on-buffer-closed "egfx-browser-shell" (buf))
(declare-function egfx-browser--popover-live-p "egfx-browser-hub" ())
(declare-function egfx-browser--popover-close "egfx-browser-hub" ())
(declare-function egfx-browser--hub-notify-changed "egfx-browser-hub" (section))
(declare-function egfx-browser-tabs-popover "egfx-browser-hub" ())
(declare-function egfx-browser--start-page-url-p "egfx-browser-start" (url))
(declare-function egfx-browser--start-page-refresh-all "egfx-browser-start" ())

(defcustom egfx-browser-chrome-layout 'topbar
  "Default layout for `egfx-browser''s GPU chrome shell.
- `topbar': Single-row uniform-width top tab bar; double-click the active tab
  or press `<f6>' to edit URL inline, and toggle the vertical sidebar anytime
  via `v', `s-b', or the top-left sidebar button (default).
- `classic': Two-row Chrome/Edge header with tab strip on Row 1 and persistent
  inline editable address bar + navigation controls on Row 2.
- `sidebar': Open the collapsible full-height vertical sidebar by default
  (floats as a non-resizing drawer on narrow windows).
- `minimal': Compact single-row address bar only (rely on Emacs `tab-bar-mode'
  or `V' Omni-Switcher)."
  :type '(choice (const :tag "Single-row top tab bar (default)" topbar)
                 (const :tag "Classic 2-row tab strip + address bar" classic)
                 (const :tag "Vertical sidebar open by default" sidebar)
                 (const :tag "Minimal address bar only" minimal))
  :set (lambda (sym val)
         (set-default sym val)
         (when (boundp 'egfx-browser-tab-style)
           (set-default 'egfx-browser-tab-style
                        (pcase val
                          ('sidebar 'sidebar)
                          ('minimal 'none)
                          (_ 'compact))))
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-tab-style 'compact
  "Obsolete legacy tab presentation variable; prefer `egfx-browser-chrome-layout'.
Maps `sidebar' -> `sidebar', `popover'/`none' -> `minimal', and
`compact'/`fixed' -> `topbar'."
  :type '(choice (const :tag "Safari compact single-bar" compact)
                 (const :tag "Fixed-width single-bar tabs" fixed)
                 (const :tag "Arc/Zen vertical sidebar" sidebar)
                 (const :tag "Floating tab popover card" popover)
                 (const :tag "None (minimal address bar only)" none))
  :set (lambda (sym val)
         (set-default sym val)
         (when (boundp 'egfx-browser-chrome-layout)
           (set-default 'egfx-browser-chrome-layout
                        (pcase val
                          ('sidebar 'sidebar)
                          ((or 'popover 'none) 'minimal)
                          (_ 'topbar))))
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)
(make-obsolete-variable 'egfx-browser-tab-style 'egfx-browser-chrome-layout "0.8.0")

(defun egfx-browser--chrome-layout-from-legacy (style)
  "Map legacy `egfx-browser-tab-style' STYLE to canonical chrome layout."
  (pcase style
    ('sidebar 'sidebar)
    ((or 'popover 'none) 'minimal)
    (_ 'topbar)))

(defun egfx-browser--effective-chrome-layout ()
  "Return active canonical layout (`topbar', `classic', `sidebar', or `minimal').
Honors `egfx-browser-chrome-layout' and dynamic bindings of obsolete
`egfx-browser-tab-style'."
  (let ((lay (if (boundp 'egfx-browser-chrome-layout)
                 egfx-browser-chrome-layout
               'topbar))
        (leg (and (boundp 'egfx-browser-tab-style) egfx-browser-tab-style)))
    (cond
     ((memq lay '(classic sidebar minimal)) lay)
     ((memq leg '(sidebar popover none))
      (egfx-browser--chrome-layout-from-legacy leg))
     (t 'topbar))))

(defcustom egfx-browser-ui-scale 'inherit
  "UI density & HiDPI scale override for `egfx-browser' GPU chrome and popups.
- `inherit' (or nil, default): Follow global `egaf-scale' (which defaults to
  `auto', harmonizing macOS Retina, Windows 150%/200% DPI-aware frames, Linux
  Wayland/X11 `Xft.dpi', and custom Emacs font sizes across all EGAF apps).
- `auto': Use pure automatic frame DPI/font scaling, ignoring `egaf-scale'.
- Positive number (e.g. 0.9, 1.15): Multiply global `egaf-scale' for
  `egfx-browser' only.
- `(:fixed . N)' or `(fixed . N)': Lock exact raw scale factor N (0.5-3.5)."
  :type '(choice (const :tag "Inherit global egaf-scale (default)" inherit)
                 (const :tag "Automatic (match frame DPI & font)" auto)
                 (number :tag "Relative scale multiplier (e.g. 0.9, 1.15)")
                 (cons :tag "Fixed raw scale" (const :fixed) (number :tag "Scale")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--shell-on-ui-scale-change)
           (egfx-browser--shell-on-ui-scale-change))
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defun egfx-browser--ui-scale (&optional frame)
  "Return effective UI scale factor for `egfx-browser' on FRAME.
Delegates to EGAF's `egaf-scale' composed with `egfx-browser-ui-scale'."
  (egaf-scale frame (and (boundp 'egfx-browser-ui-scale)
                            egfx-browser-ui-scale)))

(defun egfx-browser--frame-char-w (&optional frame)
  "Return character column width in FRAME coordinate pixels."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (sc (egfx-browser--ui-scale f)))
    (if (and f (display-graphic-p f))
        (float (max 4 (or (ignore-errors (frame-char-width f)) 9)))
      (* 9.0 sc))))

(cl-defun egfx-browser--resolve-dim
    (spec &key (axis 'x) default-dp container-px min-dp max-dp frame)
  "Resolve Emacs-idiomatic dimension SPEC into FRAME coordinate pixels.
Delegates to EGAF's `egaf-resolve-dim' with `egfx-browser-ui-scale'."
  (egaf-resolve-dim spec
                    :axis axis
                    :default-dp default-dp
                    :container-px container-px
                    :min-dp min-dp
                    :max-dp max-dp
                    :frame frame
                    :scale-override (and (boundp 'egfx-browser-ui-scale)
                                         egfx-browser-ui-scale)))

(defun egfx-browser--resolve-pip-size (&optional frame)
  "Return `(WIDTH . HEIGHT)' in FRAME coordinate pixels for PiP mini-frame."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (spec (and (boundp 'egfx-browser-pip-frame-size) egfx-browser-pip-frame-size))
         (w-spec (if (consp spec) (car spec) 'auto))
         (h-spec (if (consp spec) (cdr spec) 'auto))
         (fw (and f (display-graphic-p f) (frame-pixel-width f)))
         (fh (and f (display-graphic-p f) (frame-pixel-height f)))
         (w (round (egfx-browser--resolve-dim
                    w-spec :axis 'x :default-dp 480.0 :container-px fw
                    :min-dp 240.0 :frame f)))
         (h (round (egfx-browser--resolve-dim
                    h-spec :axis 'y :default-dp 270.0 :container-px fh
                    :min-dp 150.0 :frame f))))
    (cons w h)))

(define-obsolete-variable-alias 'egfx-browser-header-height
  'egfx-browser-topbar-height "0.8.0")
(defcustom egfx-browser-topbar-height 'auto
  "Height of the `egfx-browser' single-row top bar.
- `auto' (default): Automatically derives `~2.2em' (`40 dp' scaled by
  `egfx-browser--ui-scale') so macOS, Windows 150%/200%, and Linux match.
- integer N: Height in Emacs text lines (e.g. 2).
- float F (>= 1.0): Multiple of frame font height (`em', e.g. 2.2).
- float F (0.0-1.0): Fraction of browser window height.
- `(dp . N)': Explicit logical pixels (scaled by OS DPI / font).
- `(px . N)' or `(text-pixels . N)': Raw unscaled frame pixels.
- nil: Compact automatic height in text-mode fallback (`auto' in EGAF)."
  :type '(choice (const :tag "Automatic (scale with DPI & font)" auto)
                 (const :tag "Automatic compact (text-mode fallback)" nil)
                 (integer :tag "Height in text lines (e.g. 2)")
                 (float :tag "Font em multiple (>= 1.0) or window ratio (< 1.0)")
                 (cons :tag "Logical pixels (dp)" (const dp) (integer :tag "dp"))
                 (cons :tag "Raw pixels (px)" (const px) (integer :tag "px")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t))
           (when (fboundp 'egfx-browser--refresh-all-chrome)
             (egfx-browser--refresh-all-chrome))
           (when (fboundp 'egfx-refresh)
             (run-at-time 0 nil #'egfx-refresh))))
  :group 'egfx-browser)

(define-obsolete-variable-alias 'egfx-browser-sidebar-pixel-width
  'egfx-browser-sidebar-width "0.8.0")
(defcustom egfx-browser-sidebar-width 'auto
  "Width of the collapsible vertical browser sidebar.
- `auto' (or nil, default): Automatically derives `~14.5em' (`260 dp' scaled
  by `egfx-browser--ui-scale') across all OS DPIs and font aspect ratios.
- integer N: Width in Emacs character columns (e.g. 30).
- float F (0.0-1.0): Fraction of browser window width (e.g. 0.2).
- float F (>= 1.0): Multiple of frame font height (`em', e.g. 15.0).
- `(dp . N)': Explicit logical pixels (scaled by OS DPI / font).
- `(px . N)' or `(text-pixels . N)': Raw unscaled frame pixels."
  :type '(choice (const :tag "Automatic (scale with DPI & font)" auto)
                 (integer :tag "Width in character columns (e.g. 30)")
                 (float :tag "Window fraction (0.0-1.0) or em multiple (>= 1.0)")
                 (cons :tag "Logical pixels (dp)" (const dp) (integer :tag "dp"))
                 (cons :tag "Raw pixels (px)" (const px) (integer :tag "px")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-sidebar-side 'left
  "Window side used by the collapsible vertical browser sidebar and drawer."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-tab-max-width 'auto
  "Maximum width for uniform top-bar tabs.
When tabs exceed the visible strip, all visible tabs shrink uniformly
(Chrome-style) across four density tiers down to centered favicons with zero
horizontal scrolling.
- `auto' (default): Automatically derives `~10.5em' (`188 dp' scaled by
  `egfx-browser--ui-scale').
- nil or `fill': No upper cap; divide the exact visible tab strip evenly.
- integer N: Maximum width in Emacs character columns (e.g. 22).
- float F (0.0-1.0): Fraction of the visible tab strip width (e.g. 0.25).
- float F (>= 1.0): Multiple of frame font height (`em', e.g. 11.0).
- `(dp . N)': Explicit logical pixels (scaled by OS DPI / font).
- `(px . N)' or `(text-pixels . N)': Raw unscaled frame pixels."
  :type '(choice (const :tag "Automatic (scale with DPI & font)" auto)
                 (const :tag "No cap — nil (fill visible strip evenly)" nil)
                 (const :tag "No cap — fill (fill visible strip evenly)" fill)
                 (integer :tag "Max width in character columns (e.g. 22)")
                 (float :tag "Strip fraction (0.0-1.0) or em multiple (>= 1.0)")
                 (cons :tag "Logical pixels (dp)" (const dp) (integer :tag "dp"))
                 (cons :tag "Raw pixels (px)" (const px) (integer :tag "px")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-pinned-tab-style 'icon-only
  "How pinned tabs render in the top tab bar.
- `icon-only': Show only a compact website favicon without title text (default).
- `icon-title': Show website favicon together with a short title."
  :type '(choice (const :tag "Website icon only (default)" icon-only)
                 (const :tag "Icon with short title" icon-title))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-chrome-theme 'auto
  "Color theme used for `egfx-browser' chrome (top bar, sidebar, and cards).
- `auto': Derive colors from the active Emacs theme with a readability floor
  so tab labels remain legible even under low-contrast themes (default).
- `chrome': Use a built-in high-contrast Chrome-style palette that follows only
  the frame's light/dark polarity, independent of custom Emacs themes.
- `light': Always use the built-in high-contrast Chrome-style light palette.
- `dark': Always use the built-in high-contrast Chrome-style dark palette."
  :type '(choice (const :tag "Follow Emacs theme (auto)" auto)
                 (const :tag "Built-in Chrome palette (auto light/dark)" chrome)
                 (const :tag "Built-in Chrome light" light)
                 (const :tag "Built-in Chrome dark" dark))
  :set (lambda (sym val)
         (set-default sym val)
         (when (boundp 'egfx-browser--chrome-palette-cache)
           (setq egfx-browser--chrome-palette-cache nil))
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defun egfx-browser--tabs-sidebar-columns (&optional frame)
  "Return text-mode sidebar width in columns from `egfx-browser-sidebar-width'."
  (let* ((spec (and (boundp 'egfx-browser-sidebar-width)
                    egfx-browser-sidebar-width))
         (f (if (and (framep frame) (frame-live-p frame)) frame (selected-frame)))
         (cw (egfx-browser--frame-char-w f)))
    (cond
     ((or (null spec) (eq spec 'auto))
      (max 18 (min 60 (round (/ (egfx-browser--resolve-dim
                                 'auto :axis 'x :default-dp 260.0
                                 :min-dp 180.0 :max-dp 420.0 :frame f)
                                cw)))))
     ((and (integerp spec) (> spec 0))
      (max 18 (min 60 spec)))
     (t
      (max 18 (min 60 (round (/ (egfx-browser--resolve-dim
                                 spec :axis 'x :default-dp 260.0
                                 :min-dp 180.0 :max-dp 420.0 :frame f)
                                cw))))))))

(defun egfx-browser--tabs-max-width-cols (&optional frame)
  "Return text-mode max tab width in columns from `egfx-browser-tab-max-width'.
Returns nil when `egfx-browser-tab-max-width' is nil or `fill' (no cap)."
  (let* ((spec (and (boundp 'egfx-browser-tab-max-width)
                    egfx-browser-tab-max-width))
         (f (if (and (framep frame) (frame-live-p frame)) frame (selected-frame)))
         (cw (egfx-browser--frame-char-w f)))
    (cond
     ((or (null spec) (eq spec 'fill)) nil)
     ((eq spec 'auto)
      (max 10 (round (/ (egfx-browser--resolve-dim
                         'auto :axis 'x :default-dp 188.0
                         :min-dp 96.0 :max-dp 360.0 :frame f)
                        cw))))
     ((and (integerp spec) (> spec 0))
      (max 8 spec))
     (t
      (max 8 (round (/ (egfx-browser--resolve-dim
                        spec :axis 'x :default-dp 188.0
                        :min-dp 96.0 :max-dp 360.0 :frame f)
                       cw)))))))

(defcustom egfx-browser-closed-tabs-max 50
  "Maximum number of recently closed tabs kept for `egfx-browser-undo-close'."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-auto-save-session t
  "How `egfx-browser' auto-saves open tabs into SQLite WAL.
- `t': Continuously checkpoint tab mutations, real scroll offsets, and state
  in real time (150 ms debounce, crash/SIGKILL safe) plus flush on exit.
- `exit-only': Save open tabs only when Emacs exits cleanly.
- nil: Disable automatic session saving."
  :type '(choice (const :tag "Continuous crash-safe WAL + exit save" t)
                 (const :tag "Save on clean Emacs exit only" exit-only)
                 (const :tag "Disabled" nil))
  :group 'egfx-browser)

(defcustom egfx-browser-restore-session-on-startup 'ask
  "Behavior when opening the first `egfx-browser' page after Emacs starts.
Applies once per Emacs session when no browser tabs are open yet and a saved
\"default\" session exists, regardless of entry point (`egfx-browser-open',
bookmarks, `browse-url', or `egfx-browser-open-file'):
- `ask': Show a non-blocking top-right floating popup offering to restore the
  previous session lazily in the background (default; echo hint on TTY).
- `auto': Restore the saved \"default\" session automatically.
- nil: Do not prompt or restore automatically on startup."
  :type '(choice (const :tag "Top-right popup prompt" ask)
                 (const :tag "Restore previous session automatically" auto)
                 (const :tag "Disabled" nil))
  :group 'egfx-browser)

(defvar egfx-browser--startup-session-checked nil
  "Non-nil after the one-shot startup session restore check has run.")

(defvar egfx-browser--startup-session-toast-delay 0.15
  "Seconds to wait after first tab creation before showing the restore popup.")

(defcustom egfx-browser-auto-suspend-minutes nil
  "Idle minutes after which hidden browser tabs release WebView RAM (Stage 1).
Defaults to nil (disabled — open tabs stay alive without forced reloads;
press `z' to suspend a tab manually).  Set to a positive integer (e.g. 30)
to release hidden WebView processes after that many idle minutes away from
the tab (visible, Split-View, pinned, audio-playing, `need=human', and 24/7
keep-alive tabs are automatically exempt)."
  :type '(choice (const :tag "Disabled (keep tabs alive)" nil)
                 (integer :tag "Minutes"))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--tabs-update-auto-suspend-timer)
           (egfx-browser--tabs-update-auto-suspend-timer)))
  :group 'egfx-browser)

(defcustom egfx-browser-auto-archive-hours nil
  "Idle hours after which untouched unpinned tabs fold into `Earlier' (Stage 2).
Defaults to nil (disabled).  Set to a positive number of hours (e.g. 12) to
fold stale temporary tabs out of the main tab list into the collapsible
`Earlier' drawer at the bottom of the sidebar without deleting them."
  :type '(choice (const :tag "Disabled" nil)
                 (number :tag "Hours"))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--tabs-update-auto-suspend-timer)
           (egfx-browser--tabs-update-auto-suspend-timer)))
  :group 'egfx-browser)

(defvar egfx-browser--auto-stack-syncing nil
  "Non-nil while applying a live `egfx-browser-auto-stack' toggle.")

(defcustom egfx-browser-auto-stack t
  "When non-nil, automatically bundle related tabs into colored stacks.
Triggers with zero manual typing when a parent page spawns at least
`egfx-browser-auto-stack-children-threshold' child tabs or when at least
`egfx-browser-auto-stack-domain-threshold' open unpinned tabs share a domain.
Setting this to nil (via `setq', `setopt', or Customize) immediately dissolves
all automatic stacks while keeping manually created or customized tab groups."
  :type 'boolean
  :set (lambda (sym val)
         (let ((egfx-browser--auto-stack-syncing t))
           (set-default sym val))
         (when (fboundp 'egfx-browser--apply-auto-stack-setting)
           (egfx-browser--apply-auto-stack-setting val)))
  :group 'egfx-browser)

(defcustom egfx-browser-auto-stack-children-threshold 2
  "Child-tab count spawned from one parent page that triggers Auto-Stacking."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-auto-stack-domain-threshold 3
  "Same-domain unpinned tab count that triggers automatic domain stacking."
  :type 'integer
  :group 'egfx-browser)

(defconst egfx-browser--group-palette
  '("#e5c07b" "#61afef" "#98c379" "#c678dd" "#e06c75" "#56b6c2")
  "Restrained, dark-slate-harmonized accent palette for automatic tab stacks.")

(defconst egfx-browser--tabs-buffer-name "*Browser Tabs*"
  "Name of the interactive vertical tab sidebar buffer.")

(defvar egfx-browser--closed-tabs nil
  "Stack of recently closed tab plists for `egfx-browser-undo-close'.")

(defvar egfx-browser--auto-suspend-timer nil
  "Optional periodic timer suspending idle hidden browser tabs.")

(defvar egfx-browser--tabs-refresh-timer nil
  "Pending timer coalescing `*Browser Tabs*' refreshes during event bursts.")

(defvar egfx-browser--tab-order nil
  "Stable creation-ordered list of live `egfx-browser-mode' buffers.")

(defvar egfx-browser--last-browser-window nil
  "Most recently focused live window displaying an `egfx-browser-mode' buffer.")

(defvar egfx-browser--chrome-palette-cache nil
  "Cached `(KEY . PLIST)' of theme-derived `#rrggbb' chrome colors.")

(defvar egfx-browser--svg-icon-cache (make-hash-table :test #'equal)
  "O(1) cache mapping `(NAME COLOR WIDTH HEIGHT BG)' to Emacs SVG image specs.")

;; ---------------------------------------------------------------------------
;; Cached Retina Inline Vector SVG Icons (with TTY text fallbacks)
;; ---------------------------------------------------------------------------

(defun egfx-browser--svg-available-p ()
  "Return non-nil when GUI SVG icon rendering is available."
  (and (display-graphic-p)
       (fboundp 'image-type-available-p)
       (image-type-available-p 'svg)))

(defun egfx-browser--svg-icon (name color &optional width height bg-pill)
  "Return a cached crisp vector SVG image descriptor for icon NAME in COLOR.
Returns nil when SVG rendering is unavailable (falls back to text glyph).
WIDTH and HEIGHT default to 28x22 logical pixels (rasterized at Retina scale).
Optional BG-PILL paints a rounded-rectangle pill background inside the SVG."
  (when (egfx-browser--svg-available-p)
    (let* ((w (or width 28))
           (h (or height 22))
           (key (list name color w h bg-pill)))
      (or (gethash key egfx-browser--svg-icon-cache)
          (let* ((pill (if bg-pill
                           (format "<rect x='1' y='1' width='%d' height='%d' rx='6' fill='%s'/>"
                                   (- w 2) (- h 2) bg-pill)
                         ""))
                 (body
                  (pcase name
                    ('back
                     (format "<path d='M20 11H8M13.5 5.5L8 11L13.5 16.5' fill='none' stroke='%s' stroke-width='2.0' stroke-linecap='round' stroke-linejoin='round'/>"
                             color))
                    ('forward
                     (format "<path d='M8 11H20M14.5 5.5L20 11L14.5 16.5' fill='none' stroke='%s' stroke-width='2.0' stroke-linecap='round' stroke-linejoin='round'/>"
                             color))
                    ('reload
                     (format "<path d='M19.8 11A5.8 5.8 0 1 1 18.4 7.2M18.4 3.6V7.2H14.8' fill='none' stroke='%s' stroke-width='1.9' stroke-linecap='round' stroke-linejoin='round'/>"
                             color))
                    ('stop
                     (format "<path d='M9 6L19 16M19 6L9 16' fill='none' stroke='%s' stroke-width='2.1' stroke-linecap='round'/>"
                             color))
                    ('sidebar
                     (format "<rect x='4.5' y='4.5' width='19' height='13' rx='2.6' fill='none' stroke='%s' stroke-width='1.8'/><path d='M10.5 4.8V17.2M7 8.2H8.5M7 11H8.5M7 13.8H8.5' fill='none' stroke='%s' stroke-width='1.55' stroke-linecap='round'/>"
                             color color))
                    ('tabs
                     (format "<rect x='3.8' y='7.2' width='13.2' height='10.2' rx='2.2' fill='none' stroke='%s' stroke-width='1.7'/><path d='M7.4 4.5H17.2A2.2 2.2 0 0 1 19.4 6.7V13.8' fill='none' stroke='%s' stroke-width='1.7' stroke-linecap='round'/>"
                             color color))
                    ('star-empty
                     (format "<path d='M12 3.8L14.1 8.1L18.8 8.8L15.4 12.1L16.2 16.8L12 14.6L7.8 16.8L8.6 12.1L5.2 8.8L9.9 8.1Z' fill='none' stroke='%s' stroke-width='1.6' stroke-linejoin='round'/>"
                             color))
                    ('star-filled
                     (format "<path d='M12 3.8L14.1 8.1L18.8 8.8L15.4 12.1L16.2 16.8L12 14.6L7.8 16.8L8.6 12.1L5.2 8.8L9.9 8.1Z' fill='%s' stroke='%s' stroke-width='1.2' stroke-linejoin='round'/>"
                             color color))
                    ('volume-on
                     (format "<path d='M5 8.5H8.5L13 4.5V17.5L8.5 13.5H5Z' fill='%s'/><path d='M16 8A4.2 4.2 0 0 1 16 14M18.8 5.5A7.6 7.6 0 0 1 18.8 16.5' fill='none' stroke='%s' stroke-width='1.85' stroke-linecap='round'/>"
                             color color))
                    ('volume-muted
                     (format "<path d='M5 8.5H8.5L13 4.5V17.5L8.5 13.5H5Z' fill='%s' opacity='0.72'/><path d='M16.2 8.2L21.8 13.8M21.8 8.2L16.2 13.8' fill='none' stroke='%s' stroke-width='1.95' stroke-linecap='round'/>"
                             color color))
                    ('menu
                     (format "<path d='M6.5 6H21.5M6.5 11H21.5M6.5 16H21.5' fill='none' stroke='%s' stroke-width='2.0' stroke-linecap='round'/>"
                             color))
                    ('lock
                     (format "<rect x='4.2' y='8.2' width='9.6' height='7.2' rx='1.6' fill='none' stroke='%s' stroke-width='1.55'/><path d='M6.2 8.2V6.1A2.8 2.8 0 0 1 11.8 6.1V8.2' fill='none' stroke='%s' stroke-width='1.55' stroke-linecap='round'/>"
                             color color))
                    ('warn
                     (format "<path d='M9 3.4L15.6 15.2H2.4Z' fill='none' stroke='%s' stroke-width='1.6' stroke-linejoin='round'/><path d='M9 7.8V11.1M9 13.2V13.4' fill='none' stroke='%s' stroke-width='1.65' stroke-linecap='round'/>"
                             color color))
                    ('plus
                     (format "<path d='M12 4.8V15.2M6.8 10H17.2' fill='none' stroke='%s' stroke-width='2.0' stroke-linecap='round'/>"
                             color))
                    ('close
                     (format "<path d='M5.5 5.5L12.5 12.5M12.5 5.5L5.5 12.5' fill='none' stroke='%s' stroke-width='1.7' stroke-linecap='round'/>"
                             color))
                    ('pin
                     (format "<path d='M10.9 3.6L15 7.7L13 9.7L13.6 12.6L11.9 14.3L8.7 11.1L4.7 15.1L3.5 13.9L7.5 9.9L4.3 6.7L6 5L8.9 5.6Z' fill='%s'/>"
                             color))
                    ('private
                     (format "<path d='M9 2.8L14.6 5V9.6C14.6 13.1 12.2 15.6 9 16.8C5.8 15.6 3.4 13.1 3.4 9.6V5Z' fill='none' stroke='%s' stroke-width='1.6' stroke-linejoin='round'/><circle cx='9' cy='9.6' r='1.9' fill='%s'/>"
                             color color))
                    ('tab-vol-on
                     (format "<path d='M2.5 6.8H5.3L8.8 3.8V14.2L5.3 11.2H2.5Z' fill='%s'/><path d='M11.2 6.5A3.2 3.2 0 0 1 11.2 11.5M13.5 4.6A5.6 5.6 0 0 1 13.5 13.4' fill='none' stroke='%s' stroke-width='1.55' stroke-linecap='round'/>"
                             color color))
                    ('tab-vol-muted
                     (format "<path d='M2.5 6.8H5.3L8.8 3.8V14.2L5.3 11.2H2.5Z' fill='%s' opacity='0.72'/><path d='M11.2 6.8L15.2 11.2M15.2 6.8L11.2 11.2' fill='none' stroke='%s' stroke-width='1.65' stroke-linecap='round'/>"
                             color color))
                    ('download
                     (format "<path d='M9 3.6V11.6M5.8 8.8L9 12L12.2 8.8M3.8 14.8H14.2' fill='none' stroke='%s' stroke-width='1.7' stroke-linecap='round' stroke-linejoin='round'/>"
                             color))
                    ('spinner
                     (format "<circle cx='8' cy='8' r='5.4' fill='none' stroke='%s' stroke-opacity='0.26' stroke-width='1.8'/><path d='M8 2.6A5.4 5.4 0 0 1 13.4 8' fill='none' stroke='%s' stroke-width='1.9' stroke-linecap='round'/>"
                             color color))
                    ('tab-sep
                     (format "<line x1='2' y1='4' x2='2' y2='16' stroke='%s' stroke-width='1.1' stroke-linecap='round'/>"
                             color))))
                 (vb (pcase name
                       ((or 'back 'forward 'reload 'stop 'sidebar 'volume-on 'volume-muted 'menu)
                        '(28 . 22))
                       ((or 'tabs 'star-empty 'star-filled) '(24 . 22))
                       ('plus '(24 . 20))
                       ((or 'lock 'warn 'close 'pin 'private 'tab-vol-on 'tab-vol-muted 'download)
                        '(18 . 18))
                       ('spinner '(16 . 16))
                       ('tab-sep '(4 . 20))
                       (_ (cons w h))))
                 (svg (when body
                        (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>%s%s</svg>"
                                w h (car vb) (cdr vb) pill body)))
                 (img (when svg
                        (create-image svg 'svg t :ascent 'center))))
            (when img
              (puthash key img egfx-browser--svg-icon-cache))
            img)))))

(defun egfx-browser--icon-str (fallback name color &optional width height bg-pill)
  "Return FALLBACK propertized with vector SVG icon NAME when available."
  (let ((img (egfx-browser--svg-icon name color width height bg-pill)))
    (if img
        (propertize fallback 'display img)
      fallback)))

(defun egfx-browser--str-pixel-width (str &optional header-line-p)
  "Return rendered pixel width of STR on GUI frames, or column width on TTY.
When HEADER-LINE-P is non-nil, unescapes `%%' to `%' and inherits `header-line'
face metrics so alignment matches the rendered header-line pixel-for-pixel."
  (let ((s (if (and header-line-p (string-search "%%" str))
               (string-replace "%%" "%" str)
             str)))
    (if (and (display-graphic-p) (fboundp 'string-pixel-width))
        (if header-line-p
            (let ((copy (copy-sequence s)))
              (add-face-text-property 0 (length copy) 'header-line t copy)
              (string-pixel-width copy))
          (string-pixel-width s))
      (string-width s))))

(defun egfx-browser--align-right-buffer-spec (right-str &optional pad-px)
  "Return a `(space :align-to ...)' display spec right-aligning RIGHT-STR.
Optional PAD-PX adds trailing right-edge padding in pixels on GUI frames."
  (let ((pad (or pad-px 6)))
    (if (display-graphic-p)
        `(space :align-to (- right (,(+ (egfx-browser--str-pixel-width right-str) pad))))
      `(space :align-to (- right ,(+ (string-width right-str) 1))))))

;; ---------------------------------------------------------------------------
;; Theme-Derived `#rrggbb' Chrome Palette & Stable Tab Ordering
;; ---------------------------------------------------------------------------

(defun egfx-browser--parse-rgb (color)
  "Parse COLOR (`#rrggbb' hex or named color) into `(R G B)' floats in 0.0..1.0.
Parses 6-digit hex literals directly so daemon/TTY/batch frames never quantize
24-bit colors through an 8-color ANSI terminal palette."
  (when (stringp color)
    (if (string-match "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\'" color)
        (list (/ (string-to-number (match-string 1 color) 16) 255.0)
              (/ (string-to-number (match-string 2 color) 16) 255.0)
              (/ (string-to-number (match-string 3 color) 16) 255.0))
      (color-name-to-rgb color))))

(defun egfx-browser--color-blend (c1 c2 alpha)
  "Blend color C1 toward C2 by ALPHA (0.0 = C1, 1.0 = C2)."
  (let ((rgb1 (egfx-browser--parse-rgb c1))
        (rgb2 (egfx-browser--parse-rgb c2)))
    (if (and rgb1 rgb2)
        (apply #'color-rgb-to-hex
               (append (cl-mapcar (lambda (a b) (+ (* (- 1.0 alpha) a) (* alpha b)))
                                  rgb1 rgb2)
                       (list 2)))
      c1)))

(defun egfx-browser--color-hex (color fallback)
  "Convert COLOR (name or hex) into a standard `#rrggbb' hex string or FALLBACK."
  (let ((rgb (egfx-browser--parse-rgb color)))
    (if rgb
        (apply #'color-rgb-to-hex (append rgb (list 2)))
      fallback)))

(defun egfx-browser--color-luminance (color)
  "Return perceptual luminance (0.0..1.0) of COLOR, or nil if invalid."
  (let ((rgb (egfx-browser--parse-rgb color)))
    (when rgb
      (+ (* 0.299 (nth 0 rgb))
         (* 0.587 (nth 1 rgb))
         (* 0.114 (nth 2 rgb))))))

(defun egfx-browser--pick-semantic-color (raw dark-p dark-default light-default)
  "Return `#rrggbb' hex for RAW when legible for DARK-P, else theme default."
  (let ((lum (egfx-browser--color-luminance raw)))
    (if (and lum (if dark-p (>= lum 0.44) (<= lum 0.54)))
        (egfx-browser--color-hex raw (if dark-p dark-default light-default))
      (if dark-p dark-default light-default))))

(defun egfx-browser--pick-accent-color (raw dark-p dark-default light-default)
  "Return UI accent `#rrggbb' for RAW, rejecting yellow/green/teal syntax hues."
  (let* ((cand (egfx-browser--pick-semantic-color raw dark-p dark-default light-default))
         (rgb (egfx-browser--parse-rgb cand))
         (hsl (and rgb (color-rgb-to-hsl (nth 0 rgb) (nth 1 rgb) (nth 2 rgb))))
         (h (and hsl (nth 0 hsl)))
         (s (and hsl (nth 1 hsl))))
    (if (or (not hsl) (< s 0.18) (and (>= h 0.105) (<= h 0.536)))
        (if dark-p dark-default light-default)
      cand)))

(defun egfx-browser--header-metrics ()
  "Return derived pixel metrics plist for the top `header-line' toolbar.
Honors `egfx-browser-topbar-height' as a single source of truth so buttons,
pills, separators, icons, and the outer `header-line' box stay aligned."
  (let* ((spec (and (boundp 'egfx-browser-topbar-height)
                    egfx-browser-topbar-height))
         (target (unless (or (null spec) (eq spec 'auto))
                   (round (egfx-browser--resolve-dim
                           spec :axis 'y :default-dp 40.0
                           :min-dp 24.0 :max-dp 72.0))))
         (gui-p (display-graphic-p))
         (ch (if gui-p (max 14 (frame-char-height)) 16))
         (icon-h (cond
                  ((not target) 22)
                  ((>= target 46) 26)
                  ((>= target 38) 24)
                  (t 22)))
         (icon-w (+ icon-h 6))
         (star-w (+ icon-h 2))
         (sep-h (max 16 (- icon-h 2)))
         (close-sz (if (and target (>= target 42)) 16 15))
         (base-h (max ch icon-h))
         (box-v (if target
                    (max 2 (/ (max 0 (- target base-h 4)) 2))
                  4))
         (outer-v (+ box-v 2)))
    (list :box-v box-v
          :outer-v outer-v
          :icon-w icon-w
          :icon-h icon-h
          :star-w star-w
          :sep-h sep-h
          :close-sz close-sz)))

(defun egfx-browser--chrome-palette (&optional frame)
  "Return surface and foreground colors for browser chrome on FRAME.
Honors `egfx-browser-chrome-theme' (`auto', `chrome', `light', or `dark') and
returns standard `#rrggbb' hex strings so Emacs faces and vector SVG icons
render with crisp contrast across all themes."
  (let* ((frame (or (and (framep frame) (frame-live-p frame)
                         (not (frame-parent frame)) frame)
                    (let ((sf (selected-frame)))
                      (or (frame-parent sf) sf))))
         (mode (or egfx-browser-chrome-theme 'auto))
         (raw-bg (face-background 'default frame t))
         (raw-fg (face-foreground 'default frame t))
         (bg-lum (egfx-browser--color-luminance raw-bg))
         (frame-dark-p (if bg-lum
                           (< bg-lum 0.5)
                         (eq (frame-parameter frame 'background-mode) 'dark)))
         (dark-p (pcase mode
                   ('dark t)
                   ('light nil)
                   (_ frame-dark-p)))
         (fixed-chrome-p (memq mode '(chrome light dark)))
         (raw-acc (unless fixed-chrome-p
                    (or (face-foreground 'link frame t)
                        (face-foreground 'button frame t))))
         (raw-warn (unless fixed-chrome-p (face-foreground 'warning frame t)))
         (raw-ok   (unless fixed-chrome-p (face-foreground 'success frame t)))
         (raw-err  (unless fixed-chrome-p (face-foreground 'error frame t)))
         (raw-priv (unless fixed-chrome-p (face-foreground 'font-lock-constant-face frame t)))
         (key (if fixed-chrome-p
                  (list 'chrome dark-p)
                (list 'auto dark-p raw-bg raw-fg raw-acc raw-warn raw-ok raw-err raw-priv))))
    (if (and egfx-browser--chrome-palette-cache
             (equal (car egfx-browser--chrome-palette-cache) key))
        (cdr egfx-browser--chrome-palette-cache)
      (let ((pal
             (if fixed-chrome-p
                 (if dark-p
                     (list :dark t
                           :strip-bg "#202124"
                           :toolbar-bg "#202124"
                           :pill-bg "#35363a"
                           :pill-hover "#484a4f"
                           :hover-bg "#3c4043"
                           :tab-hover "#2d2f33"
                           :fg "#f1f3f4"
                           :fg-muted "#c4c7cc"
                           :fg-dim "#9aa0a6"
                           :sep "#5f6368"
                           :accent "#8ab4f8"
                           :warn "#fdd663"
                           :ok "#81c995"
                           :err "#f28b82"
                           :priv "#c58af9")
                   (list :dark nil
                         :strip-bg "#dee3ec"
                         :toolbar-bg "#dee3ec"
                         :pill-bg "#ffffff"
                         :pill-hover "#e8eef7"
                         :hover-bg "#cfd6e2"
                         :tab-hover "#d3dae6"
                         :fg "#1f1f1f"
                         :fg-muted "#3c4043"
                         :fg-dim "#5f6368"
                         :sep "#aeb6c2"
                         :accent "#1a73e8"
                         :warn "#b45309"
                         :ok "#15803d"
                         :err "#dc2626"
                         :priv "#7c3aed"))
               (let* ((bg   (egfx-browser--color-hex raw-bg (if dark-p "#1e242a" "#ffffff")))
                      (fg0  (egfx-browser--color-hex raw-fg (if dark-p "#e5e7eb" "#1f2937")))
                      (fgl  (egfx-browser--color-luminance fg0))
                      ;; Guard against pale/low-contrast theme foregrounds on chrome bars.
                      (fg   (cond
                             ((and (not dark-p) fgl (> fgl 0.34))
                              (egfx-browser--color-blend fg0 "#1f1f1f" 0.55))
                             ((and dark-p fgl (< fgl 0.72))
                              (egfx-browser--color-blend fg0 "#f1f3f4" 0.45))
                             (t fg0)))
                      (acc  (egfx-browser--pick-accent-color raw-acc dark-p "#60a5fa" "#2563eb"))
                      (warn (egfx-browser--pick-semantic-color raw-warn dark-p "#fbbf24" "#d97706"))
                      (ok   (egfx-browser--pick-semantic-color raw-ok   dark-p "#4ade80" "#15803d"))
                      (err  (egfx-browser--pick-semantic-color raw-err  dark-p "#f87171" "#dc2626"))
                      (priv (egfx-browser--pick-semantic-color raw-priv dark-p "#c084fc" "#7c3aed"))
                      (toolbar-bg (if dark-p
                                      (egfx-browser--color-blend bg "#000000" 0.34)
                                    (egfx-browser--color-blend bg "#bfcfe6" 0.42)))
                      (strip-bg   toolbar-bg)
                      (pill-bg    (if dark-p
                                      (egfx-browser--color-blend bg fg 0.20)
                                    (egfx-browser--color-blend bg "#ffffff" 0.98)))
                      (pill-hover (if dark-p
                                      (egfx-browser--color-blend pill-bg fg 0.18)
                                    (egfx-browser--color-blend pill-bg toolbar-bg 0.55)))
                      (hover-bg   (if dark-p
                                      (egfx-browser--color-blend toolbar-bg fg 0.14)
                                    (egfx-browser--color-blend toolbar-bg "#000000" 0.09)))
                      (tab-hover  (if dark-p
                                      (egfx-browser--color-blend strip-bg fg 0.10)
                                    (egfx-browser--color-blend strip-bg "#000000" 0.08)))
                      (fg-muted   (egfx-browser--color-blend fg toolbar-bg 0.22))
                      (fg-dim     (egfx-browser--color-blend fg toolbar-bg 0.46))
                      (sep        (egfx-browser--color-blend fg strip-bg 0.70)))
                 (list :dark dark-p
                       :strip-bg strip-bg
                       :toolbar-bg toolbar-bg
                       :pill-bg pill-bg
                       :pill-hover pill-hover
                       :hover-bg hover-bg
                       :tab-hover tab-hover
                       :fg fg
                       :fg-muted fg-muted
                       :fg-dim fg-dim
                       :sep sep
                       :accent acc
                       :warn warn
                       :ok ok
                       :err err
                       :priv priv)))))
        (setq egfx-browser--chrome-palette-cache (cons key pal))
        pal))))

(defun egfx-browser--theme-bg-hex (&optional frame)
  "Return normalized `#rrggbb' start/canvas background matching Emacs theme."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (not (frame-parent frame)) frame)
                (let ((sf (selected-frame)))
                  (or (frame-parent sf) sf))))
         (pal (egfx-browser--chrome-palette f))
         (dark (if pal
                   (and (plist-get pal :dark) t)
                 (eq (frame-parameter f 'background-mode) 'dark)))
         (explicit (and (boundp 'egfx-browser-chrome-theme)
                        (memq egfx-browser-chrome-theme '(dark light chrome)))))
    (if explicit
        (if dark "#1c2128" "#f6f8fa")
      (egfx-browser--color-hex
       (face-background 'default f t)
       (if dark "#16181d" "#f6f8fa")))))

(defun egfx-browser--canvas-bg-color (&optional color-scheme url frame)
  "Return normalized `#rrggbb' native WebView backdrop for COLOR-SCHEME and URL."
  (let* ((pal (egfx-browser--chrome-palette frame))
         (frame-dark (if pal
                         (and (plist-get pal :dark) t)
                       (eq (frame-parameter frame 'background-mode) 'dark)))
         (theme-bg (egfx-browser--theme-bg-hex frame))
         (want-dark (member color-scheme '(dark "dark")))
         (want-light (member color-scheme '(light "light")))
         (start-p (and (stringp url)
                       (fboundp 'egfx-browser--start-page-url-p)
                       (egfx-browser--start-page-url-p url))))
    (cond
     (start-p theme-bg)
     ((and want-light frame-dark) "#ffffff")
     ((and want-dark (not frame-dark)) "#1c2128")
     ((or want-dark want-light) theme-bg)
     (t theme-bg))))

(defun egfx-browser--contrast-fg (bg-hex)
  "Return legible foreground (`#ffffff' or `#111827') over filled pill BG-HEX."
  (let ((lum (egfx-browser--color-luminance bg-hex)))
    (if (and lum (>= lum 0.56)) "#111827" "#ffffff")))

(defun egfx-browser--button-pill-colors (pal kind)
  "Return `(:bg BG :fg FG :hover-bg HBG :hover-fg HFG)' for KIND button in PAL.
KIND is `primary' (accent action pill) or `secondary' (neutral action pill)
rendered over `:toolbar-bg'.  Guarantees a distinct hover highlight shift
without underlining, including on high-luminance pastel accents."
  (let* ((bg (or (plist-get pal :toolbar-bg) "#202124"))
         (fg (or (plist-get pal :fg) "#f1f3f4"))
         (fgm (or (plist-get pal :fg-muted) fg))
         (dark-p (if (plist-member pal :dark)
                     (plist-get pal :dark)
                   (< (or (egfx-browser--color-luminance bg) 0.2) 0.5))))
    (pcase kind
      ('primary
       (let* ((acc (or (plist-get pal :accent) (if dark-p "#60a5fa" "#2563eb")))
              (acc-lum (or (egfx-browser--color-luminance acc) 0.45))
              ;; Pastel accents with luminance > 0.80 (e.g. `#fff59d') have
              ;; almost no headroom toward `#ffffff'; tone resting fill gently
              ;; toward card surface so hovering lifts brightly with full glow.
              (rest-bg (if (and dark-p (> acc-lum 0.80))
                           (egfx-browser--color-blend acc bg 0.18)
                         acc))
              (hov-bg  (egfx-browser--color-blend
                        acc "#ffffff" (if dark-p 0.26 0.22))))
         (list :bg rest-bg
               :fg (egfx-browser--contrast-fg rest-bg)
               :hover-bg hov-bg
               :hover-fg (egfx-browser--contrast-fg hov-bg))))
      (_
       (let* ((rest-bg (egfx-browser--color-blend bg fg (if dark-p 0.13 0.08)))
              (hov-bg  (egfx-browser--color-blend bg fg (if dark-p 0.26 0.18))))
         (list :bg rest-bg
               :fg fgm
               :hover-bg hov-bg
               :hover-fg fg))))))

(defun egfx-browser--apply-chrome-faces (&optional buffer)
  "Apply theme-derived single-row `header-line' face remapping to BUFFER."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (let* ((pal (egfx-browser--chrome-palette))
                 (m   (egfx-browser--header-metrics))
                 (tbg (plist-get pal :toolbar-bg))
                 (fg  (plist-get pal :fg))
                 (ov  (plist-get m :outer-v)))
            (setq-local face-remapping-alist
                        `((header-line
                           (:background ,tbg :foreground ,fg
                                        :box (:line-width (0 . ,ov) :color ,tbg)
                                        :underline nil :overline nil))))))))))

(defun egfx-browser--tab-register (buffer &optional parent-buf)
  "Register BUFFER in `egfx-browser--tab-order', adjacent to optional PARENT-BUF."
  (when (and (buffer-live-p buffer)
             (not (memq buffer egfx-browser--tab-order)))
    (if (and (bufferp parent-buf)
             (buffer-live-p parent-buf)
             (not (eq buffer parent-buf))
             (memq parent-buf egfx-browser--tab-order))
        (let* ((ptid (egfx-browser--ensure-tab-id parent-buf))
               (pgrp (or (buffer-local-value 'egfx-browser--group-id parent-buf) ""))
               (pgrp-obj (and (not (string-empty-p pgrp))
                              (egfx-browser--group-get pgrp)))
               (ppin (buffer-local-value 'egfx-browser--pinned parent-buf)))
          (with-current-buffer buffer
            (setq egfx-browser--parent-tab-id ptid)
            (when (and (not ppin)
                       (not egfx-browser--pinned)
                       pgrp-obj
                       (or egfx-browser-auto-stack
                           (not (plist-get pgrp-obj :auto-created))))
              (setq egfx-browser--group-id pgrp)))
          (if ppin
              ;; Child of a Pinned Dock tile opens right after the pinned partition.
              (let ((pinned nil)
                    (rest nil))
                (dolist (b egfx-browser--tab-order)
                  (if (buffer-local-value 'egfx-browser--pinned b)
                      (push b pinned)
                    (push b rest)))
                (setq egfx-browser--tab-order
                      (append (nreverse pinned) (list buffer) (nreverse rest))))
            ;; Insert right after PARENT-BUF and its contiguous existing children.
            (let* ((idx (or (cl-position parent-buf egfx-browser--tab-order) 0))
                   (ins (1+ idx))
                   (len (length egfx-browser--tab-order)))
              (while (and (< ins len)
                          (equal (buffer-local-value 'egfx-browser--parent-tab-id
                                                     (nth ins egfx-browser--tab-order))
                                 ptid))
                (setq ins (1+ ins)))
              (setq egfx-browser--tab-order
                    (append (cl-subseq egfx-browser--tab-order 0 ins)
                            (list buffer)
                            (cl-subseq egfx-browser--tab-order ins))))))
      (setq egfx-browser--tab-order (append egfx-browser--tab-order (list buffer))))))

(defun egfx-browser--tab-unregister (buffer)
  "Remove BUFFER from `egfx-browser--tab-order' and prune empty auto-groups."
  (setq egfx-browser--tab-order (delq buffer egfx-browser--tab-order))
  (egfx-browser--butler-prune-empty-groups buffer))

(defun egfx-browser--earlier-tabs ()
  "Return ordered list of live buffers folded into the `Earlier' drawer."
  (let ((live (and (fboundp 'egfx-browser--all-buffers)
                   (egfx-browser--all-buffers))))
    (cl-remove-if-not
     (lambda (b)
       (and (memq b live)
            (not (buffer-local-value 'egfx-browser--pinned b))
            (buffer-local-value 'egfx-browser--archived-earlier b)))
     egfx-browser--tab-order)))

(defun egfx-browser--ordered-tabs (&optional include-earlier)
  "Return live `egfx-browser-mode' buffers in stable visual tab order.
Pinned tabs appear first, followed by active workspace tabs (with grouped
members clustered contiguously).  When INCLUDE-EARLIER is non-nil, appends
tabs folded into the `Earlier' auto-archive drawer at the end."
  (let* ((all-live (if (fboundp 'egfx-browser--all-buffers)
                       (egfx-browser--all-buffers t)
                     nil))
         (live (if (fboundp 'egfx-browser--all-buffers)
                   (egfx-browser--all-buffers)
                 nil)))
    ;; Prune against ALL warm Spaces so switching Spaces preserves visual tab order!
    (setq egfx-browser--tab-order
          (cl-remove-if-not (lambda (b) (memq b all-live)) egfx-browser--tab-order))
    (dolist (b all-live)
      (unless (memq b egfx-browser--tab-order)
        (setq egfx-browser--tab-order (append egfx-browser--tab-order (list b)))))
    (let ((pinned nil)
          (regular nil)
          (earlier nil))
      (dolist (b egfx-browser--tab-order)
        (when (memq b live)
          (cond
           ((buffer-local-value 'egfx-browser--pinned b)
            (push b pinned))
           ((buffer-local-value 'egfx-browser--archived-earlier b)
            (push b earlier))
           (t
            (push b regular)))))
      (setq pinned (nreverse pinned)
            regular (nreverse regular)
            earlier (nreverse earlier))
      ;; Keep members of the same `tab_group' contiguous at their first appearance.
      (let ((seen (make-hash-table :test #'eq))
            (by-grp (make-hash-table :test #'equal))
            (clustered nil))
        (dolist (b regular)
          (let ((gid (or (buffer-local-value 'egfx-browser--group-id b) "")))
            (unless (string-empty-p gid)
              (puthash gid (append (gethash gid by-grp) (list b)) by-grp))))
        (dolist (b regular)
          (unless (gethash b seen)
            (let ((gid (or (buffer-local-value 'egfx-browser--group-id b) "")))
              (if (and (not (string-empty-p gid))
                       (egfx-browser--group-get gid))
                  (dolist (gb (gethash gid by-grp))
                    (unless (gethash gb seen)
                      (puthash gb t seen)
                      (push gb clustered)))
                (puthash b t seen)
                (push b clustered)))))
        (nconc pinned (nreverse clustered) (when include-earlier earlier))))))

(defun egfx-browser--tab-reorder (source-buf target-buf &optional after-p join-expanded-p)
  "Move SOURCE-BUF relative to TARGET-BUF inside `egfx-browser--tab-order'.
Keeps pinned tabs partitioned before unpinned tabs, preserves warm background
Spaces, and handles group boundaries smoothly:
- When JOIN-EXPANDED-P is non-nil and TARGET-BUF belongs to an expanded group,
  SOURCE-BUF smoothly joins that group at TARGET-BUF (Chrome/Arc style).
- Crossing a collapsed group (or when JOIN-EXPANDED-P is nil) anchors past the
  full group block so clustering never traps SOURCE-BUF.
- Dragging one member out of a multi-tab group past an ungrouped tab detaches
  it cleanly.
When AFTER-P is non-nil, inserts SOURCE-BUF immediately after TARGET-BUF (else
before).  Returns non-nil when order or group membership changed."
  (let* ((tabs (egfx-browser--ordered-tabs)))
    (when (and (bufferp source-buf) (buffer-live-p source-buf)
               (bufferp target-buf) (buffer-live-p target-buf)
               (not (eq source-buf target-buf))
               (memq source-buf tabs)
               (memq target-buf tabs))
      (let* ((src-pin (and (buffer-local-value 'egfx-browser--pinned source-buf) t))
             (tgt-pin (and (buffer-local-value 'egfx-browser--pinned target-buf) t))
             (group (cl-remove-if-not
                     (lambda (b)
                       (eq (and (buffer-local-value 'egfx-browser--pinned b) t) src-pin))
                     tabs))
             (other (cl-remove-if
                     (lambda (b)
                       (eq (and (buffer-local-value 'egfx-browser--pinned b) t) src-pin))
                     tabs))
             (other-spaces (cl-remove-if (lambda (b) (memq b tabs))
                                         egfx-browser--tab-order)))
        (when (> (length group) 1)
          (let* ((src-gid (or (buffer-local-value 'egfx-browser--group-id source-buf) ""))
                 (tgt-gid (or (buffer-local-value 'egfx-browser--group-id target-buf) ""))
                 (src-has-grp (and (not src-pin)
                                   (not (string-empty-p src-gid))
                                   (egfx-browser--group-get src-gid)))
                 (tgt-has-grp (and (not src-pin)
                                   (not (string-empty-p tgt-gid))
                                   (egfx-browser--group-get tgt-gid)))
                 (tgt-expanded (and tgt-has-grp (not (plist-get tgt-has-grp :collapsed))))
                 (src-grp-cnt (if src-has-grp
                                  (cl-count-if
                                   (lambda (b)
                                     (equal (buffer-local-value 'egfx-browser--group-id b) src-gid))
                                   group)
                                0))
                 (grp-changed nil)
                 ;; 1. Dragging into an expanded group joins it seamlessly (Chrome/Arc).
                 (_ (cond
                     ((and join-expanded-p tgt-expanded (not (equal src-gid tgt-gid))
                           (or (not src-has-grp) (> src-grp-cnt 1)))
                      (with-current-buffer source-buf
                        (setq egfx-browser--group-id tgt-gid))
                      (setq src-gid tgt-gid
                            src-has-grp tgt-has-grp
                            grp-changed t))
                     ;; 2. Dragging one member out of a multi-tab group past an
                     ;;    outside tab detaches it cleanly.
                     ((and src-has-grp (> src-grp-cnt 1)
                           (not (equal src-gid tgt-gid)))
                      (with-current-buffer source-buf
                        (setq egfx-browser--group-id ""))
                      (setq src-gid ""
                            src-has-grp nil
                            grp-changed t))))
                 (without (delq source-buf (copy-sequence group)))
                 ;; Crossing a collapsed or unjoined target group anchors to its
                 ;; leading/trailing edge so clustering never traps SOURCE-BUF.
                 (anchor-buf
                  (if (and tgt-has-grp (not (equal src-gid tgt-gid)))
                      (let ((members (cl-remove-if-not
                                      (lambda (b)
                                        (equal (buffer-local-value 'egfx-browser--group-id b) tgt-gid))
                                      without)))
                        (if after-p
                            (or (car (last members)) target-buf)
                          (or (car members) target-buf)))
                    target-buf))
                 (new-group
                  (cond
                   ((not (eq src-pin tgt-pin))
                    (if src-pin
                        (append without (list source-buf))
                      (cons source-buf without)))
                   (t
                    (let* ((pos (or (cl-position anchor-buf without) 0))
                           (ins (if after-p (1+ pos) pos)))
                      (append (cl-subseq without 0 ins)
                              (list source-buf)
                              (cl-subseq without ins)))))))
            (when (or grp-changed (not (equal new-group group)))
              (setq egfx-browser--tab-order
                    (append (if src-pin
                                (append new-group other)
                              (append other new-group))
                            other-spaces))
              (when grp-changed
                (egfx-browser--butler-prune-empty-groups))
              (egfx-browser--session-mark-dirty)
              (egfx-browser--refresh-all-chrome)
              t)))))))

(defun egfx-browser--tab-move-by (delta)
  "Move the active browser tab by DELTA (-1 left/up, +1 right/down)."
  (let* ((buf (egfx-browser--active-browser-buffer))
         (tabs (egfx-browser--ordered-tabs)))
    (when (and buf (memq buf tabs))
      (let* ((src-pin (and (buffer-local-value 'egfx-browser--pinned buf) t))
             (group (cl-remove-if-not
                     (lambda (b)
                       (eq (and (buffer-local-value 'egfx-browser--pinned b) t) src-pin))
                     tabs))
             (idx (cl-position buf group))
             (n (length group)))
        (when (and idx (> n 1))
          (let ((new-idx (+ idx delta)))
            (when (and (>= new-idx 0) (< new-idx n))
              (egfx-browser--tab-reorder buf (nth new-idx group) (> delta 0)))))))))

(defun egfx-browser-tab-move-left ()
  "Move the current `egfx-browser' tab one slot to the left."
  (interactive)
  (egfx-browser--tab-move-by -1))

(defun egfx-browser-tab-move-right ()
  "Move the current `egfx-browser' tab one slot to the right."
  (interactive)
  (egfx-browser--tab-move-by 1))

(defun egfx-browser--header-tab-spans (win)
  "Return list of `(BUF X1 X2)' pixel spans for visible header-line tabs in WIN."
  (when (and (window-live-p win) (display-graphic-p))
    (let* ((buf (window-buffer win))
           (hl (with-current-buffer buf
                 (when header-line-format
                   (with-selected-window win
                     (format-mode-line header-line-format)))))
           (edges (window-pixel-edges win))
           (x-base (nth 0 edges))
           (spans nil))
      (when (stringp hl)
        (let ((len (length hl))
              (pos 0)
              (cur-x x-base))
          (while (< pos len)
            (let* ((tb (get-text-property pos 'egfx-browser-tab-buffer hl))
                   (next (or (next-single-property-change pos 'egfx-browser-tab-buffer hl) len))
                   (seg (substring hl pos next))
                   (seg-w (egfx-browser--str-pixel-width seg t)))
              (when (and (bufferp tb) (buffer-live-p tb) (> seg-w 0))
                (let ((prev (car spans)))
                  (if (and prev (eq (car prev) tb))
                      (setcdr (cdr prev) (+ cur-x seg-w))
                    (push (list tb cur-x (+ cur-x seg-w)) spans))))
              (setq cur-x (+ cur-x seg-w)
                    pos next)))))
      (nreverse spans))))

(defun egfx-browser--header-tab-mouse-down (buf event click-fn)
  "Handle `down-mouse-1' on header-line tab BUF: live drag-reorder or click.
When pointer movement stays below 6 px, invokes CLICK-FN with EVENT.
Never calls `select-window' while a minibuffer is active, and ignores
transient `help-echo' or focus events while button 1 remains held."
  (let* ((start-pos (event-start event))
         (win (and (consp start-pos) (posn-window start-pos)))
         (mp0 (mouse-pixel-position))
         (start-x (or (and (consp (cdr mp0)) (car (cdr mp0)))
                      (and (consp start-pos) (car-safe (posn-x-y start-pos)))
                      0))
         (spans (egfx-browser--header-tab-spans win))
         (dragging nil)
         (released nil)
         (done nil))
    (track-mouse
      (while (not done)
        (let ((ev (read-event)))
          (cond
           ((mouse-movement-p ev)
            (let* ((mp (mouse-pixel-position))
                   (cur-x (and (consp (cdr mp)) (car (cdr mp)))))
              (when (numberp cur-x)
                (when (and (not dragging) (>= (abs (- cur-x start-x)) 6))
                  (setq dragging t))
                (when (and dragging spans)
                  (let* ((tabs (egfx-browser--ordered-tabs))
                         (src-idx (cl-position buf tabs))
                         (hit nil)
                         (after-p nil))
                    (cond
                     ((< cur-x (nth 1 (car spans)))
                      (setq hit (car (car spans))
                            after-p nil))
                     ((> cur-x (nth 2 (car (last spans))))
                      (setq hit (car (car (last spans)))
                            after-p t))
                     (t
                      (dolist (sp spans)
                        (when (and (>= cur-x (nth 1 sp)) (<= cur-x (nth 2 sp)))
                          (setq hit (car sp))
                          (let ((tgt-idx (cl-position hit tabs))
                                (mid (/ (+ (nth 1 sp) (nth 2 sp)) 2)))
                            (setq after-p
                                  (cond
                                   ((and src-idx tgt-idx (< src-idx tgt-idx))
                                    (>= cur-x mid))
                                   ((and src-idx tgt-idx (> src-idx tgt-idx))
                                    (> cur-x (nth 2 sp)))
                                   (t (> cur-x mid)))))))))
                    (when (and hit (not (eq hit buf))
                               (egfx-browser--tab-reorder buf hit after-p))
                      (force-mode-line-update t)
                      (unless noninteractive (redisplay t))
                      (setq spans (egfx-browser--header-tab-spans win))))))))
           ((memq (car-safe ev)
                  '(help-echo switch-frame focus-in focus-out select-window drag-n-drop))
            nil)
           ((and (eq (event-basic-type ev) 'mouse-1)
                 (not (memq 'down (event-modifiers ev))))
            (setq done t
                  released t))
           (t
            (setq done t))))))
    (cond
     (dragging
      (when (buffer-live-p buf)
        (egfx-browser--run-outside-minibuffer
         win
         (lambda ()
           (when (window-live-p win)
             (select-window win))
           (when (buffer-live-p buf)
             (unless (and (window-live-p win) (eq (window-buffer win) buf))
               (egfx-browser--switch-browser-window-to buf))
             (egfx-browser--refresh-all-chrome))))))
     ((and released (functionp click-fn))
      (funcall click-fn event)))))

(defun egfx-browser--sidebar-tab-mouse-down (buf event)
  "Handle `down-mouse-1' on `*Browser Tabs*' row for BUF: drag-reorder or switch."
  (let* ((start-pos (event-start event))
         (win (and (consp start-pos) (posn-window start-pos)))
         (mp0 (mouse-pixel-position))
         (start-y (or (and (consp (cdr mp0)) (cdr (cdr mp0))) 0))
         (dragging nil)
         (released nil)
         (done nil))
    (track-mouse
      (while (not done)
        (let ((ev (read-event)))
          (cond
           ((mouse-movement-p ev)
            (let* ((mp (mouse-pixel-position))
                   (cur-y (and (consp (cdr mp)) (cdr (cdr mp))))
                   (pos (event-start ev))
                   (ew (and (consp pos) (posn-window pos)))
                   (pt (and (consp pos) (posn-point pos))))
              (when (and (numberp cur-y) (not dragging) (>= (abs (- cur-y start-y)) 6))
                (setq dragging t))
              (when (and dragging (eq ew win) (integerp pt) (window-live-p win))
                (let* ((tbuf (with-current-buffer (window-buffer win)
                               (save-excursion
                                 (goto-char (min (max pt (point-min)) (point-max)))
                                 (egfx-browser--tabs-buffer-at-point))))
                       (tabs (egfx-browser--ordered-tabs))
                       (si (cl-position buf tabs))
                       (ti (and tbuf (cl-position tbuf tabs))))
                  (when (and tbuf (not (eq tbuf buf)) si ti)
                    (when (egfx-browser--tab-reorder buf tbuf (< si ti))
                      (unless noninteractive (redisplay t))))))))
           ((memq (car-safe ev)
                  '(help-echo switch-frame focus-in focus-out select-window drag-n-drop))
            nil)
           ((and (eq (event-basic-type ev) 'mouse-1)
                 (not (memq 'down (event-modifiers ev))))
            (setq done t
                  released t))
           (t
            (setq done t))))))
    (when (and (or dragging released) (buffer-live-p buf))
      (egfx-browser--run-outside-minibuffer
       win
       (lambda ()
         (when (buffer-live-p buf)
           (egfx-browser--switch-browser-window-to buf)))))))

(defun egfx-browser--sidebar-window ()
  "Return the live window displaying `*Browser Tabs*' on the selected frame."
  (let ((buf (get-buffer egfx-browser--tabs-buffer-name)))
    (when (buffer-live-p buf)
      (get-buffer-window buf (selected-frame)))))

(defun egfx-browser--sidebar-open-p ()
  "Return non-nil when the vertical tabs sidebar is open."
  (or (and (fboundp 'egfx-browser--shell-sidebar-open-p)
           (egfx-browser--shell-sidebar-open-p))
      (window-live-p (egfx-browser--sidebar-window))))

(defun egfx-browser--target-browser-window ()
  "Return the best live non-sidebar window for displaying browser tabs."
  (let* ((sb-win (egfx-browser--sidebar-window))
         (sel (selected-window))
         (last egfx-browser--last-browser-window)
         (last-valid (and (window-live-p last)
                          (eq (window-frame last) (selected-frame))
                          (not (eq last sb-win))))
         (sel-browser-p (and (window-live-p sel)
                             (not (eq sel sb-win))
                             (with-current-buffer (window-buffer sel)
                               (derived-mode-p 'egfx-browser-mode))))
         (host (and sel-browser-p
                    (buffer-local-value 'egfx-browser--host-window
                                        (window-buffer sel))))
         (host-same-buf-p (and (window-live-p host)
                               (not (eq host sel))
                               (not (eq host sb-win))
                               (eq (window-frame host) (selected-frame))
                               (eq (window-buffer host) (window-buffer sel)))))
    (cond
     ;; If the user split a browser window (`C-x 3'/`C-x 2') and moved focus to
     ;; the duplicate clone showing the exact same buffer, keep LAST/HOST as the
     ;; browser host window so browser chrome/navigation never ping-pongs.
     ((and last-valid sel-browser-p
           (not (eq sel last))
           (eq (window-buffer last) (window-buffer sel)))
      last)
     (host-same-buf-p host)
     (sel-browser-p sel)
     (last-valid last)
     (t
      (or (cl-find-if
           (lambda (w)
             (and (not (eq w sb-win))
                  (with-current-buffer (window-buffer w)
                    (derived-mode-p 'egfx-browser-mode))))
           (window-list (selected-frame) 'no-minibuf))
          (cl-find-if
           (lambda (w) (and (not (eq w sb-win)) (not (window-parameter w 'window-side))))
           (window-list (selected-frame) 'no-minibuf))
          (selected-window))))))

(defun egfx-browser--switch-browser-window-to (target)
  "Switch the active browser window to buffer TARGET safely."
  (when (buffer-live-p target)
    (with-current-buffer target
      (when egfx-browser--archived-earlier
        (setq egfx-browser--archived-earlier nil)
        (egfx-browser--session-mark-dirty))
      (setq egfx-browser--last-active (float-time)))
    (let* ((win (egfx-browser--target-browser-window))
           (prev-buf (and (window-live-p win) (window-buffer win))))
      (when (window-live-p win)
        (select-window win))
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
        (egfx-browser-focus-emacs))
      (egfx-with-sync-inhibited
        (let ((need-lazy-mount
               (with-current-buffer target
                 (and egfx-browser--pending-load
                      (equal (or egfx-browser--host-mode "embedded") "embedded")
                      (null egfx-browser--canvas)))))
          (when (and (not need-lazy-mount)
                     (fboundp 'egfx-browser--transition-cover-on-switch))
            (egfx-browser--transition-cover-on-switch win target))
          (let ((egfx-browser--outgoing-window-buffer prev-buf))
            (switch-to-buffer target))
          (setq egfx-browser--last-browser-window (selected-window))
          (with-current-buffer target
            (setq egfx-browser--host-window (selected-window)
                  egfx-browser--manual-suspend-visible nil)
            (when (and need-lazy-mount
                       (null egfx-browser--canvas)
                       (fboundp 'egfx-browser--mount-in-window))
              (let ((egfx-browser--outgoing-window-buffer prev-buf))
                (egfx-browser--mount-in-window target (selected-window))))))
        (egfx-browser--refresh-all-chrome)
        (when (and (fboundp 'egfx-browser--shell-active-p)
                   (egfx-browser--shell-active-p (selected-window))
                   (fboundp 'egfx-browser--shell-sync))
          (egfx-browser--shell-sync t)))
      (when (fboundp 'egfx-browser--flush-deferred-close-canvases)
        (egfx-browser--flush-deferred-close-canvases))
      target)))

(defun egfx-browser--find-tab-by-id (tab-id)
  "Return live `egfx-browser-mode' buffer with durable TAB-ID, or nil."
  (when (and (stringp tab-id) (not (string-empty-p tab-id))
             (fboundp 'egfx-browser--all-buffers))
    (cl-find-if (lambda (b)
                  (and (buffer-live-p b)
                       (equal (buffer-local-value 'egfx-browser--tab-id b) tab-id)))
                (egfx-browser--all-buffers))))

(defun egfx-browser--active-browser-buffer ()
  "Return the currently active `egfx-browser-mode' buffer in this Space."
  (let ((win (egfx-browser--target-browser-window))
        (sid (egfx-browser--active-session)))
    (cond
     ((and (window-live-p win)
           (with-current-buffer (window-buffer win)
             (derived-mode-p 'egfx-browser-mode))
           (or (not (fboundp 'egfx-browser--buffer-in-space-p))
               (egfx-browser--buffer-in-space-p (window-buffer win) sid)))
      (window-buffer win))
     ((and (derived-mode-p 'egfx-browser-mode)
           (or (not (fboundp 'egfx-browser--buffer-in-space-p))
               (egfx-browser--buffer-in-space-p (current-buffer) sid)))
      (current-buffer))
     (t (or (car (egfx-browser--ordered-tabs))
            (car (egfx-browser--ordered-tabs t)))))))

(defun egfx-browser--close-buffer (buf)
  "Close browser buffer BUF, returning to its parent or adjacent tab."
  (when (buffer-live-p buf)
    (let* ((primary-win (and (fboundp 'egfx-browser--primary-browser-window)
                             (egfx-browser--primary-browser-window)))
           (split-sec egfx-browser--split-secondary-buffer)
           (was-split-sec (eq buf split-sec))
           (was-split-pri (and (buffer-live-p split-sec)
                               (not was-split-sec)
                               (window-live-p primary-win)
                               (eq (window-buffer primary-win) buf)))
           (closing-priv (buffer-local-value 'egfx-browser--private buf))
           (closing-url (or (buffer-local-value 'egfx-browser--url buf) ""))
           (closing-ptid (or (buffer-local-value 'egfx-browser--parent-tab-id buf) ""))
           (closing-ephemeral-page
            (or (string-empty-p closing-url)
                (string= closing-url "about:blank")
                (and (fboundp 'egfx-browser--start-page-url-p)
                     (egfx-browser--start-page-url-p closing-url))))
           (tabs (egfx-browser--ordered-tabs))
           (idx (cl-position buf tabs))
           (rest (delq buf (copy-sequence tabs)))
           (adj (when rest
                  (nth (min (or idx 0) (1- (length rest))) rest)))
           (parent-buf (and (not (string-empty-p closing-ptid))
                            (egfx-browser--find-tab-by-id closing-ptid)))
           ;; Promote Split-View secondary when closing primary; otherwise return
           ;; to parent tab (or sibling child) before falling back to adjacent.
           (next (cond
                  (was-split-pri split-sec)
                  ((and adj
                        (not (string-empty-p closing-ptid))
                        (equal (buffer-local-value 'egfx-browser--parent-tab-id adj)
                               closing-ptid))
                   adj)
                  ((and (buffer-live-p parent-buf)
                        (memq parent-buf rest))
                   parent-buf)
                  (adj adj)
                  (t (car (egfx-browser--earlier-tabs)))))
           (buf-wins (get-buffer-window-list buf nil t))
           (host-win (or (and (memq primary-win buf-wins) primary-win)
                         (car buf-wins)))
           (last-all-p (null (delq buf (copy-sequence (egfx-browser--all-buffers t)))))
           (leaving-primary-p (and (null next) buf-wins))
           (dying-shell-pair nil))
      ;; Destroy background `:z-index -10' spare while BUF (`:z-index 0') still
      ;; occludes 100% of the viewport so closing the last tab never flashes it.
      (when (and (or last-all-p leaving-primary-p)
                 (fboundp 'egfx-browser--spare-discard))
        (egfx-browser--spare-discard))
      ;; Preserve active transition cover if closing a background tab that was
      ;; serving as `:cover' for another tab.
      (when (and (bound-and-true-p egfx-browser--transition-cover)
                 (eq buf (plist-get egfx-browser--transition-cover :cover))
                 (fboundp 'egfx-browser--transition-cover-detach-to-owned))
        (egfx-browser--transition-cover-detach-to-owned))
      (egfx-with-sync-inhibited
        (when (fboundp 'egfx-browser--shell-hide-hover-preview)
          (egfx-browser--shell-hide-hover-preview))
        (let* ((stolen-ocv
                (and (window-live-p host-win)
                     (fboundp 'egfx-browser--transition-cover-steal-owned-for)
                     (egfx-browser--transition-cover-steal-owned-for
                      host-win buf)))
               (dying-cv (egfx-browser--canvas-of buf))
               (buf-rendered-p
                (and dying-cv
                     (not (buffer-local-value
                           'egfx-browser--first-paint-pending buf))))
               (next-cold-p
                (and (window-live-p host-win)
                     (not was-split-pri)
                     (not was-split-sec)
                     next (buffer-live-p next)
                     (with-current-buffer next
                       (or (null (egfx-browser--canvas-of next))
                           egfx-browser--first-paint-pending))))
               (cover-cv (and next-cold-p
                              (or stolen-ocv (and buf-rendered-p dying-cv)))))
          (when (fboundp 'egfx-browser--split-on-buffer-closed)
            (ignore-errors (egfx-browser--split-on-buffer-closed buf)))
          ;; Detach outgoing canvas BEFORE `kill-buffer' so `DestroyWindow' /
          ;; WebKit teardown runs invisibly AFTER `next' is composited on screen.
          (with-current-buffer buf
            (when (and egfx-browser--web-focused dying-cv)
              (egfx-browser--release-focus-native dying-cv)
              (setq egfx-browser--web-focused nil))
            (setq egfx-browser--canvas nil))
          (when (and stolen-ocv (not (eq stolen-ocv cover-cv)))
            (egfx-browser--retire-canvas-for-close stolen-ocv))
          (when (and dying-cv (not (eq dying-cv cover-cv)))
            (egfx-browser--retire-canvas-for-close dying-cv))
          (when (and last-all-p
                     (fboundp 'egfx-browser--shell-detach-for-idle-teardown))
            (setq dying-shell-pair
                  (egfx-browser--shell-detach-for-idle-teardown)))
          (when (and next (buffer-live-p next))
            (with-current-buffer next
              (when egfx-browser--archived-earlier
                (setq egfx-browser--archived-earlier nil))
              (setq egfx-browser--last-active (float-time)))
            (dolist (w (get-buffer-window-list buf nil t))
              (when (window-live-p w)
                (set-window-buffer w next)))
            (when (window-live-p host-win)
              (with-current-buffer next
                (setq egfx-browser--host-window host-win
                      egfx-browser--manual-suspend-visible nil)
                (when (and egfx-browser--pending-load
                           (equal (or egfx-browser--host-mode "embedded")
                                  "embedded")
                           (null egfx-browser--canvas)
                           (fboundp 'egfx-browser--mount-in-window))
                  (let ((egfx-browser--outgoing-window-buffer nil))
                    (egfx-browser--mount-in-window next host-win))))
              (if (and cover-cv
                       (fboundp 'egfx-browser--transition-cover-begin-owned))
                  (egfx-browser--transition-cover-begin-owned
                   cover-cv next host-win)
                (when (fboundp 'egfx-browser--transition-cover-on-switch)
                  (egfx-browser--transition-cover-on-switch host-win next)))))
          (kill-buffer buf)
          (when (timerp egfx-browser--kill-refresh-timer)
            (cancel-timer egfx-browser--kill-refresh-timer)
            (setq egfx-browser--kill-refresh-timer nil))
          (egfx-browser--tabs-update-auto-suspend-timer)
          (egfx-browser--butler-prune-empty-groups)
          (when (and next (buffer-live-p next)
                     (eq (window-buffer (selected-window)) next))
            (set-buffer next))
          (egfx-browser--refresh-all-chrome)
          (egfx-browser--tabs-refresh-buffer)
          (when (and (not last-all-p)
                     (fboundp 'egfx-browser--shell-sync))
            (egfx-browser--shell-sync t))))
      (when (fboundp 'egfx-browser--flush-deferred-close-canvases)
        (egfx-browser--flush-deferred-close-canvases))
      (when (and dying-shell-pair
                 (fboundp 'egfx-browser--shell-finish-idle-teardown))
        (egfx-browser--shell-finish-idle-teardown dying-shell-pair))
      (when (and (null (egfx-browser--ordered-tabs t))
                 (not closing-priv)
                 (not closing-ephemeral-page)
                 (egfx-browser--continuous-autosave-active-p)
                 (not (bound-and-true-p egfx-browser--exiting-emacs))
                 (not egfx-browser--switching-session)
                 (not egfx-browser--client-reconciling))
        (egfx-browser--session-flush-now nil t)))))

(defun egfx-browser--tab-display-title (st)
  "Return a clean human-readable title for tab snapshot plist ST."
  (let* ((ttl (string-trim (or (plist-get st :title) "")))
         (base (if (not (string-empty-p ttl))
                   ttl
                 (egfx-browser--short-host (plist-get st :url))))
         (hmode (or (plist-get st :host-mode) "embedded"))
         (nhuman (plist-get st :need-human)))
    (cond
     (nhuman (concat "[!] " base))
     ((equal hmode "floating") (concat "[EXT] " base))
     ((equal hmode "headless") (concat "[BG] " base))
     (t base))))

(defun egfx-browser--px-space (px bg box-v)
  "Return a pixel-width space propertized with BG and vertical box padding BOX-V."
  (let ((face `(:background ,bg :box (:line-width (0 . ,box-v) :color ,bg))))
    (if (display-graphic-p)
        (propertize " " 'face face 'display `(space :width (,px)))
      (propertize " " 'face face))))

(defun egfx-browser--tab-status-icon (st pal bg box-v &optional compact-p)
  "Build compact status & favicon pair `(VISUAL-COLS . STRING)' for snapshot ST.
When COMPACT-P is non-nil, respects `egfx-browser-pinned-tab-style' and keeps
the favicon slot fixed-width so loading state never shifts tabs."
  (let* ((pinned (plist-get st :pinned))
         (priv (plist-get st :private))
         (prof (plist-get st :profile))
         (loading (plist-get st :loading))
         (show-prog (if (boundp 'egfx-browser-show-load-progress)
                        egfx-browser-show-load-progress
                      'icon))
         (muted (plist-get st :muted))
         (audio (plist-get st :playing-audio))
         (host (egfx-browser--short-host (plist-get st :url)))
         (svg-p (egfx-browser--svg-available-p))
         (icon-only-pin (and compact-p pinned (eq egfx-browser-pinned-tab-style 'icon-only)))
         (gap (egfx-browser--px-space 4 bg box-v))
         (cols 0)
         (parts nil))
    ;; Fixed-width 16x16 slot: spinner (while loading & enabled) OR favicon/badge
    (cond
     ((and loading show-prog svg-p)
      (setq cols (+ cols 2))
      (push (concat
             (propertize
              (egfx-browser--icon-str "…" 'spinner (plist-get pal :accent) 16 16)
              'face `(:background ,bg :foreground ,(plist-get pal :accent)
                                  :box (:line-width (0 . ,box-v) :color ,bg)))
             (unless icon-only-pin gap))
            parts))
     ((and egfx-browser-show-favicons (display-graphic-p))
      (let ((fav (egfx-browser--favicon-str host pal priv " ")))
        (unless (string-empty-p fav)
          (setq cols (+ cols 2))
          (push (concat
                 (propertize fav 'face `(:background ,bg :box (:line-width (0 . ,box-v) :color ,bg)))
                 (unless icon-only-pin gap))
                parts))))
     ((and loading show-prog)
      (setq cols (+ cols 2))
      (push (propertize "… "
                        'face `(:background ,bg :foreground ,(plist-get pal :warn)
                                            :box (:line-width (0 . ,box-v) :color ,bg)))
            parts)))
    ;; Only render pin glyph when explicitly in `icon-title' mode (or non-compact sidebar)
    (when (and pinned (not icon-only-pin))
      (setq cols (+ cols (if svg-p 3 4)))
      (push (concat
             (propertize
              (egfx-browser--icon-str "PIN" 'pin (plist-get pal :warn) 16 16)
              'face `(:background ,bg :foreground ,(plist-get pal :warn)
                                  :weight bold
                                  :box (:line-width (0 . ,box-v) :color ,bg)))
             gap)
            parts))
    (when (and priv (not icon-only-pin))
      (setq cols (+ cols (if svg-p 3 5)))
      (push (concat
             (propertize
              (egfx-browser--icon-str "PRIV" 'private (plist-get pal :priv) 16 16)
              'face `(:background ,bg :foreground ,(plist-get pal :priv)
                                  :weight bold
                                  :box (:line-width (0 . ,box-v) :color ,bg)))
             gap)
            parts))
    (when (and (not priv) (not icon-only-pin) (stringp prof)
               (not (string-empty-p prof))
               (not (string= prof "default"))
               (not (and compact-p (egfx-browser--client-remote-entry-for prof))))
      (let ((tag (concat "[" prof "] ")))
        (setq cols (+ cols (string-width tag)))
        (push (propertize tag
                          'face `(:background ,bg :foreground ,(plist-get pal :accent)
                                              :box (:line-width (0 . ,box-v) :color ,bg)))
              parts)))
    (cond
     (muted
      (setq cols (+ cols 2))
      (push (concat
             (when icon-only-pin gap)
             (propertize
              (egfx-browser--icon-str "×♪" 'tab-vol-muted (plist-get pal :fg-dim) 16 16)
              'face `(:background ,bg :foreground ,(plist-get pal :fg-dim)
                                  :box (:line-width (0 . ,box-v) :color ,bg)))
             (unless icon-only-pin gap))
            parts))
     (audio
      (setq cols (+ cols 2))
      (push (concat
             (when icon-only-pin gap)
             (propertize
              (egfx-browser--icon-str "♪" 'tab-vol-on (plist-get pal :ok) 16 16)
              'face `(:background ,bg :foreground ,(plist-get pal :ok)
                                  :box (:line-width (0 . ,box-v) :color ,bg)))
             (unless icon-only-pin gap))
            parts)))
    (cons cols (apply #'concat (nreverse parts)))))

;; ---------------------------------------------------------------------------
;; Mode 3: Safari/Chrome Compact Single-Bar Inline Tabs (inside `header-line')
;; ---------------------------------------------------------------------------

(defun egfx-browser--header-compact-tab-pill (buf max-cols pal &optional fixed-px)
  "Render one compact inactive tab pill for BUF inside the single `header-line'.
When FIXED-PX is non-nil, pad or trim the pill to exactly FIXED-PX pixels on
GUI frames (or FIXED-PX display columns on TTY) for equal-width tabs."
  (let* ((st (egfx-browser--tabs-buffer-snapshot buf))
         (m (egfx-browser--header-metrics))
         (bv (plist-get m :box-v))
         (close-sz (plist-get m :close-sz))
         (pinned (plist-get st :pinned))
         (icon-only-pin (and pinned (eq egfx-browser-pinned-tab-style 'icon-only)))
         (susp (or (plist-get st :suspended) (plist-get st :pending-load)))
         (raw-title (egfx-browser--tab-display-title st))
         (bg (plist-get pal :strip-bg))
         (hover-bg (plist-get pal :tab-hover))
         (fg (if susp (plist-get pal :fg-dim) (plist-get pal :fg-muted)))
         (base-face `(:background ,bg :foreground ,fg
                                  :box (:line-width (0 . ,bv) :color ,bg)))
         (hover-face `(:background ,hover-bg :foreground ,(plist-get pal :fg)
                                   :box (:line-width (0 . ,bv) :color ,hover-bg)))
         (gui-p (display-graphic-p))
         (char-w (if gui-p (max 1 (frame-char-width)) 1))
         (pad (egfx-browser--px-space 6 bg bv))
         (icon-pair (egfx-browser--tab-status-icon st pal bg bv t))
         (icon-cols (car icon-pair))
         (icon-str (egfx-browser--hl-escape (cdr icon-pair)))
         (tooltip (format "%s\n%s\nClick to switch · Drag to reorder%s"
                          raw-title (or (plist-get st :url) "")
                          (if pinned " (pinned)" " · Middle-click to close")))
         (switch-fn (lambda (event)
                      (let ((win (and (consp (event-start event))
                                      (posn-window (event-start event)))))
                        (egfx-browser--run-outside-minibuffer
                         win
                         (lambda ()
                           (when (window-live-p win) (select-window win))
                           (egfx-browser--switch-browser-window-to buf))))))
         (tab-map (let ((m (make-sparse-keymap)))
                    (define-key m [header-line down-mouse-1]
                                (lambda (event)
                                  (interactive "e")
                                  (egfx-browser--header-tab-mouse-down buf event switch-fn)))
                    (define-key m [header-line drag-mouse-1] #'ignore)
                    (define-key m [header-line mouse-1]
                                (lambda (event)
                                  (interactive "e")
                                  (funcall switch-fn event)))
                    (unless pinned
                      (define-key m [header-line down-mouse-2] #'ignore)
                      (define-key m [header-line mouse-2]
                                  (lambda (event)
                                    (interactive "e")
                                    (let ((win (and (consp (event-start event))
                                                    (posn-window (event-start event)))))
                                      (egfx-browser--run-outside-minibuffer
                                       win
                                       (lambda ()
                                         (when (window-live-p win) (select-window win))
                                         (egfx-browser--close-buffer buf)))))))
                    m))
         (close-part
          (if pinned
              ""
            (let ((cmap (let ((m (make-sparse-keymap)))
                          (define-key m [header-line down-mouse-1] #'ignore)
                          (define-key m [header-line mouse-1]
                                      (lambda (event)
                                        (interactive "e")
                                        (let ((win (and (consp (event-start event))
                                                        (posn-window (event-start event)))))
                                          (egfx-browser--run-outside-minibuffer
                                           win
                                           (lambda ()
                                             (when (window-live-p win) (select-window win))
                                             (egfx-browser--close-buffer buf))))))
                          m)))
              (concat
               (propertize
                (egfx-browser--icon-str "×" 'close (plist-get pal :fg-dim) close-sz close-sz)
                'face `(:background ,bg :foreground ,(plist-get pal :fg-dim)
                                    :box (:line-width (0 . ,bv) :color ,bg))
                'mouse-face `(:background ,hover-bg :foreground ,(plist-get pal :err)
                                          :weight bold
                                          :box (:line-width (0 . ,bv) :color ,hover-bg))
                'help-echo "Close tab"
                'local-map cmap)
               (egfx-browser--px-space 5 bg bv)))))
         (body
          (if (and fixed-px (not icon-only-pin))
              (if gui-p
                  (let* ((close-px (egfx-browser--str-pixel-width close-part t))
                         (prefix (concat pad icon-str))
                         (prefix-px (egfx-browser--str-pixel-width prefix t))
                         (min-gap 4)
                         (avail-title-px (max 0 (- fixed-px prefix-px close-px min-gap)))
                         (budget (max 1 (/ avail-title-px char-w)))
                         (short-title (egfx-browser--hl-escape
                                       (truncate-string-to-width raw-title budget nil nil "…")))
                         (title-part (propertize short-title 'face base-face))
                         (title-px (egfx-browser--str-pixel-width title-part t)))
                    (while (and (> title-px avail-title-px) (> budget 1))
                      (let ((step (max 1 (/ (- title-px avail-title-px) char-w))))
                        (setq budget (max 1 (- budget step))
                              short-title (egfx-browser--hl-escape
                                           (truncate-string-to-width raw-title budget nil nil "…"))
                              title-part (propertize short-title 'face base-face)
                              title-px (egfx-browser--str-pixel-width title-part t))))
                    (let* ((rem-px (max min-gap (- fixed-px prefix-px title-px close-px)))
                           (s (concat prefix title-part
                                      (egfx-browser--px-space rem-px bg bv))))
                      (add-text-properties 0 (length s)
                                           (list 'mouse-face hover-face
                                                 'help-echo tooltip
                                                 'local-map tab-map)
                                           s)
                      s))
                (let* ((close-w (string-width (string-replace "%%" "%" close-part)))
                       (prefix (concat pad icon-str))
                       (prefix-w (string-width (string-replace "%%" "%" prefix)))
                       (avail-w (max 1 (- fixed-px prefix-w close-w 1)))
                       (short-title (egfx-browser--hl-escape
                                     (truncate-string-to-width raw-title avail-w nil nil "…")))
                       (used-w (+ prefix-w (string-width (string-replace "%%" "%" short-title)) close-w))
                       (pad-cols (max 1 (- fixed-px used-w)))
                       (s (concat prefix
                                  (propertize short-title 'face base-face)
                                  (propertize (make-string pad-cols ?\s) 'face base-face))))
                  (add-text-properties 0 (length s)
                                       (list 'mouse-face hover-face
                                             'help-echo tooltip
                                             'local-map tab-map)
                                       s)
                  s))
            (let* ((budget (max 4 (- (if pinned (min max-cols 12) max-cols) icon-cols)))
                   (short-title (if icon-only-pin
                                    (if (string-empty-p icon-str)
                                        (egfx-browser--hl-escape
                                         (truncate-string-to-width raw-title 2 nil nil ""))
                                      "")
                                  (egfx-browser--hl-escape
                                   (truncate-string-to-width raw-title budget nil nil "…"))))
                   (s (if icon-only-pin
                          (concat pad icon-str
                                  (unless (string-empty-p short-title)
                                    (propertize short-title 'face base-face))
                                  pad)
                        (concat pad icon-str
                                (propertize short-title 'face base-face)
                                (egfx-browser--px-space 4 bg bv)))))
              (add-text-properties 0 (length s)
                                   (list 'mouse-face hover-face
                                         'help-echo tooltip
                                         'local-map tab-map)
                                   s)
              s)))
         (full (concat body close-part)))
    (add-text-properties 0 (length full) (list 'egfx-browser-tab-buffer buf) full)
    full))

(defun egfx-browser--header-compact-strip (active-pill-fn win-cols left-cols right-cols pal &optional avail-px)
  "Render single-bar inline tabs inside `header-line' (`compact' or `fixed').
ACTIVE-PILL-FN is called with `(BUDGET EXPAND-P &optional FIXED-PX)' to build
the active tab pill.  WIN-COLS, LEFT-COLS, RIGHT-COLS, and optional AVAIL-PX
determine responsive tab compression and fixed-width tab sizing."
  (let* ((tabs (egfx-browser--ordered-tabs))
         (cur (current-buffer))
         (n (max 1 (length tabs)))
         (m (egfx-browser--header-metrics))
         (bv (plist-get m :box-v))
         (sep-h (plist-get m :sep-h))
         (tbg (plist-get pal :toolbar-bg))
         (hbg (plist-get pal :hover-bg))
         (fg  (plist-get pal :fg))
         (fgm (plist-get pal :fg-muted))
         (gui-p (display-graphic-p))
         (fixed-p (eq egfx-browser-tab-style 'fixed))
         (max-w (egfx-browser--tabs-max-width-cols))
         (compact-cap (or max-w 24))
         (sep-px (if fixed-p 4 3))
         (tight-sp (egfx-browser--px-space sep-px tbg bv))
         (tab-sep (if (and gui-p (egfx-browser--svg-available-p))
                      (propertize
                       (egfx-browser--icon-str "|" 'tab-sep (plist-get pal :sep) 4 sep-h)
                       'face `(:background ,tbg :box (:line-width (0 . ,bv) :color ,tbg)))
                    tight-sp))
         (new-btn (egfx-browser--hl-button
                   " + "
                   `(:background ,tbg :foreground ,fgm :weight bold
                                 :box (:line-width (0 . ,bv) :color ,tbg))
                   "New browser tab (t / s-t)"
                   #'egfx-browser-open
                   `(:background ,hbg :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,hbg))
                   nil nil (list 'plus fgm 24 sep-h)))
         (char-w (if gui-p (max 1 (frame-char-width)) 1))
         (new-btn-px (egfx-browser--str-pixel-width new-btn t))
         (new-btn-cols (ceiling new-btn-px (float char-w)))
         (avail (max (if gui-p 14 6)
                     (- win-cols left-cols right-cols new-btn-cols (if gui-p 2 1)))))
    (if (and (<= n 1) (not fixed-p))
        (concat (funcall active-pill-fn (max (if gui-p 10 6) (- avail (if gui-p 1 0))) nil nil)
                tight-sp new-btn)
      (let* ((icon-pin-p (eq egfx-browser-pinned-tab-style 'icon-only))
             (active-budget
              (if fixed-p
                  (max (if gui-p 10 6) (/ avail (max 1 n)))
                (min 50 (max (if gui-p 10 6) (/ (* avail 42) 100)))))
             (inactive-avail (max 0 (- avail active-budget 2)))
             (pin-cost (if icon-pin-p 4 12))
             (reg-cost 12)
             (inactive-tabs (delq cur (copy-sequence tabs)))
             (need-cols (cl-loop for b in inactive-tabs
                                 sum (if (buffer-local-value 'egfx-browser--pinned b)
                                         pin-cost reg-cost)))
             (visible
              (if (<= need-cols inactive-avail)
                  tabs
                ;; Keep active tab plus nearest neighbors that fit within `inactive-avail'
                (let* ((cur-idx (or (cl-position cur tabs) 0))
                       (left (1- cur-idx))
                       (right (1+ cur-idx))
                       (used 0)
                       (keep (list cur)))
                  (while (or (>= left 0) (< right n))
                    (let ((added nil))
                      (when (>= left 0)
                        (let* ((b (nth left tabs))
                               (c (if (buffer-local-value 'egfx-browser--pinned b) pin-cost reg-cost)))
                          (when (<= (+ used c) (max 0 (- inactive-avail 8)))
                            (push b keep)
                            (setq used (+ used c) added t)))
                        (setq left (1- left)))
                      (when (< right n)
                        (let* ((b (nth right tabs))
                               (c (if (buffer-local-value 'egfx-browser--pinned b) pin-cost reg-cost)))
                          (when (<= (+ used c) (max 0 (- inactive-avail 8)))
                            (setq keep (append keep (list b)))
                            (setq used (+ used c) added t)))
                        (setq right (1+ right)))
                      (unless added
                        (setq left -1 right n))))
                  (cl-remove-if-not (lambda (b) (memq b keep)) tabs))))
             (hidden-count (- n (length visible)))
             (overflow-label (when (> hidden-count 0)
                               (if (and (not gui-p) (< avail 16))
                                   (format "+%d▾" hidden-count)
                                 (format " +%d ▾ " hidden-count))))
             (overflow-btn (when overflow-label
                             (egfx-browser--hl-button
                              overflow-label
                              `(:background ,(plist-get pal :strip-bg) :foreground ,fgm :weight semibold
                                            :box (:line-width (0 . ,bv) :color ,(plist-get pal :strip-bg)))
                              (format "%d more tab(s) — click to open tab popover" hidden-count)
                              #'egfx-browser-tabs-popover
                              `(:background ,hbg :foreground ,fg :weight semibold
                                            :box (:line-width (0 . ,bv) :color ,hbg)))))
             (overflow-cols (if overflow-label
                                (+ (string-width overflow-label) 1)
                              0))
             (vis-inact (delq cur (copy-sequence visible)))
             (vis-pins (cl-count-if (lambda (b) (buffer-local-value 'egfx-browser--pinned b)) vis-inact))
             (vis-regs (max 0 (- (length vis-inact) vis-pins)))
             (eff-active-budget
              (if (and (> hidden-count 0) (= (length vis-inact) 0))
                  (max (if gui-p 8 5) (- avail overflow-cols))
                active-budget))
             (reg-avail (max 8 (- inactive-avail
                                  (* vis-pins pin-cost)
                                  overflow-cols)))
             (per-inact (if (> vis-regs 0)
                            (max 6 (min compact-cap
                                        (- (/ reg-avail vis-regs) 3)))
                          compact-cap))
             ;; Uniform fixed-width allocation when `egfx-browser-tab-style' is `fixed'.
             ;; Capped at `egfx-browser-tab-max-width' when integer (Chrome-style),
             ;; shrinking evenly when crowded, or dividing the strip evenly when nil.
             (fixed-width
              (when fixed-p
                (let* ((pin-inact-rendered
                        (when icon-pin-p
                          (cl-loop for b in vis-inact
                                   when (buffer-local-value 'egfx-browser--pinned b)
                                   collect (egfx-browser--header-compact-tab-pill b per-inact pal))))
                       (equal-slots (max 1 (- (length visible) (length pin-inact-rendered)))))
                  (if (and gui-p avail-px)
                      (let* ((pin-px (cl-loop for s in pin-inact-rendered
                                              sum (egfx-browser--str-pixel-width s t)))
                             (ov-px (if overflow-btn
                                        (+ sep-px (egfx-browser--str-pixel-width overflow-btn t))
                                      0))
                             (seps-px (* (max 0 (1- (length visible))) sep-px))
                             (rem-px (max (* 8 char-w)
                                          (- avail-px new-btn-px sep-px ov-px pin-px seps-px 6)))
                             (even-px (max (* 8 char-w) (/ rem-px equal-slots)))
                             (cap-px (when max-w (* (max 8 max-w) char-w))))
                        (if cap-px (min cap-px even-px) even-px))
                    (let* ((pin-w (* (length pin-inact-rendered) pin-cost))
                           (rem-cols (max 6 (- avail pin-w overflow-cols (max 0 (1- (length visible))))))
                           (even-cols (max 6 (/ rem-cols equal-slots)))
                           (cap-cols (when max-w (max 6 max-w))))
                      (if cap-cols (min cap-cols even-cols) even-cols))))))
             (out ""))
        (let ((prev-kind nil))
          (dolist (b visible)
            (let* ((is-cur (eq b cur))
                   (is-pin (buffer-local-value 'egfx-browser--pinned b))
                   (seg (if is-cur
                            (funcall active-pill-fn
                                     (if fixed-width (max 6 (if gui-p (/ fixed-width char-w) fixed-width))
                                       eff-active-budget)
                                     nil
                                     fixed-width)
                          (egfx-browser--header-compact-tab-pill
                           b per-inact pal
                           (unless (and is-pin icon-pin-p) fixed-width))))
                   (sep-str (cond
                             ((null prev-kind) "")
                             ((or is-cur (eq prev-kind 'active)) tight-sp)
                             (t tab-sep))))
              (setq out (concat out sep-str seg)
                    prev-kind (if is-cur 'active 'inactive)))))
        (when overflow-btn
          (setq out (concat out tight-sp overflow-btn)))
        (concat out tight-sp new-btn)))))

;; ---------------------------------------------------------------------------
;; Mode 1: Arc / Zen Collapsible Vertical Tab Sidebar (`*Browser Tabs*')
;; ---------------------------------------------------------------------------

(defun egfx-browser--tabs-buffer-at-point ()
  "Return the browser buffer associated with the current line in `*Browser Tabs*'."
  (or (get-text-property (line-beginning-position) 'egfx-browser-tab-buffer)
      (get-text-property (point) 'egfx-browser-tab-buffer)))

(defun egfx-browser--sidebar-render-row (buf active-p width pal)
  "Insert one Arc/Zen-style clickable vertical tab row for BUF."
  (let* ((st (egfx-browser--tabs-buffer-snapshot buf))
         (pinned (plist-get st :pinned))
         (susp (or (plist-get st :suspended) (plist-get st :pending-load)))
         (raw-title (egfx-browser--tab-display-title st))
         (url (or (plist-get st :url) ""))
         (bg (if active-p (plist-get pal :pill-bg) (plist-get pal :strip-bg)))
         (hover-bg (if active-p bg (plist-get pal :tab-hover)))
         (fg (cond
              (active-p (plist-get pal :fg))
              (susp (plist-get pal :fg-dim))
              (t (plist-get pal :fg-muted))))
         (row-face `(:background ,bg :foreground ,fg
                                 :weight ,(if active-p 'semibold 'normal)
                                 :box (:line-width (0 . 5) :color ,bg)
                                 :extend t))
         (hover-face (unless active-p
                       `(:background ,hover-bg :foreground ,(plist-get pal :fg)
                                     :box (:line-width (0 . 5) :color ,hover-bg)
                                     :extend t)))
         (icon-pair (egfx-browser--tab-status-icon st pal bg 5))
         (icon-cols (car icon-pair))
         (icon-str (cdr icon-pair))
         (title-budget (max 6 (- width 9 icon-cols)))
         (short-title (truncate-string-to-width raw-title title-budget nil nil "…"))
         (tooltip (format "%s\n%s\nClick to switch%s"
                          raw-title url
                          (if pinned " (pinned)" " · Middle-click to close")))
         (row-map (let ((m (make-sparse-keymap)))
                    (define-key m [down-mouse-1]
                                (lambda (event)
                                  (interactive "e")
                                  (egfx-browser--sidebar-tab-mouse-down buf event)))
                    (define-key m [drag-mouse-1] #'ignore)
                    (define-key m [mouse-1]
                                (lambda (event)
                                  (interactive "e")
                                  (let ((win (and (consp (event-start event))
                                                  (posn-window (event-start event)))))
                                    (egfx-browser--run-outside-minibuffer
                                     win
                                     (lambda ()
                                       (egfx-browser--switch-browser-window-to buf))))))
                    (unless pinned
                      (define-key m [down-mouse-2] #'ignore)
                      (define-key m [mouse-2]
                                  (lambda (event)
                                    (interactive "e")
                                    (let ((win (and (consp (event-start event))
                                                    (posn-window (event-start event)))))
                                      (egfx-browser--run-outside-minibuffer
                                       win
                                       (lambda ()
                                         (egfx-browser--close-buffer buf)
                                         (egfx-browser--tabs-refresh-buffer)
                                         (let ((bw (egfx-browser--target-browser-window)))
                                           (when (window-live-p bw) (select-window bw)))))))))
                    m))
         (close-map (let ((m (make-sparse-keymap)))
                      (define-key m [down-mouse-1] #'ignore)
                      (define-key m [mouse-1]
                                  (lambda (event)
                                    (interactive "e")
                                    (let ((win (and (consp (event-start event))
                                                    (posn-window (event-start event)))))
                                      (egfx-browser--run-outside-minibuffer
                                       win
                                       (lambda ()
                                         (egfx-browser--close-buffer buf)
                                         (egfx-browser--tabs-refresh-buffer)
                                         (let ((bw (egfx-browser--target-browser-window)))
                                           (when (window-live-p bw) (select-window bw))))))))
                      m))
         (bar (if active-p
                  (propertize "▎ " 'face `(:background ,bg :foreground ,(plist-get pal :accent)
                                                       :weight bold
                                                       :box (:line-width (0 . 5) :color ,bg)))
                (propertize "  " 'face row-face)))
         (close-btn (if pinned
                        ""
                      (propertize
                       (egfx-browser--icon-str "×" 'close (plist-get pal :fg-dim) 18 18)
                       'face `(:background ,bg :foreground ,(plist-get pal :fg-dim)
                                           :box (:line-width (0 . 5) :color ,bg))
                       'mouse-face `(:background ,hover-bg :foreground ,(plist-get pal :err)
                                                 :weight bold
                                                 :box (:line-width (0 . 5) :color ,hover-bg))
                       'help-echo "Close tab"
                       'keymap close-map)))
         (pad-right (propertize " "
                                'display (egfx-browser--align-right-buffer-spec close-btn 6)
                                'face row-face))
         (start (point))
         (row-str (let ((s (concat bar icon-str
                                   (propertize short-title 'face row-face)
                                   pad-right)))
                    (add-text-properties 0 (length s)
                                         (list 'mouse-face hover-face
                                               'help-echo tooltip
                                               'keymap row-map)
                                         s)
                    s)))
    (insert row-str
            close-btn
            (propertize "\n" 'face `(:background ,bg :extend t)))
    (put-text-property start (point) 'egfx-browser-tab-buffer buf)))

(defun egfx-browser--tabs-refresh-buffer ()
  "Refresh the `*Browser Tabs*' vertical sidebar buffer if live."
  (when (timerp egfx-browser--tabs-refresh-timer)
    (cancel-timer egfx-browser--tabs-refresh-timer)
    (setq egfx-browser--tabs-refresh-timer nil))
  (when-let* ((buf (get-buffer egfx-browser--tabs-buffer-name)))
    (when (buffer-live-p buf)
      (let* ((tabs (egfx-browser--ordered-tabs))
             (active (egfx-browser--active-browser-buffer))
             (pal (egfx-browser--chrome-palette))
             (sbg (plist-get pal :strip-bg))
             (hbg (plist-get pal :tab-hover))
             (fg  (plist-get pal :fg))
             (fgm (plist-get pal :fg-muted))
             (fgd (plist-get pal :fg-dim))
             (sep (plist-get pal :sep))
             (win (egfx-browser--sidebar-window))
             (width (max 22 (if (window-live-p win)
                                (window-body-width win)
                              (egfx-browser--tabs-sidebar-columns)))))
        (with-current-buffer buf
          (when (derived-mode-p 'egfx-browser-tabs-mode)
            (let ((saved-tab (egfx-browser--tabs-buffer-at-point))
                  (inhibit-read-only t))
              (setq-local face-remapping-alist
                          `((default (:background ,sbg :foreground ,fgm))
                            (fringe (:background ,sbg))))
              (erase-buffer)
              ;; Top sidebar header: Tabs · N    +  ×
              (let* ((new-map (let ((m (make-sparse-keymap)))
                                (define-key m [down-mouse-1] #'ignore)
                                (define-key m [mouse-1]
                                            (lambda (e)
                                              (interactive "e")
                                              (let ((w (and (consp (event-start e))
                                                            (posn-window (event-start e)))))
                                                (egfx-browser--run-outside-minibuffer
                                                 w
                                                 (lambda ()
                                                   (let ((bw (egfx-browser--target-browser-window)))
                                                     (when (window-live-p bw) (select-window bw)))
                                                   (call-interactively #'egfx-browser-open))))))
                                m))
                     (cls-map (let ((m (make-sparse-keymap)))
                                (define-key m [down-mouse-1] #'ignore)
                                (define-key m [mouse-1]
                                            (lambda (e)
                                              (interactive "e")
                                              (let ((w (and (consp (event-start e))
                                                            (posn-window (event-start e)))))
                                                (egfx-browser--run-outside-minibuffer
                                                 w
                                                 (lambda ()
                                                   (egfx-browser-sidebar-toggle))))))
                                m))
                     (hdr-actions
                      (concat
                       (propertize (egfx-browser--icon-str "+" 'plus fgm 20 18)
                                   'face `(:background ,sbg :foreground ,fgm :weight bold
                                                       :box (:line-width (0 . 6) :color ,sbg))
                                   'mouse-face `(:background ,hbg :foreground ,fg :weight bold
                                                             :box (:line-width (0 . 6) :color ,hbg))
                                   'help-echo "New browser tab (t)"
                                   'keymap new-map)
                       (propertize " " 'face `(:background ,sbg :box (:line-width (0 . 6) :color ,sbg)))
                       (propertize (egfx-browser--icon-str "×" 'close fgd 18 18)
                                   'face `(:background ,sbg :foreground ,fgd
                                                       :box (:line-width (0 . 6) :color ,sbg))
                                   'mouse-face `(:background ,hbg :foreground ,fg
                                                             :box (:line-width (0 . 6) :color ,hbg))
                                   'help-echo "Collapse sidebar (v / s-b)"
                                   'keymap cls-map))))
                (insert
                 (propertize "  Tabs" 'face `(:background ,sbg :foreground ,fg :weight semibold
                                                          :box (:line-width (0 . 6) :color ,sbg)))
                 (propertize (let ((sid (egfx-browser--active-session)))
                               (if (equal sid "default")
                                   (format " · %d" (length tabs))
                                 (format " [%s] · %d"
                                         (truncate-string-to-width sid 10 nil nil "…")
                                         (length tabs))))
                             'face `(:background ,sbg :foreground ,fgd
                                                 :box (:line-width (0 . 6) :color ,sbg)))
                 (propertize " " 'display (egfx-browser--align-right-buffer-spec hdr-actions 6)
                             'face `(:background ,sbg :box (:line-width (0 . 6) :color ,sbg)))
                 hdr-actions
                 (propertize "\n" 'face `(:background ,sbg :extend t))))
              (insert (propertize (concat " " (make-string (max 10 (- width 3)) ?─) "\n")
                                  'face `(:background ,sbg :foreground ,sep :extend t)))
              (let ((pinned (cl-remove-if-not
                             (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                             tabs))
                    (regular (cl-remove-if
                              (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                              tabs)))
                (when pinned
                  (insert (propertize "  PINNED\n"
                                      'face `(:background ,sbg :foreground ,fgd :weight semibold
                                                          :box (:line-width (0 . 3) :color ,sbg)
                                                          :extend t)))
                  (dolist (b pinned)
                    (egfx-browser--sidebar-render-row b (eq b active) width pal)))
                (when (and pinned regular)
                  (insert (propertize "\n  OPEN TABS\n"
                                      'face `(:background ,sbg :foreground ,fgd :weight semibold
                                                          :box (:line-width (0 . 3) :color ,sbg)
                                                          :extend t))))
                (dolist (b regular)
                  (egfx-browser--sidebar-render-row b (eq b active) width pal))
                (unless tabs
                  (insert (propertize "  (No open tabs)\n"
                                      'face `(:background ,sbg :foreground ,fgd :extend t)))))
              ;; Footer actions: + New Tab & optional Undo Close
              (insert (propertize "\n" 'face `(:background ,sbg :extend t)))
              (let* ((open-new (lambda (&rest _)
                                 (interactive)
                                 (let ((bw (egfx-browser--target-browser-window)))
                                   (egfx-browser--run-outside-minibuffer
                                    bw
                                    (lambda ()
                                      (when (window-live-p bw) (select-window bw))
                                      (call-interactively #'egfx-browser-open))))))
                     (new-row-map (let ((m (make-sparse-keymap)))
                                    (define-key m [down-mouse-1] #'ignore)
                                    (define-key m [mouse-1] open-new)
                                    (define-key m (kbd "RET") open-new)
                                    (define-key m (kbd "<return>") open-new)
                                    (define-key m (kbd "SPC") open-new)
                                    m)))
                (insert
                 (propertize
                  (concat "  " (egfx-browser--icon-str "+" 'plus fgm 18 18) " New Tab\n")
                  'face `(:background ,sbg :foreground ,fgm
                                      :box (:line-width (0 . 4) :color ,sbg) :extend t)
                  'mouse-face `(:background ,hbg :foreground ,fg
                                            :box (:line-width (0 . 4) :color ,hbg) :extend t)
                  'help-echo "Open a new browser tab (t)"
                  'keymap new-row-map)))
              (when egfx-browser--closed-tabs
                (let* ((undo-fn (lambda (&rest _)
                                  (interactive)
                                  (let ((bw (egfx-browser--target-browser-window)))
                                    (egfx-browser--run-outside-minibuffer
                                     bw
                                     (lambda ()
                                       (when (window-live-p bw) (select-window bw))
                                       (egfx-browser-undo-close))))))
                       (undo-map (let ((m (make-sparse-keymap)))
                                   (define-key m [down-mouse-1] #'ignore)
                                   (define-key m [mouse-1] undo-fn)
                                   (define-key m (kbd "RET") undo-fn)
                                   (define-key m (kbd "<return>") undo-fn)
                                   (define-key m (kbd "SPC") undo-fn)
                                   m)))
                  (insert
                   (propertize
                    (format "  ↺ Undo Close (%d)\n" (length egfx-browser--closed-tabs))
                    'face `(:background ,sbg :foreground ,fgd
                                        :box (:line-width (0 . 4) :color ,sbg) :extend t)
                    'mouse-face `(:background ,hbg :foreground ,fg
                                              :box (:line-width (0 . 4) :color ,hbg) :extend t)
                    'help-echo "Reopen recently closed tab (u)"
                    'keymap undo-map))))
              ;; Restore cursor onto saved live tab, active tab, or first tab row
              (let ((target (or (and (bufferp saved-tab) (buffer-live-p saved-tab) saved-tab)
                                (and (bufferp active) (buffer-live-p active) active)
                                (car tabs))))
                (goto-char (point-min))
                (when target
                  (while (and (not (eobp))
                              (not (eq (egfx-browser--tabs-buffer-at-point) target)))
                    (forward-line 1))
                  (when (eobp)
                    (goto-char (point-min))))))))))
    (when (fboundp 'egfx-browser--hub-notify-changed)
      (egfx-browser--hub-notify-changed 'tabs))))

(defun egfx-browser--tabs-schedule-refresh ()
  "Coalesce `*Browser Tabs*' refreshes during rapid native event bursts."
  (when (or (get-buffer egfx-browser--tabs-buffer-name)
            (and (fboundp 'egfx-browser--popover-live-p)
                 (egfx-browser--popover-live-p)))
    (unless (timerp egfx-browser--tabs-refresh-timer)
      (setq egfx-browser--tabs-refresh-timer
            (run-with-timer
             0.1 nil
             (lambda ()
               (setq egfx-browser--tabs-refresh-timer nil)
               (egfx-browser--tabs-refresh-buffer)))))))

(defun egfx-browser--tabs-quit-sidebar ()
  "Close the `*Browser Tabs*' sidebar atomically without intermediate jumps."
  (let ((bw (egfx-browser--target-browser-window))
        (sw (egfx-browser--sidebar-window)))
    (when (window-live-p sw)
      (egfx-with-sync-inhibited
        (delete-window sw)
        (when (window-live-p bw)
          (select-window bw))
        (egfx-browser--refresh-all-chrome))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh))
      (unless noninteractive
        (redisplay t)))))

(defvar egfx-browser-mode-map)

(defvar egfx-browser-tabs-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'egfx-browser-tab-switch-at-point)
    (define-key map (kbd "<return>") #'egfx-browser-tab-switch-at-point)
    (define-key map (kbd "SPC") #'egfx-browser-tab-switch-at-point)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "C-n") #'next-line)
    (define-key map (kbd "<down>") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "p") #'previous-line)
    (define-key map (kbd "C-p") #'previous-line)
    (define-key map (kbd "<up>") #'previous-line)
    (define-key map (kbd "C-v") #'scroll-up-command)
    (define-key map (kbd "<next>") #'scroll-up-command)
    (define-key map (kbd "M-v") #'scroll-down-command)
    (define-key map (kbd "<prior>") #'scroll-down-command)
    (define-key map (kbd "M-<") #'beginning-of-buffer)
    (define-key map (kbd "M->") #'end-of-buffer)
    (define-key map (kbd "C-g") #'keyboard-quit)
    (define-key map (kbd "z") #'egfx-browser-tab-suspend-at-point)
    (define-key map (kbd "x") #'egfx-browser-tab-pin-at-point)
    (define-key map (kbd "m") #'egfx-browser-tab-mute-at-point)
    (define-key map (kbd "d") #'egfx-browser-tab-close-at-point)
    (let ((quit (lambda () (interactive) (egfx-browser--tabs-quit-sidebar))))
      (define-key map (kbd "q") quit)
      (define-key map (kbd "v") quit)
      (define-key map (kbd "s-b") quit)
      (define-key map (kbd "<escape>") quit))
    map)
  "Keymap active in `egfx-browser-tabs-mode' sidebar buffers.
Inherits all browser shortcuts from `egfx-browser-mode-map'.")

(defun egfx-browser--tabs-pre-command ()
  "Forward inherited browser mode keymap commands to the main browser window.
Makes `*Browser Tabs*' feel like one unified browser with the main WebView pane."
  (let ((bmap (if (fboundp 'egfx-browser--active-mode-map)
                  (egfx-browser--active-mode-map)
                (and (boundp 'egfx-browser-mode-map) egfx-browser-mode-map))))
    (when (and (derived-mode-p 'egfx-browser-tabs-mode)
               (keymapp bmap))
      (let* ((keys (this-command-keys-vector))
             (parent (keymap-parent egfx-browser-tabs-mode-map))
             (own (unwind-protect
                      (progn
                        (set-keymap-parent egfx-browser-tabs-mode-map nil)
                        (lookup-key egfx-browser-tabs-mode-map keys))
                    (set-keymap-parent egfx-browser-tabs-mode-map parent)))
             (parent-cmd (and (or (null own) (integerp own))
                              (or (let ((c (lookup-key bmap keys)))
                                    (and c (not (integerp c)) c))
                                  (and (symbolp this-command)
                                       (string-prefix-p "egfx-browser-" (symbol-name this-command))
                                       this-command)))))
        (when (and parent-cmd (eq parent-cmd this-command))
          (let ((bw (egfx-browser--target-browser-window))
                (tab-at-pt (egfx-browser--tabs-buffer-at-point)))
            (when (window-live-p bw)
              (select-window bw)
              (unless (or (derived-mode-p 'egfx-browser-mode)
                          (memq this-command
                                '(egfx-browser-open egfx-browser-open-background
                                  egfx-browser-open-private egfx-browser-undo-close
                                  egfx-browser-switch-tab egfx-browser-tabs-popover
                                  egfx-browser-bookmarks egfx-browser-history
                                  egfx-browser-downloads egfx-browser-menu
                                  egfx-browser-vimium-menu
                                  egfx-browser-session-menu egfx-browser-privacy-menu
                                  egfx-browser-tools-menu)))
                (when-let* ((fallback (or (and (bufferp tab-at-pt) (buffer-live-p tab-at-pt) tab-at-pt)
                                          (egfx-browser--active-browser-buffer)
                                          (car (egfx-browser--ordered-tabs)))))
                  (switch-to-buffer fallback))))))))))

(define-derived-mode egfx-browser-tabs-mode special-mode "Browser-Tabs"
  "Major mode for the Arc/Zen-style `*Browser Tabs*' vertical sidebar."
  (setq-local mode-line-format nil)
  (setq-local header-line-format nil)
  (setq-local truncate-lines t)
  (setq-local fringe-indicator-alist '((truncation nil nil)))
  (setq-local cursor-type nil)
  (setq-local cursor-in-non-selected-windows nil)
  (setq-local hl-line-sticky-flag nil)
  (hl-line-mode 1)
  (when (boundp 'display-line-numbers)
    (setq-local display-line-numbers nil))
  (setq-local revert-buffer-function
              (lambda (&rest _) (egfx-browser--tabs-refresh-buffer)))
  (add-hook 'pre-command-hook #'egfx-browser--tabs-pre-command nil t))

(defun egfx-browser--ensure-tabs-buffer ()
  "Create and refresh the `*Browser Tabs*' buffer without displaying it."
  (let ((buf (get-buffer-create egfx-browser--tabs-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-browser-tabs-mode)
        (egfx-browser-tabs-mode)))
    (egfx-browser--tabs-refresh-buffer)
    buf))

(defun egfx-browser-sidebar-toggle (&optional focus)
  "Toggle the vertical browser tabs sidebar (or floating drawer in narrow splits).
On GUI frames with the EGAF 120 FPS shell active, toggles the full-height
240px EGAF sidebar (with 0px top bar!) on wide windows or slides out a floating
EGAF overlay drawer on narrow `< 900px' split windows.  On TTY/text fallback,
toggles the `*Browser Tabs*' side-window."
  (interactive)
  (if (and (fboundp 'egfx-browser--shell-active-p)
           (egfx-browser--shell-active-p))
      (egfx-browser--shell-sidebar-toggle focus)
    (let ((sw (egfx-browser--sidebar-window)))
    (if (window-live-p sw)
        (progn
          (egfx-browser--tabs-quit-sidebar)
          nil)
      (when (derived-mode-p 'egfx-browser-mode)
        (setq egfx-browser--last-browser-window (selected-window)))
      (let* ((buf (egfx-browser--ensure-tabs-buffer))
             (bw (egfx-browser--target-browser-window))
             (win nil))
        (egfx-with-sync-inhibited
          (setq win (display-buffer-in-side-window
                     buf
                     `((side . ,egfx-browser-sidebar-side)
                       (slot . -1)
                       (window-width . ,(egfx-browser--tabs-sidebar-columns))
                       (dedicated . t)
                       (window-parameters . ((no-delete-other-windows . t))))))
          (when (window-live-p win)
            (set-window-fringes win 4 4)
            (if focus
                (select-window win)
              (when (window-live-p bw)
                (select-window bw))))
          (egfx-browser--refresh-all-chrome)
          ;; Paint the sidebar before shifting the native WebView onto its final rect.
          (unless noninteractive
            (redisplay t)))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh))
        buf)))))

;; ---------------------------------------------------------------------------
;; Closed-Tab History, Idle Auto-Suspend & Lightweight Buffer Snapshots
;; ---------------------------------------------------------------------------

(defun egfx-browser--tabs-record-closed (entry)
  "Push closed tab snapshot ENTRY onto `egfx-browser--closed-tabs'."
  (let ((url (plist-get entry :url)))
    (when (and (not (plist-get entry :private))
               (stringp url)
               (not (string-empty-p url))
               (not (string= url "about:blank")))
      (push (plist-put (copy-sequence entry) :closed-at (float-time))
            egfx-browser--closed-tabs)
      (when (and (integerp egfx-browser-closed-tabs-max)
                 (> egfx-browser-closed-tabs-max 0)
                 (> (length egfx-browser--closed-tabs) egfx-browser-closed-tabs-max))
        (setq egfx-browser--closed-tabs
              (cl-subseq egfx-browser--closed-tabs 0 egfx-browser-closed-tabs-max))))))

(defun egfx-browser--tabs-update-auto-suspend-timer ()
  "Ensure the background Butler decay timer runs while tabs are open."
  (let ((has-tabs (and (fboundp 'egfx-browser--all-buffers)
                       (egfx-browser--all-buffers)))
        (mins egfx-browser-auto-suspend-minutes)
        (hrs egfx-browser-auto-archive-hours))
    (if (and has-tabs
             (or (and (numberp mins) (> mins 0))
                 (and (numberp hrs) (> hrs 0))))
        (unless (timerp egfx-browser--auto-suspend-timer)
          (setq egfx-browser--auto-suspend-timer
                (run-with-timer 60 60 #'egfx-browser--tabs-auto-suspend-tick)))
      (when (timerp egfx-browser--auto-suspend-timer)
        (cancel-timer egfx-browser--auto-suspend-timer)
        (setq egfx-browser--auto-suspend-timer nil)))))

(defun egfx-browser--tabs-buffer-snapshot (buf)
  "Read lightweight tab overview state directly from browser buffer BUF.
Avoids FFI capability queries and SQLite lookups."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (list :tab-id egfx-browser--tab-id
            :parent-tab-id (or egfx-browser--parent-tab-id "")
            :group-id (or egfx-browser--group-id "")
            :pinned-home-url (or egfx-browser--pinned-home-url "")
            :archived-earlier (and egfx-browser--archived-earlier t)
            :live (and (egfx-browser--canvas-of buf) t)
            :suspended (and egfx-browser--suspended t)
            :pending-load (and egfx-browser--pending-load t)
            :web-focused (and egfx-browser--web-focused t)
            :private (and egfx-browser--private t)
            :profile egfx-browser--profile-name
            :pinned (and egfx-browser--pinned t)
            :muted (and egfx-browser--muted t)
            :playing-audio (and egfx-browser--playing-audio t)
            :loading (and egfx-browser--loading t)
            :host-mode (or egfx-browser--host-mode "embedded")
            :owner-client (or egfx-browser--owner-client "")
            :act-state (or egfx-browser--act-state "idle")
            :act-kind (or egfx-browser--act-kind "")
            :act-msg (or egfx-browser--act-msg "")
            :need-human (and egfx-browser--need-human t)
            :last-active egfx-browser--last-active
            :title (or egfx-browser--title "")
            :url (or (and (boundp 'egfx-browser--logical-url)
                          (stringp egfx-browser--logical-url)
                          (not (string-empty-p egfx-browser--logical-url))
                          egfx-browser--logical-url)
                     egfx-browser--url "")))))

(defun egfx-browser--tab-decay-exempt-p (buf st)
  "Return non-nil when BUF (snapshot ST) is exempt from idle decay."
  (or (get-buffer-window buf t)
      (eq buf egfx-browser--split-secondary-buffer)
      (plist-get st :pinned)
      (plist-get st :playing-audio)
      (plist-get st :need-human)
      (not (equal (or (plist-get st :host-mode) "embedded") "embedded"))))

(defun egfx-browser--butler-decay-tick (&optional now)
  "Execute Two-Stage Time Decay at timestamp NOW (default `float-time').
Stage 1 (`egfx-browser-auto-suspend-minutes'): silently releases WebView RAM.
Stage 2 (`egfx-browser-auto-archive-hours'): folds stale unpinned tabs into
the `Earlier' drawer.  Returns `(SUSPENDED . ARCHIVED)'."
  (let* ((ts (float (or now (float-time))))
         (susp-cutoff (and (numberp egfx-browser-auto-suspend-minutes)
                           (> egfx-browser-auto-suspend-minutes 0)
                           (- ts (* (float egfx-browser-auto-suspend-minutes) 60.0))))
         (arch-cutoff (and (numberp egfx-browser-auto-archive-hours)
                           (> egfx-browser-auto-archive-hours 0)
                           (- ts (* (float egfx-browser-auto-archive-hours) 3600.0))))
         (n-susp 0)
         (n-arch 0))
    (when (and (or susp-cutoff arch-cutoff)
               (fboundp 'egfx-browser--all-buffers))
      ;; Sweep across ALL warm Spaces so idle background Spaces release WebView RAM too!
      (dolist (buf (egfx-browser--all-buffers t))
        (when (buffer-live-p buf)
          (if (or (get-buffer-window buf t)
                  (eq buf egfx-browser--split-secondary-buffer))
              ;; Refresh `last-active' while visible so idle duration only starts
              ;; after the user actually switches away from this tab.
              (with-current-buffer buf
                (setq egfx-browser--last-active ts))
            (let ((st (egfx-browser--tabs-buffer-snapshot buf)))
              (when (and st (not (egfx-browser--tab-decay-exempt-p buf st)))
                (let ((last (float (or (plist-get st :last-active) ts))))
                  (when (and susp-cutoff (plist-get st :live) (< last susp-cutoff))
                    (egfx-browser--suspend-buffer buf)
                    (cl-incf n-susp))
                  (when (and arch-cutoff
                             (not (plist-get st :archived-earlier))
                             (< last arch-cutoff))
                    (when (and susp-cutoff (plist-get st :live))
                      (egfx-browser--suspend-buffer buf))
                    (with-current-buffer buf
                      (setq egfx-browser--archived-earlier t))
                    (cl-incf n-arch))))))))
      (when (> n-arch 0)
        (egfx-browser--butler-prune-empty-groups)
        (egfx-browser--session-mark-dirty)
        (egfx-browser--refresh-all-chrome)))
    (cons n-susp n-arch)))

(defun egfx-browser--tabs-auto-suspend-tick ()
  "Periodic background Butler tick running Stage-1 suspend and Stage-2 archive."
  (egfx-browser--butler-decay-tick))

;; ---------------------------------------------------------------------------
;; Automatic Butler: Tab Groups, Auto-Stacking, Pinned Dock & Earlier Drawer
;; ---------------------------------------------------------------------------

(defun egfx-browser--group-get (group-id)
  "Return group plist for GROUP-ID in `egfx-browser--tab-groups', or nil."
  (and (stringp group-id)
       (not (string-empty-p group-id))
       (cl-find-if (lambda (g) (equal (plist-get g :group-id) group-id))
                   egfx-browser--tab-groups)))

(defun egfx-browser--next-group-color (&optional seed)
  "Pick a harmonious hex color from `egfx-browser--group-palette'."
  (let* ((used (mapcar (lambda (g) (plist-get g :color)) egfx-browser--tab-groups))
         (free (cl-find-if-not (lambda (c) (member c used))
                               egfx-browser--group-palette)))
    (or free
        (nth (mod (if (stringp seed)
                      (abs (sxhash-equal seed))
                    (length egfx-browser--tab-groups))
                  (length egfx-browser--group-palette))
             egfx-browser--group-palette))))

(defun egfx-browser--butler-brand-for-url (url)
  "Derive a clean `(KEY . LABEL)' brand/domain pair for URL, or nil."
  (when (and (stringp url)
             (not (string-empty-p url))
             (not (string-prefix-p "about:" url)))
    (let* ((host (downcase (or (egfx-browser--store-host-of-url url) "")))
           (clean (replace-regexp-in-string "\\`www\\." "" host)))
      (when (not (string-empty-p clean))
        (cond
         ((or (string= clean "github.com") (string-suffix-p ".github.com" clean))
          (cons "github.com" "GitHub"))
         ((or (string= clean "gitlab.com") (string-suffix-p ".gitlab.com" clean))
          (cons "gitlab.com" "GitLab"))
         ((string-suffix-p "emacs-china.org" clean)
          (cons "emacs-china.org" "Emacs China"))
         ((string= clean "news.ycombinator.com")
          (cons "news.ycombinator.com" "Hacker News"))
         ((or (string= clean "bilibili.com") (string-suffix-p ".bilibili.com" clean))
          (cons "bilibili.com" "Bilibili"))
         ((or (string= clean "youtube.com") (string-suffix-p ".youtube.com" clean)
              (string= clean "youtu.be"))
          (cons "youtube.com" "YouTube"))
         ((or (string= clean "reddit.com") (string-suffix-p ".reddit.com" clean))
          (cons "reddit.com" "Reddit"))
         ((string-suffix-p "stackoverflow.com" clean)
          (cons "stackoverflow.com" "Stack Overflow"))
         ((string= clean "developer.mozilla.org")
          (cons "developer.mozilla.org" "MDN"))
         ((member clean '("localhost" "127.0.0.1" "::1"))
          (cons "localhost" "Local Dev"))
         (t
          (let* ((parts (split-string clean "\\." t))
                 (n (length parts))
                 (base (cond
                        ((and (>= n 3)
                              (member (nth (- n 2) parts) '("co" "com" "org" "net" "edu" "gov")))
                         (nth (- n 3) parts))
                        ((>= n 2)
                         (nth (- n 2) parts))
                        (t clean)))
                 (key (if (>= n 2)
                          (string-join (last parts 2) ".")
                        clean)))
            (cons key (capitalize base)))))))))

(defun egfx-browser--butler-prune-empty-groups (&optional closing-buf)
  "Remove groups that have zero remaining active unarchived member tabs."
  (when egfx-browser--tab-groups
    (let ((live (and (fboundp 'egfx-browser--all-buffers)
                     (egfx-browser--all-buffers)))
          (active-gids (make-hash-table :test #'equal)))
      (dolist (b live)
        (when (and (buffer-live-p b)
                   (not (eq b closing-buf))
                   (not (buffer-local-value 'egfx-browser--pinned b))
                   (not (buffer-local-value 'egfx-browser--archived-earlier b)))
          (let ((gid (or (buffer-local-value 'egfx-browser--group-id b) "")))
            (unless (string-empty-p gid)
              (puthash gid (1+ (or (gethash gid active-gids) 0)) active-gids)))))
      (setq egfx-browser--tab-groups
            (cl-remove-if
             (lambda (g)
               (let* ((gid (plist-get g :group-id))
                      (cnt (or (gethash gid active-gids) 0)))
                 (= cnt 0)))
             egfx-browser--tab-groups)))))

(defun egfx-browser--butler-ensure-group (title &optional auto-p color)
  "Find an open group titled TITLE or create a new one."
  (or (cl-find-if (lambda (g)
                    (and (or (not auto-p) (plist-get g :auto-created))
                         (string-equal-ignore-case (or (plist-get g :title) "") title)))
                  egfx-browser--tab-groups)
      (let ((grp (list :group-id (egfx-browser--store-gen-id "grp")
                       :title title
                       :color (or color (egfx-browser--next-group-color title))
                       :collapsed nil
                       :auto-created (and auto-p t))))
        (setq egfx-browser--tab-groups
              (append egfx-browser--tab-groups (list grp)))
        grp)))

(defun egfx-browser--butler-dissolve-auto-groups (&optional refresh-p)
  "Dissolve all `:auto-created' tab groups while preserving manual groups.
When REFRESH-P is non-nil, marks the session dirty and refreshes chrome."
  (let ((auto-gids (make-hash-table :test #'equal))
        (cur-sid (and (fboundp 'egfx-browser--active-session)
                      (egfx-browser--active-session)))
        (changed nil))
    (when egfx-browser--tab-groups
      (let ((kept nil))
        (dolist (g egfx-browser--tab-groups)
          (if (plist-get g :auto-created)
              (progn
                (when-let* ((gid (plist-get g :group-id)))
                  (puthash gid t auto-gids))
                (setq changed t))
            (push g kept)))
        (setq egfx-browser--tab-groups (nreverse kept))))
    (when (hash-table-p egfx-browser--space-groups-cache)
      (let ((updates nil))
        (maphash
         (lambda (sid gs)
           (let ((kept nil)
                 (sid-changed nil))
             (dolist (g gs)
               (if (plist-get g :auto-created)
                   (progn
                     (when-let* ((gid (plist-get g :group-id)))
                       (puthash gid t auto-gids))
                     (setq sid-changed t
                           changed t))
                 (push g kept)))
             (when sid-changed
               (push (cons sid (nreverse kept)) updates))))
         egfx-browser--space-groups-cache)
        (dolist (u updates)
          (puthash (car u) (cdr u) egfx-browser--space-groups-cache))))
    (when (fboundp 'egfx-browser--all-buffers)
      (dolist (b (egfx-browser--all-buffers t))
        (when (buffer-live-p b)
          (let* ((gid (or (buffer-local-value 'egfx-browser--group-id b) ""))
                 (bsid (and (boundp 'egfx-browser--space-id)
                            (buffer-local-value 'egfx-browser--space-id b))))
            (when (and (not (string-empty-p gid))
                       (or (gethash gid auto-gids)
                           (and (equal (or bsid cur-sid) cur-sid)
                                (not (egfx-browser--group-get gid)))))
              (with-current-buffer b
                (setq egfx-browser--group-id ""))
              (setq changed t))))))
    (egfx-browser--butler-prune-empty-groups)
    (when (and changed refresh-p)
      (unless (bound-and-true-p egfx-browser--switching-session)
        (egfx-browser--session-mark-dirty t))
      (egfx-browser--refresh-all-chrome))
    changed))

(defun egfx-browser--apply-auto-stack-setting (enabled)
  "Apply live `egfx-browser-auto-stack' state ENABLED across open tabs."
  (let ((egfx-browser--auto-stack-syncing t)
        (egfx-browser-auto-stack (and enabled t)))
    (if egfx-browser-auto-stack
        (egfx-browser--butler-reconcile-auto-stacks)
      (egfx-browser--butler-dissolve-auto-groups t))))

(defun egfx-browser--on-auto-stack-watch (_sym newval operation where)
  "React immediately when `egfx-browser-auto-stack' is mutated via `setq'."
  (when (and (eq operation 'set)
             (null where)
             (not egfx-browser--auto-stack-syncing))
    (egfx-browser--apply-auto-stack-setting newval)))

(add-variable-watcher 'egfx-browser-auto-stack #'egfx-browser--on-auto-stack-watch)

(defun egfx-browser--butler-hydrate-groups (session-id)
  "Reconcile `egfx-browser--tab-groups' after restoring tabs in SESSION-ID."
  (unless egfx-browser--tab-groups
    (setq egfx-browser--tab-groups
          (ignore-errors (egfx-browser--store-groups-list session-id))))
  (if (not egfx-browser-auto-stack)
      (when (egfx-browser--butler-dissolve-auto-groups nil)
        (unless (bound-and-true-p egfx-browser--switching-session)
          (egfx-browser--session-mark-dirty)))
    (dolist (b (egfx-browser--ordered-tabs))
      (let ((gid (or (buffer-local-value 'egfx-browser--group-id b) "")))
        (when (and (not (string-empty-p gid))
                   (not (egfx-browser--group-get gid)))
          (let* ((u (or (buffer-local-value 'egfx-browser--url b) ""))
                 (brand (cdr (egfx-browser--butler-brand-for-url u)))
                 (grp (list :group-id gid
                            :title (or brand "Group")
                            :color (egfx-browser--next-group-color gid)
                            :collapsed nil
                            :auto-created t)))
            (setq egfx-browser--tab-groups
                  (append egfx-browser--tab-groups (list grp))))))))
  (egfx-browser--butler-prune-empty-groups))

(defun egfx-browser--butler-reconcile-auto-stacks (&optional _trigger-buf parent-buf)
  "Bundle related unpinned tabs into colored stacks when auto-stacking is on."
  (when egfx-browser-auto-stack
    (let ((tabs (cl-remove-if
                 (lambda (b)
                   (or (buffer-local-value 'egfx-browser--pinned b)
                       (buffer-local-value 'egfx-browser--archived-earlier b)))
                 (egfx-browser--ordered-tabs)))
          (changed nil))
      ;; 1. Parent-lineage auto-stack: parent + >= threshold open children.
      (when (and (bufferp parent-buf)
                 (buffer-live-p parent-buf)
                 (not (buffer-local-value 'egfx-browser--pinned parent-buf))
                 (not (buffer-local-value 'egfx-browser--archived-earlier parent-buf)))
        (let* ((ptid (egfx-browser--ensure-tab-id parent-buf))
               (kids (cl-remove-if-not
                      (lambda (b)
                        (equal (buffer-local-value 'egfx-browser--parent-tab-id b) ptid))
                      tabs)))
          (when (>= (length kids) (max 1 (or egfx-browser-auto-stack-children-threshold 2)))
            (let* ((existing-gid (buffer-local-value 'egfx-browser--group-id parent-buf))
                   (grp (or (and (not (string-empty-p (or existing-gid "")))
                                 (egfx-browser--group-get existing-gid))
                            (let* ((pu (buffer-local-value 'egfx-browser--url parent-buf))
                                   (pt (string-trim (or (buffer-local-value 'egfx-browser--title parent-buf) "")))
                                   (lbl (or (cdr (egfx-browser--butler-brand-for-url pu))
                                            (and (not (string-empty-p pt))
                                                 (truncate-string-to-width pt 16 nil nil "…"))
                                            "Stack")))
                              (egfx-browser--butler-ensure-group lbl t))))
                   (gid (plist-get grp :group-id)))
              (dolist (b (cons parent-buf kids))
                (with-current-buffer b
                  (when (string-empty-p (or egfx-browser--group-id ""))
                    (setq egfx-browser--group-id gid
                          changed t))))))))
      ;; 2. Same-domain auto-stack: >= threshold non-manual tabs sharing a domain.
      (let ((by-domain (make-hash-table :test #'equal))
            (labels (make-hash-table :test #'equal)))
        (dolist (b tabs)
          (let* ((bgid (or (buffer-local-value 'egfx-browser--group-id b) ""))
                 (bgrp (and (not (string-empty-p bgid))
                            (egfx-browser--group-get bgid)))
                 (manual-p (and bgrp (not (plist-get bgrp :auto-created)))))
            (unless manual-p
              (let* ((u (buffer-local-value 'egfx-browser--url b))
                     (pair (egfx-browser--butler-brand-for-url u)))
                (when pair
                  (puthash (car pair) (cdr pair) labels)
                  (puthash (car pair) (append (gethash (car pair) by-domain) (list b))
                           by-domain))))))
        (maphash
         (lambda (dkey members)
           (when (>= (length members)
                     (max 2 (or egfx-browser-auto-stack-domain-threshold 3)))
             (let* ((existing-gid
                     (cl-some (lambda (b)
                                (let ((g (buffer-local-value 'egfx-browser--group-id b)))
                                  (and (stringp g) (not (string-empty-p g))
                                       (egfx-browser--group-get g) g)))
                              members))
                    (grp (or (and existing-gid (egfx-browser--group-get existing-gid))
                             (egfx-browser--butler-ensure-group
                              (gethash dkey labels "Group") t)))
                    (gid (plist-get grp :group-id)))
               (dolist (b members)
                 (with-current-buffer b
                   (when (string-empty-p (or egfx-browser--group-id ""))
                     (setq egfx-browser--group-id gid
                           changed t)))))))
         by-domain))
      (egfx-browser--butler-prune-empty-groups)
      (when changed
        (egfx-browser--session-mark-dirty)
        (egfx-browser--refresh-all-chrome))
      changed)))

(defun egfx-browser-group-list ()
  "Return active tab group plists enriched with member `:buffers' and `:count'."
  (egfx-browser--butler-prune-empty-groups)
  (let ((tabs (egfx-browser--ordered-tabs)))
    (mapcar
     (lambda (g)
       (let* ((gid (plist-get g :group-id))
              (members (cl-remove-if-not
                        (lambda (b)
                          (equal (buffer-local-value 'egfx-browser--group-id b) gid))
                        tabs)))
         (append (copy-sequence g)
                 (list :buffers members :count (length members)))))
     egfx-browser--tab-groups)))

(defun egfx-browser-group-create (title &optional buffers color)
  "Create a colored tab group TITLE containing BUFFERS (defaults to current tab)."
  (interactive
   (list (string-trim (read-string "New tab group title: "))
         (list (or (egfx-browser--active-browser-buffer) (current-buffer)))
         nil))
  (let* ((lbl (if (string-empty-p (string-trim (or title ""))) "Group" (string-trim title)))
         (targets (or buffers
                      (let ((b (egfx-browser--active-browser-buffer)))
                        (and b (list b)))))
         (grp (list :group-id (egfx-browser--store-gen-id "grp")
                    :title lbl
                    :color (or color (egfx-browser--next-group-color lbl))
                    :collapsed nil
                    :auto-created nil))
         (gid (plist-get grp :group-id)))
    (setq egfx-browser--tab-groups (append egfx-browser--tab-groups (list grp)))
    (dolist (b targets)
      (when (buffer-live-p b)
        (with-current-buffer b
          (setq egfx-browser--pinned nil
                egfx-browser--archived-earlier nil
                egfx-browser--group-id gid))))
    (egfx-browser--butler-prune-empty-groups)
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Created tab group \"%s\"" lbl))
    grp))

(defconst egfx-browser--group-color-choices
  '(("Amber (#e5c07b)" . "#e5c07b")
    ("Blue (#61afef)" . "#61afef")
    ("Green (#98c379)" . "#98c379")
    ("Purple (#c678dd)" . "#c678dd")
    ("Coral (#e06c75)" . "#e06c75")
    ("Cyan (#56b6c2)" . "#56b6c2"))
  "Curated named color swatches for tab groups.")

(defun egfx-browser--resolve-group-color (input)
  "Resolve swatch name or `#rrggbb' hex INPUT to a normalized hex color string."
  (let ((raw (string-trim (or input ""))))
    (or (cdr (assoc-string raw egfx-browser--group-color-choices t))
        (and (string-match "\\(#[0-9a-fA-F]\\{6\\}\\)" raw)
             (downcase (match-string 1 raw)))
        (user-error "Invalid group color %S (pick a swatch or #rrggbb hex)" input))))

(defun egfx-browser--read-group-alist (gs &optional include-new-p)
  "Build unique `(LABEL . VALUE)' alist from tab groups GS.
Returns unique display labels so callers pass pure string lists to
`completing-read' across vanilla Emacs, Ivy, Vertico, and Helm."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (g gs)
      (let* ((base (format "%s (%d)"
                           (or (plist-get g :title) "Group")
                           (or (plist-get g :count) 0)))
             (n (1+ (or (gethash base seen) 0)))
             (lbl (if (= n 1) base (format "%s <%d>" base n))))
        (puthash base n seen)
        (push (cons lbl (plist-get g :group-id)) out)))
    (setq out (nreverse out))
    (if include-new-p
        (append out (list (cons "+ Create New Group…" :new)))
      out)))

(defun egfx-browser--prompt-group-id (prompt &optional prefer-active-or-sole)
  "Prompt interactively for an active tab group ID using pure string completion.
When PREFER-ACTIVE-OR-SOLE is non-nil (and no `C-u' prefix arg), picks the
current tab's group or the sole active group without an extra prompt."
  (let ((gs (egfx-browser-group-list)))
    (unless gs (user-error "No active tab groups"))
    (let* ((abuf (or (egfx-browser--active-browser-buffer) (current-buffer)))
           (cur-gid (and (buffer-live-p abuf)
                         (with-current-buffer abuf
                           (and (derived-mode-p 'egfx-browser-mode)
                                (not (string-empty-p (or egfx-browser--group-id "")))
                                (egfx-browser--group-get egfx-browser--group-id)
                                egfx-browser--group-id)))))
      (cond
       ((and prefer-active-or-sole (not current-prefix-arg) cur-gid)
        cur-gid)
       ((and prefer-active-or-sole (not current-prefix-arg) (= (length gs) 1))
        (plist-get (car gs) :group-id))
       (t
        (let* ((by-lbl (egfx-browser--read-group-alist gs))
               (pick (completing-read prompt (mapcar #'car by-lbl) nil t)))
          (or (cdr (assoc pick by-lbl))
              (user-error "Unknown tab group: %s" pick))))))))

(defun egfx-browser-group-add-tab (&optional group-id buffer)
  "Add browser BUFFER (default active tab) to tab group GROUP-ID.
Interactively lets you pick an existing group or create a new group in one step."
  (interactive
   (let* ((buf (or (egfx-browser--active-browser-buffer) (current-buffer)))
          (gs (egfx-browser-group-list))
          (by-lbl (egfx-browser--read-group-alist gs t))
          (pick (if gs
                    (completing-read "Add tab to group: " (mapcar #'car by-lbl) nil t)
                  "+ Create New Group…"))
          (choice (cdr (assoc pick by-lbl))))
     (if (eq choice :new)
         (let ((ttl (string-trim (read-string "New tab group title: "))))
           (when (string-empty-p ttl)
             (user-error "Group title cannot be empty"))
           (list (list :create ttl) buf))
       (list choice buf))))
  (let ((buf (or buffer (egfx-browser--active-browser-buffer) (current-buffer))))
    (unless (and (bufferp buf) (buffer-live-p buf)
                 (with-current-buffer buf (derived-mode-p 'egfx-browser-mode)))
      (user-error "No active browser tab to add to group"))
    (if (and (consp group-id) (eq (car group-id) :create))
        (egfx-browser-group-create (cadr group-id) (list buf))
      (let ((grp (egfx-browser--group-get group-id)))
        (unless grp (user-error "Unknown tab group: %S" group-id))
        (with-current-buffer buf
          (setq egfx-browser--pinned nil
                egfx-browser--archived-earlier nil
                egfx-browser--group-id group-id))
        (egfx-browser--butler-prune-empty-groups)
        (egfx-browser--session-mark-dirty t)
        (egfx-browser--refresh-all-chrome)
        (when (called-interactively-p 'any)
          (egfx-browser--notify "Added tab to group \"%s\"" (plist-get grp :title)))
        grp))))

(defun egfx-browser-group-remove-tab (&optional buffer)
  "Remove browser BUFFER (default active tab) from its tab group."
  (interactive)
  (let ((buf (or buffer (egfx-browser--active-browser-buffer) (current-buffer))))
    (unless (and (bufferp buf) (buffer-live-p buf)
                 (with-current-buffer buf (derived-mode-p 'egfx-browser-mode)))
      (user-error "No active browser tab"))
    (let* ((gid (or (buffer-local-value 'egfx-browser--group-id buf) ""))
           (grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid))))
      (when (string-empty-p gid)
        (user-error "Current tab is not in a group"))
      (with-current-buffer buf
        (setq egfx-browser--group-id ""))
      (egfx-browser--butler-prune-empty-groups)
      (egfx-browser--session-mark-dirty t)
      (egfx-browser--refresh-all-chrome)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Removed tab from group \"%s\""
                              (or (and grp (plist-get grp :title)) gid)))
      t)))

(defun egfx-browser-group-set-color (group-id color)
  "Set accent color of tab group GROUP-ID to COLOR (swatch name or `#rrggbb')."
  (interactive
   (let* ((gid (egfx-browser--prompt-group-id "Change color of group: " t))
          (pick (completing-read "Group color (or #rrggbb hex): "
                                 (mapcar #'car egfx-browser--group-color-choices)
                                 nil nil)))
     (list gid pick)))
  (let* ((grp (egfx-browser--group-get group-id))
         (_ (unless grp (user-error "Unknown tab group: %S" group-id)))
         (hex (egfx-browser--resolve-group-color color)))
    (plist-put grp :color hex)
    (plist-put grp :auto-created nil)
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Updated color for group \"%s\" -> %s"
                            (plist-get grp :title) hex))
    hex))

(defun egfx-browser-group-new-tab (group-id &optional url)
  "Open a new browser tab inside tab group GROUP-ID (or `egfx-browser-home-url')."
  (interactive
   (list (egfx-browser--prompt-group-id "New tab in group: " t) nil))
  (let* ((grp (egfx-browser--group-get group-id))
         (_ (unless grp (user-error "Unknown tab group: %S" group-id)))
         (target-url (or (and (stringp url) (not (string-empty-p (string-trim url))) url)
                         (bound-and-true-p egfx-browser-home-url)
                         "about:start"))
         (buf (egfx-browser--open-with-options target-url)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq egfx-browser--pinned nil
              egfx-browser--archived-earlier nil
              egfx-browser--group-id group-id))
      (plist-put grp :collapsed nil)
      (egfx-browser--session-mark-dirty t)
      (egfx-browser--refresh-all-chrome))
    buf))

(defun egfx-browser-group-toggle-collapse (group-id)
  "Toggle collapsed state of tab group GROUP-ID and return new boolean state."
  (interactive
   (list (egfx-browser--prompt-group-id "Toggle group collapse: " t)))
  (let ((grp (egfx-browser--group-get group-id)))
    (unless grp (user-error "Unknown tab group: %S" group-id))
    (let ((next (not (plist-get grp :collapsed))))
      (plist-put grp :collapsed next)
      (egfx-browser--session-mark-dirty)
      (egfx-browser--refresh-all-chrome)
      next)))

(defun egfx-browser-group-rename (group-id new-title)
  "Rename tab group GROUP-ID to NEW-TITLE."
  (interactive
   (let* ((gid (egfx-browser--prompt-group-id "Rename group: " t))
          (cur-ttl (or (plist-get (egfx-browser--group-get gid) :title) ""))
          (nt (read-string "New group title: " cur-ttl)))
     (list gid nt)))
  (let ((grp (egfx-browser--group-get group-id)))
    (unless grp (user-error "Unknown tab group: %S" group-id))
    (let ((clean (string-trim (or new-title ""))))
      (when (string-empty-p clean)
        (user-error "Group title cannot be empty"))
      (plist-put grp :title clean)
      (plist-put grp :auto-created nil)
      (egfx-browser--session-mark-dirty t)
      (egfx-browser--refresh-all-chrome)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Renamed tab group to \"%s\"" clean))
      clean)))

(defun egfx-browser-group-ungroup (group-id)
  "Dissolve tab group GROUP-ID while keeping all its member tabs open."
  (interactive
   (list (egfx-browser--prompt-group-id "Ungroup: " t)))
  (dolist (b (egfx-browser--ordered-tabs t))
    (when (equal (buffer-local-value 'egfx-browser--group-id b) group-id)
      (with-current-buffer b
        (setq egfx-browser--group-id ""))))
  (setq egfx-browser--tab-groups
        (cl-remove-if (lambda (g) (equal (plist-get g :group-id) group-id))
                      egfx-browser--tab-groups))
  (egfx-browser--session-mark-dirty t)
  (egfx-browser--refresh-all-chrome)
  (when (called-interactively-p 'any)
    (egfx-browser--notify "Ungrouped tabs"))
  t)

(defun egfx-browser-group-close (group-id)
  "Close all member tabs of GROUP-ID and remove the group."
  (interactive
   (list (egfx-browser--prompt-group-id "Close tab group: " nil)))
  (let ((members (cl-remove-if-not
                  (lambda (b)
                    (equal (buffer-local-value 'egfx-browser--group-id b) group-id))
                  (egfx-browser--ordered-tabs t))))
    (dolist (b members)
      (when (buffer-live-p b)
        (egfx-browser--close-buffer b)))
    (setq egfx-browser--tab-groups
          (cl-remove-if (lambda (g) (equal (plist-get g :group-id) group-id))
                        egfx-browser--tab-groups))
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    (length members)))

(defun egfx-browser-group-archive-to-bookmarks (group-id &optional folder)
  "Archive all tabs in GROUP-ID into hierarchical bookmark FOLDER and close them.
FOLDER defaults to `\"Archived/<Group Title>\"'.  Returns saved bookmark count."
  (interactive
   (let* ((gid (egfx-browser--prompt-group-id "Archive group to bookmark folder: " t))
          (cur-ttl (or (plist-get (egfx-browser--group-get gid) :title) "Group"))
          (def-fld (format "Archived/%s" cur-ttl))
          (fld (read-string "Target bookmark folder path: " def-fld)))
     (list gid fld)))
  (let* ((grp (egfx-browser--group-get group-id))
         (_ (unless grp (user-error "Unknown tab group: %S" group-id)))
         (ttl (or (plist-get grp :title) "Group"))
         (dest (egfx-browser--store-normalize-folder
                (if (and (stringp folder) (not (string-empty-p (string-trim folder))))
                    folder
                  (format "Archived/%s" ttl))))
         (members (cl-remove-if-not
                   (lambda (b)
                     (equal (buffer-local-value 'egfx-browser--group-id b) group-id))
                   (egfx-browser--ordered-tabs t)))
         (saved 0))
    (dolist (b members)
      (when (buffer-live-p b)
        (let* ((st (egfx-browser--tabs-buffer-snapshot b))
               (u (or (plist-get st :url) ""))
               (t0 (or (plist-get st :title) "")))
          (when (and (not (plist-get st :private))
                     (not (string-empty-p u))
                     (not (string-prefix-p "about:" u)))
            (egfx-browser-bookmark-add u (if (string-empty-p t0) u t0) dest "" "")
            (cl-incf saved)))))
    (egfx-browser-group-close group-id)
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Archived group \"%s\" (%d tab%s) -> bookmark folder \"%s\""
                            ttl saved (if (= saved 1) "" "s") dest))
    saved))

(defun egfx-browser--open-folder-entries-as-group (title bookmarks)
  "Open BOOKMARKS list as a live colored tab group titled TITLE."
  (let* ((grp (egfx-browser-group-create title nil))
         (gid (plist-get grp :group-id))
         (opened nil)
         (first t))
    (dolist (bm bookmarks)
      (let ((u (plist-get bm :url)))
        (when (and (stringp u) (not (string-empty-p u)))
          (let ((buf (egfx-browser--open-with-options u :background (not first))))
            (setq first nil)
            (when (buffer-live-p buf)
              (with-current-buffer buf
                (setq egfx-browser--group-id gid
                      egfx-browser--pinned nil
                      egfx-browser--archived-earlier nil))
              (push buf opened))))))
    (egfx-browser--butler-prune-empty-groups)
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    (nreverse opened)))

(defun egfx-browser-pinned-reset (&optional buffer)
  "Navigate pinned BUFFER (default current) back to its anchored home URL."
  (interactive)
  (let ((buf (or buffer (egfx-browser--active-browser-buffer) (current-buffer))))
    (unless (buffer-live-p buf)
      (user-error "Browser buffer is not live"))
    (with-current-buffer buf
      (unless egfx-browser--pinned
        (user-error "Current tab is not pinned"))
      (let ((home (string-trim (or egfx-browser--pinned-home-url ""))))
        (when (string-empty-p home)
          (setq home (or egfx-browser--url "")
                egfx-browser--pinned-home-url home))
        (unless (equal home egfx-browser--url)
          (egfx-browser-goto home))
        home))))

(defun egfx-browser-earlier-archive (&optional buffer)
  "Move unpinned BUFFER (default current) into the `Earlier' drawer immediately."
  (interactive)
  (let ((buf (or buffer (egfx-browser--active-browser-buffer) (current-buffer))))
    (unless (buffer-live-p buf)
      (user-error "Browser buffer is not live"))
    (with-current-buffer buf
      (when egfx-browser--pinned
        (user-error "Pinned Dock tabs cannot be moved to `Earlier'"))
      (let* ((active-tabs (egfx-browser--ordered-tabs))
             (idx (cl-position buf active-tabs))
             (rest (delq buf (copy-sequence active-tabs)))
             (next (and rest (nth (min (or idx 0) (1- (length rest))) rest))))
        (when (and next (buffer-live-p next))
          (dolist (w (get-buffer-window-list buf nil t))
            (when (window-live-p w)
              (set-window-buffer w next))))
        (when (egfx-browser--canvas-of buf)
          (egfx-browser--suspend-buffer buf))
        (setq egfx-browser--archived-earlier t)))
    (egfx-browser--butler-prune-empty-groups)
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    buf))

(defun egfx-browser-earlier-restore (buffer)
  "Restore BUFFER from the `Earlier' drawer into the active tab workspace."
  (interactive
   (let ((ebufs (egfx-browser--earlier-tabs)))
     (unless ebufs (user-error "No tabs in `Earlier' drawer"))
     (let* ((by-lbl (mapcar (lambda (b)
                              (cons (or (and (not (string-empty-p (buffer-local-value 'egfx-browser--title b)))
                                             (buffer-local-value 'egfx-browser--title b))
                                        (buffer-local-value 'egfx-browser--url b)
                                        (buffer-name b))
                                    b))
                            ebufs)))
       (list (cdr (assoc (completing-read "Restore from Earlier: "
                                          (mapcar #'car by-lbl) nil t)
                         by-lbl))))))
  (when (buffer-live-p buffer)
    (egfx-browser--switch-browser-window-to buffer)))

(defun egfx-browser-earlier-clear ()
  "Close all tabs currently folded into the `Earlier' auto-archive drawer."
  (interactive)
  (let ((ebufs (copy-sequence (egfx-browser--earlier-tabs)))
        (count 0))
    (dolist (b ebufs)
      (when (buffer-live-p b)
        (kill-buffer b)
        (cl-incf count)))
    (when (> count 0)
      (egfx-browser--session-mark-dirty t)
      (egfx-browser--refresh-all-chrome))
    (when (called-interactively-p 'any)
      (message "Cleared %d tab(s) from Earlier drawer" count))
    count))

;; ---------------------------------------------------------------------------
;; Public Tab & Session Commands
;; ---------------------------------------------------------------------------

(defconst egfx-browser--chrome-layout-descriptions
  '(("topbar"  . "Single-row uniform top tab bar (double-click active tab or F6 for inline URL)")
    ("classic" . "Classic 2-row Chrome/Edge tab strip + persistent inline address bar")
    ("sidebar" . "Collapsible full-height vertical sidebar open by default")
    ("minimal" . "Minimal single-row address bar only (use Emacs tab-bar or V)"))
  "Ordered alist of canonical chrome layout names and descriptions.")

(defun egfx-browser-chrome-layout-set (layout)
  "Switch `egfx-browser-chrome-layout' live to LAYOUT.
LAYOUT is one of `topbar', `classic', `sidebar', or `minimal'."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (let* ((cur (symbol-name (egfx-browser--effective-chrome-layout)))
            (cands (mapcar #'car egfx-browser--chrome-layout-descriptions))
            (table
             (lambda (str pred action)
               (if (eq action 'metadata)
                   `(metadata
                     (display-sort-function . identity)
                     (cycle-sort-function . identity)
                     (annotation-function
                      . ,(lambda (cand)
                           (let ((desc (cdr (assoc cand egfx-browser--chrome-layout-descriptions))))
                             (format "  %s%s"
                                     (or desc "")
                                     (if (string= cand cur) " [current]" ""))))))
                 (complete-with-action action cands str pred)))))
       (list (intern
              (completing-read
               (format "Browser chrome layout (current: %s): " cur)
               table nil t nil nil cur))))))
  (unless (memq layout '(topbar classic sidebar minimal))
    (user-error "Unknown chrome layout: %S (expected topbar, classic, sidebar, or minimal)" layout))
  (let ((saved (egfx-browser--pref-set 'egfx-browser-chrome-layout layout))
        (leg (pcase layout ('sidebar 'sidebar) ('minimal 'none) (_ 'compact))))
    (setq egfx-browser-tab-style leg)
    (when (boundp 'egfx-browser--shell-sidebar-expanded)
      (setq egfx-browser--shell-sidebar-expanded (eq layout 'sidebar)))
    (when (egfx-browser--popover-live-p)
      (egfx-browser--popover-close))
    (when (and (not (eq layout 'sidebar)) (egfx-browser--sidebar-open-p))
      (egfx-browser--tabs-quit-sidebar))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Browser chrome layout set to %s [%s]"
                            layout (if saved "saved" "session only")))
    layout))

(defconst egfx-browser--tab-style-descriptions
  '(("compact" . "Safari compact single-bar (legacy alias for topbar)")
    ("fixed"   . "Fixed-width single-bar tabs (legacy alias for topbar)")
    ("sidebar" . "Vertical sidebar open by default (legacy alias for sidebar)")
    ("popover" . "Minimal bar + floating tab card (legacy alias for minimal)")
    ("none"    . "Minimal single-row address bar only (legacy alias for minimal)"))
  "Ordered alist of legacy tab UI style names and descriptions.")

(defun egfx-browser-tab-style-set (style)
  "Obsolete compatibility command; prefer `egfx-browser-chrome-layout-set'.
Switch `egfx-browser-tab-style' live to STYLE across all open tabs."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (let* ((cur (symbol-name egfx-browser-tab-style))
            (cands (mapcar #'car egfx-browser--tab-style-descriptions))
            (table
             (lambda (str pred action)
               (if (eq action 'metadata)
                   `(metadata
                     (display-sort-function . identity)
                     (cycle-sort-function . identity)
                     (annotation-function
                      . ,(lambda (cand)
                           (let ((desc (cdr (assoc cand egfx-browser--tab-style-descriptions))))
                             (format "  %s%s"
                                     (or desc "")
                                     (if (string= cand cur) " [current]" ""))))))
                 (complete-with-action action cands str pred)))))
       (list (intern
              (completing-read
               (format "Browser tab style (current: %s): " cur)
               table nil t nil nil cur))))))
  (unless (memq style '(compact fixed sidebar popover none))
    (user-error "Unknown tab style: %S (expected compact, fixed, sidebar, popover, or none)" style))
  (let ((saved (egfx-browser--pref-set 'egfx-browser-tab-style style))
        (lay (egfx-browser--chrome-layout-from-legacy style)))
    (setq egfx-browser-chrome-layout lay)
    (when (boundp 'egfx-browser--shell-sidebar-expanded)
      (setq egfx-browser--shell-sidebar-expanded (eq lay 'sidebar)))
    (when (egfx-browser--popover-live-p)
      (egfx-browser--popover-close))
    (when (and (not (eq style 'sidebar)) (egfx-browser--sidebar-open-p))
      (egfx-browser--tabs-quit-sidebar))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Browser tab style set to %s [%s]"
                            style (if saved "saved" "session only")))
    style))
(make-obsolete 'egfx-browser-tab-style-set 'egfx-browser-chrome-layout-set "0.8.0")

(defun egfx-browser--sanitize-buffer-group-id (buf)
  "Clear `egfx-browser--group-id' in BUF if its group is missing or disabled."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((gid (or egfx-browser--group-id ""))
             (grp (and (not (string-empty-p gid))
                       (egfx-browser--group-get gid))))
        (when (and (not (string-empty-p gid))
                   (or (null grp)
                       (and (not egfx-browser-auto-stack)
                            (plist-get grp :auto-created))))
          (setq egfx-browser--group-id ""))))))

(defun egfx-browser-undo-close ()
  "Reopen the most recently closed `egfx-browser' tab and return its buffer."
  (interactive)
  (unless egfx-browser--closed-tabs
    (user-error "No recently closed browser tabs"))
  (let* ((entry (pop egfx-browser--closed-tabs))
         (buf (egfx-browser--open-restored-tab entry nil)))
    (egfx-browser--sanitize-buffer-group-id buf)
    (egfx-browser--tabs-refresh-buffer)
    (when (called-interactively-p 'any)
      (message "Reopened tab: %s" (or (plist-get entry :title) (plist-get entry :url))))
    buf))

(defun egfx-browser-duplicate ()
  "Duplicate the current `egfx-browser' page into a new browser buffer."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((entry (egfx-browser--buffer-session-entry (current-buffer) t))
         (copy (copy-sequence entry)))
    (plist-put copy :tab-id nil)
    (plist-put copy :pinned nil)
    (let ((buf (egfx-browser--open-restored-tab copy nil)))
      (egfx-browser--sanitize-buffer-group-id buf)
      (egfx-browser--tabs-refresh-buffer)
      buf)))

(defun egfx-browser-toggle-pin ()
  "Toggle pinned status for the current `egfx-browser' buffer.
Pinned buffers are preserved by `egfx-browser-close-all' unless forced."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((pinned (egfx-browser--toggle-pin-buffer (current-buffer))))
    (egfx-browser--tabs-refresh-buffer)
    (when (called-interactively-p 'any)
      (message "Browser tab %s" (if pinned "pinned" "unpinned")))
    pinned))

(defun egfx-browser-suspend (&optional buffer)
  "Suspend BUFFER (defaults to current) by releasing its native WebView.
The buffer keeps its URL, title, zoom, and scroll offset and remounts
automatically when next displayed or reloaded."
  (interactive)
  (let ((buf (or buffer (current-buffer))))
    (unless (buffer-live-p buf)
      (user-error "Browser buffer is not live"))
    (with-current-buffer buf
      (egfx-browser--ensure-buffer))
    (let ((ok (egfx-browser--suspend-buffer buf)))
      (egfx-browser--tabs-refresh-buffer)
      (when (called-interactively-p 'any)
        (message "Suspended browser tab: %s" (buffer-name buf)))
      ok)))

(defun egfx-browser-tabs ()
  "Open or toggle the browser tabs UI (EGAF Omni-Switcher or sidebar)."
  (interactive)
  (cond
   ((and (called-interactively-p 'any)
         (fboundp 'egfx-browser--shell-active-p)
         (egfx-browser--shell-active-p))
    (egfx-browser--shell-sidebar-toggle t))
   ((and (called-interactively-p 'any)
         (display-graphic-p)
         (memq egfx-browser-tab-style '(popover compact fixed)))
    (call-interactively #'egfx-browser-tabs-popover))
   (t
    (if (and (called-interactively-p 'any) (egfx-browser--sidebar-open-p))
        (egfx-browser--tabs-quit-sidebar)
      (egfx-browser-sidebar-toggle t)))))

(defun egfx-browser-tab-next ()
  "Switch to the next open `egfx-browser' tab in visual tab order."
  (interactive)
  (let* ((tabs (egfx-browser--ordered-tabs))
         (n (length tabs)))
    (cond
     ((<= n 1)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Only one browser tab open"))
      (car tabs))
     (t
      (let* ((cur (egfx-browser--active-browser-buffer))
             (idx (or (cl-position cur tabs) -1))
             (target (nth (mod (1+ idx) n) tabs)))
        (egfx-browser--switch-browser-window-to target))))))

(defun egfx-browser-tab-previous ()
  "Switch to the previous open `egfx-browser' tab in visual tab order."
  (interactive)
  (let* ((tabs (egfx-browser--ordered-tabs))
         (n (length tabs)))
    (cond
     ((<= n 1)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Only one browser tab open"))
      (car tabs))
     (t
      (let* ((cur (egfx-browser--active-browser-buffer))
             (idx (or (cl-position cur tabs) 0))
             (target (nth (mod (1- idx) n) tabs)))
        (egfx-browser--switch-browser-window-to target))))))

(defun egfx-browser-tab-select (index)
  "Switch to open `egfx-browser' tab at 1-based INDEX (9 jumps to last tab)."
  (interactive "nSwitch to tab number (1-9): ")
  (let* ((tabs (egfx-browser--ordered-tabs))
         (n (length tabs)))
    (unless (> n 0)
      (user-error "No open egfx-browser tabs"))
    (let* ((pos (if (and (= index 9) (> n 9))
                    (1- n)
                  (1- (max 1 (min index n)))))
           (target (nth pos tabs)))
      (egfx-browser--switch-browser-window-to target))))

(defun egfx-browser-tab-previous-visited ()
  "Switch to the most recently visited other `egfx-browser' tab."
  (interactive)
  (let* ((cur (egfx-browser--active-browser-buffer))
         (mru (and (fboundp 'egfx-browser--all-buffers)
                   (egfx-browser--all-buffers)))
         (target (cl-find-if (lambda (b) (and (buffer-live-p b) (not (eq b cur)))) mru)))
    (if target
        (egfx-browser--switch-browser-window-to target)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "No previously visited browser tab"))
      nil)))

(defun egfx-browser-switch-tab ()
  "Switch to an open `egfx-browser' buffer via Browser Hub or `completing-read'."
  (interactive)
  (let ((bufs (egfx-browser--ordered-tabs)))
    (unless bufs
      (user-error "No open egfx-browser buffers"))
    (if (and (not noninteractive)
             (not current-prefix-arg)
             (fboundp 'egfx-browser--shell-active-p)
             (egfx-browser--shell-active-p)
             (fboundp 'egfx-browser--hub-egaf-open))
        (egfx-browser--hub-egaf-open 'tabs)
      (let ((cur (egfx-browser--active-browser-buffer))
          (table (make-hash-table :test #'equal))
          (annos (make-hash-table :test #'equal))
          (counts (make-hash-table :test #'equal))
          (cands nil))
      (dolist (b bufs)
        (let* ((st (egfx-browser--tabs-buffer-snapshot b))
               (ttl (or (plist-get st :title) ""))
               (url (or (plist-get st :url) ""))
               (base (format "%s  %s" (if (string-empty-p ttl) (buffer-name b) ttl) url))
               (n (1+ (or (gethash base counts) 0)))
               (label (if (= n 1) base (format "%s <%d>" base n)))
               (tags (delq nil
                           (list (when (plist-get st :pinned) "[PIN]")
                                 (when (plist-get st :private) "[PRIV]")
                                 (when (plist-get st :suspended) "[SUSP]")
                                 (when (plist-get st :playing-audio) "[♪]")
                                 (when (eq b cur) "[current]")))))
          (puthash base n counts)
          (puthash label b table)
          (when tags
            (puthash label (concat "  " (string-join tags " ")) annos))
          (push label cands)))
      (let* ((ordered (nreverse cands))
             (coll (lambda (str pred action)
                     (if (eq action 'metadata)
                         `(metadata
                           (display-sort-function . identity)
                           (cycle-sort-function . identity)
                           (annotation-function
                            . ,(lambda (cand) (or (gethash cand annos) ""))))
                       (complete-with-action action ordered str pred))))
             (pick (completing-read "Switch browser tab: " coll nil t))
             (target (gethash pick table)))
        (when (buffer-live-p target)
          (egfx-browser--switch-browser-window-to target)))))))

(defun egfx-browser-tab-switch-at-point ()
  "Switch to the browser buffer on the current line in `*Browser Tabs*'."
  (interactive)
  (let ((buf (egfx-browser--tabs-buffer-at-point)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (egfx-browser--switch-browser-window-to buf)))

(defun egfx-browser-tab-suspend-at-point ()
  "Suspend the browser tab on the current line in `*Browser Tabs*'."
  (interactive)
  (let ((buf (egfx-browser--tabs-buffer-at-point)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (egfx-browser-suspend buf)))

(defun egfx-browser-tab-pin-at-point ()
  "Toggle pinned state for the browser tab on the current line."
  (interactive)
  (let ((buf (egfx-browser--tabs-buffer-at-point)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (egfx-browser--toggle-pin-buffer buf)
    (egfx-browser--tabs-refresh-buffer)))

(defun egfx-browser-tab-mute-at-point ()
  "Toggle audio mute for the browser tab on the current line."
  (interactive)
  (let ((buf (egfx-browser--tabs-buffer-at-point)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (with-current-buffer buf
      (egfx-browser-toggle-mute))
    (egfx-browser--tabs-refresh-buffer)))

(defun egfx-browser-tab-close-at-point (&optional force)
  "Close the browser tab on the current line in `*Browser Tabs*'.
Prompts before closing a pinned tab unless FORCE (`C-u') is non-nil."
  (interactive "P")
  (let ((buf (egfx-browser--tabs-buffer-at-point)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (when (and (buffer-local-value 'egfx-browser--pinned buf)
               (not force)
               (called-interactively-p 'any)
               (not (y-or-n-p (format "Close pinned tab %s? " (buffer-name buf)))))
      (user-error "Pinned tab kept open"))
    (egfx-browser--close-buffer buf)
    (egfx-browser--tabs-refresh-buffer)))

(defun egfx-browser-session-save (&optional name)
  "Save open local `egfx-browser' tabs under session NAME (default \"default\").
Remote host workspaces (`remote:*') sync automatically and are isolated from
manual local snapshots.  Return the number of saved tabs."
  (interactive
   (list (let ((s (read-string "Save session name (default \"default\"): "
                               nil nil "default")))
           (if (string-empty-p (string-trim s)) "default" (string-trim s)))))
  (let* ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default"))
         (cur-sid (egfx-browser--active-session))
         (cur (egfx-browser--active-browser-buffer))
         (bufs (egfx-browser--ordered-tabs))
         (entries nil))
    (when (egfx-browser--store-remote-session-p sname)
      (user-error "Cannot save manually into remote workspace \"%s\"; remote sessions sync automatically"
                  sname))
    (when (egfx-browser--store-remote-session-p cur-sid)
      (user-error "Remote workspace \"%s\" syncs automatically; switch to a local session before saving a local snapshot"
                  cur-sid))
    (dolist (b bufs)
      (let ((e (egfx-browser--buffer-session-entry b (eq b cur))))
        (when (and (not (plist-get e :private))
                   (not (egfx-browser--store-remote-profile-p (plist-get e :profile)))
                   (stringp (plist-get e :url))
                   (not (string-empty-p (plist-get e :url)))
                   (not (string= (plist-get e :url) "about:blank"))
                   (not (and (fboundp 'egfx-browser--start-page-url-p)
                             (egfx-browser--start-page-url-p (plist-get e :url)))))
          (push e entries))))
    (let ((n (egfx-browser--store-session-save sname (nreverse entries))))
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Saved %d browser tab(s) to session \"%s\"" n sname))
      n)))

(defun egfx-browser--restore-session-entries (entries &optional background-only skip-existing)
  "Restore saved session ENTRIES as `egfx-browser' buffers.
When BACKGROUND-ONLY is non-nil, mount every restored tab lazily in the
background without replacing the currently active tab.  When SKIP-EXISTING is
non-nil, skip entries whose URL is already open in a live non-private tab."
  (setq egfx-browser--startup-session-checked t)
  (when (if (fboundp 'egfx-browser--session-toast-active-p)
            (egfx-browser--session-toast-active-p)
          (egfx-browser--session-toast-live-p))
    (egfx-browser--session-toast-close t))
  (let ((existing (make-hash-table :test #'equal)))
    (when (and skip-existing (fboundp 'egfx-browser--all-buffers))
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (not (buffer-local-value 'egfx-browser--private b)))
          (let ((u (buffer-local-value 'egfx-browser--url b)))
            (when (and (stringp u) (not (string-empty-p u)))
              (puthash u t existing))))))
    (let* ((scoped (egfx-browser--store-filter-entries-for-session
                    (egfx-browser--active-session) entries))
           (filtered
            (if skip-existing
                (cl-remove-if
                 (lambda (e)
                   (let* ((raw (plist-get e :url))
                          (norm (if (fboundp 'egfx-browser--normalize-target)
                                    (egfx-browser--normalize-target raw)
                                  raw)))
                     (or (gethash raw existing) (gethash norm existing))))
                 scoped)
              scoped))
           (active-entry (unless background-only
                           (or (cl-find-if (lambda (e) (plist-get e :active)) filtered)
                               (car (last filtered)))))
           (restored nil))
      (dolist (e filtered)
        (let* ((is-active (and (not background-only) (eq e active-entry)))
               (buf (egfx-browser--open-restored-tab e (not is-active))))
          (when (buffer-live-p buf)
            (push buf restored))))
      (egfx-browser--butler-hydrate-groups (egfx-browser--active-session))
      (egfx-browser--refresh-all-chrome)
      (egfx-browser--tabs-refresh-buffer)
      (nreverse restored))))

(defun egfx-browser-session-restore (&optional name)
  "Restore saved local session NAME (default \"default\") with strict isolation.
When NAME matches the active session, restores any unopened saved tabs lazily
\(closing a sole empty `about:start' tab).  When NAME names a different local
session, performs an isolated workspace switch (`egfx-browser-session-switch')
so tabs from different sessions never mix or overwrite each other.
Remote host workspaces (`remote:*') are excluded and must be entered via
`egfx-browser-remote-connect' (`M c') or `egfx-browser-session-switch' (`M S').
When only a single saved local session exists and no prefix argument is
supplied, restores it immediately without prompting.
Returns the list of restored buffers."
  (interactive
   (let ((names (egfx-browser--store-session-names)))
     (unless names
       (user-error "No saved local browser sessions"))
     (let* ((cur (egfx-browser--active-session))
            (def (cond ((member cur names) cur)
                       ((member "default" names) "default")
                       (t (car names)))))
       (list (if (and (= (length names) 1) (not current-prefix-arg))
                 def
               (completing-read (format "Restore local session [%s]: " def)
                                names nil t nil nil def))))))
  (let* ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default")))
    (when (egfx-browser--store-remote-session-p sname)
      (user-error "Remote workspace \"%s\" is isolated; use `egfx-browser-remote-connect' (M c) or `egfx-browser-session-switch' (M S)"
                  sname))
    (let ((entries (egfx-browser--store-session-load sname)))
      (unless entries
        (user-error "No saved browser session named \"%s\"" sname))
      (let ((cur-sid (egfx-browser--active-session)))
        (if (not (equal sname cur-sid))
            (let ((restored (egfx-browser-session-switch sname)))
              (when (called-interactively-p 'any)
                (egfx-browser--notify "Switched to Space \"%s\" (%d tab%s)"
                                      sname (length restored)
                                      (if (= (length restored) 1) "" "s")))
              restored)
          (egfx-browser--active-session t)
          (let* ((live-before (and (fboundp 'egfx-browser--all-buffers)
                                   (egfx-browser--all-buffers)))
                 (sole-start-buf
                  (when (and (= (length live-before) 1)
                             (buffer-live-p (car live-before))
                             (fboundp 'egfx-browser--start-page-url-p)
                             (egfx-browser--start-page-url-p
                              (buffer-local-value 'egfx-browser--url (car live-before))))
                    (car live-before)))
                 (has-real-tabs
                  (cl-some
                   (lambda (b)
                     (and (buffer-live-p b)
                          (not (buffer-local-value 'egfx-browser--private b))
                          (let ((u (buffer-local-value 'egfx-browser--url b)))
                            (and (stringp u)
                                 (not (string-empty-p u))
                                 (not (string= u "about:blank"))
                                 (not (and (fboundp 'egfx-browser--start-page-url-p)
                                           (egfx-browser--start-page-url-p u)))))))
                   live-before))
                 (restored (egfx-browser--restore-session-entries
                            entries has-real-tabs has-real-tabs)))
            (when (and restored (buffer-live-p sole-start-buf))
              (egfx-browser--close-buffer sole-start-buf))
            (when (fboundp 'egfx-browser--start-page-refresh-all)
              (egfx-browser--start-page-refresh-all))
            (when (called-interactively-p 'any)
              (if restored
                  (egfx-browser--notify "Restored %d tab(s) from session \"%s\" (lazy background)"
                                        (length restored) sname)
                (egfx-browser--notify "All tabs from session \"%s\" are already open" sname)))
            restored))))))

(defun egfx-browser-session-list ()
  "Return the list of saved local session names."
  (interactive)
  (let ((names (egfx-browser--store-session-names)))
    (when (called-interactively-p 'any)
      (message "Saved local sessions: %s" (if names (string-join names ", ") "(none)")))
    names))

(defun egfx-browser-session-delete (name)
  "Delete saved browser session / Space NAME and dispose any warm tabs in it."
  (interactive
   (let ((names (egfx-browser--store-session-names)))
     (unless names
       (user-error "No saved local browser sessions"))
     (let ((pick (completing-read "Delete local session: " names nil t nil nil (car names))))
       (when (string-empty-p (string-trim (or pick "")))
         (user-error "Session deletion canceled"))
       (unless (y-or-n-p (format "Delete saved session \"%s\"? " pick))
         (user-error "Session deletion canceled"))
       (list pick))))
  (when (string-empty-p (string-trim (or name "")))
    (user-error "Session name cannot be empty"))
  (let ((was-active (equal name (bound-and-true-p egfx-browser--active-session-id))))
    ;; Dispose any warm live buffers owned by the deleted Space.
    (when (fboundp 'egfx-browser--all-buffers)
      (let ((egfx-browser--switching-session t))
        (dolist (b (copy-sequence (egfx-browser--all-buffers t)))
          (when (and (buffer-live-p b)
                     (not (buffer-local-value 'egfx-browser--private b))
                     (equal (buffer-local-value 'egfx-browser--space-id b) name))
            (kill-buffer b)))))
    (when (boundp 'egfx-browser--space-last-buffer)
      (remhash name egfx-browser--space-last-buffer))
    (when (boundp 'egfx-browser--space-groups-cache)
      (remhash name egfx-browser--space-groups-cache))
    (when (boundp 'egfx-browser--space-split-secondary)
      (remhash name egfx-browser--space-split-secondary))
    (egfx-browser--store-session-delete name)
    (when (and was-active (not (equal name "default")))
      (egfx-browser-session-switch "default"))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Deleted Space \"%s\"" name))
    t))

(defun egfx-browser--on-first-tab-opened (buf)
  "Trigger one-shot startup session restore handling when first tab BUF opens.
Runs regardless of entry point (`egfx-browser-open', bookmarks, `browse-url',
or local files): in `ask' mode shows a non-blocking top-right popup offering
to restore the active session; in `auto' mode restores saved tabs lazily in
the background while keeping BUF active."
  (when (and (not egfx-browser--startup-session-checked)
             (not noninteractive)
             egfx-browser-restore-session-on-startup)
    (egfx-browser--prefs-ensure-hydrated)
    (setq egfx-browser--startup-session-checked t)
    (let* ((sid (egfx-browser--active-session t))
           (entries (ignore-errors (egfx-browser--store-session-load sid))))
      (egfx-browser--drain-offline-queue sid)
      (when (consp entries)
        (pcase egfx-browser-restore-session-on-startup
          ('auto
           (let ((restored (egfx-browser--restore-session-entries entries t t)))
             (when restored
               (message "Restored %d tab(s) from session \"%s\" (lazy background)"
                        (length restored) sid))
             (egfx-browser--session-mark-dirty t)
             restored))
          ('ask
           (unless (and (display-graphic-p)
                        (buffer-live-p buf)
                        (fboundp 'egfx-browser--start-page-url-p)
                        (egfx-browser--start-page-url-p
                         (buffer-local-value 'egfx-browser--url buf)))
             (let* ((saved entries)
                    (show-fn
                     (lambda ()
                       (if (and (buffer-live-p buf)
                                (fboundp 'egfx-browser--all-buffers)
                                (egfx-browser--all-buffers))
                           (let* ((anchor (or (get-buffer-window buf)
                                              (egfx-browser--target-browser-window)
                                              (selected-window)))
                                  (shown
                                   (egfx-browser--popup-show-session-toast
                                    (length saved)
                                    (lambda ()
                                      (let ((restored
                                             (egfx-browser--restore-session-entries saved t t)))
                                        (egfx-browser--session-mark-dirty t)
                                        (if restored
                                            (egfx-browser--notify
                                             "Restored %d tab(s) from session \"%s\" (lazy background)"
                                             (length restored) sid)
                                          (egfx-browser--notify "Previous session tabs are already open"))))
                                    anchor)))
                             (setq egfx-browser--session-toast-pending nil)
                             (unless (or shown (egfx-browser--session-toast-live-p))
                               (egfx-browser--session-mark-dirty t)))
                         (setq egfx-browser--session-toast-pending nil)))))
               (setq egfx-browser--session-toast-pending t)
               (if (and (numberp egfx-browser--startup-session-toast-delay)
                        (> egfx-browser--startup-session-toast-delay 0))
                   (run-at-time egfx-browser--startup-session-toast-delay nil show-fn)
                 (funcall show-fn))
               t)))
          (_ nil))))))

(defun egfx-browser--maybe-restore-startup-session (&optional interactive-p)
  "Auto-restore the active session before prompting for a URL.
Runs at most once per Emacs session when no browser tabs are open yet,
`noninteractive' is nil, and `egfx-browser-restore-session-on-startup' is
`auto'.  In `ask' mode, startup prompting is handled non-blockingly via a
top-right popup when the first browser buffer opens through any entry point."
  (when (and (not egfx-browser--startup-session-checked)
             (not noninteractive)
             (eq egfx-browser-restore-session-on-startup 'auto)
             (fboundp 'egfx-browser--all-buffers)
             (null (egfx-browser--all-buffers)))
    (egfx-browser--prefs-ensure-hydrated)
    (let* ((sid (egfx-browser--active-session t))
           (entries (ignore-errors (egfx-browser--store-session-load sid))))
      (setq egfx-browser--startup-session-checked t)
      (egfx-browser--drain-offline-queue sid)
      (when (consp entries)
        (let ((restored (egfx-browser--restore-session-entries entries nil nil)))
          (when (and interactive-p restored)
            (message "Restored %d tab(s) from session \"%s\" (lazy background)"
                     (length restored) sid))
          restored)))))

(defun egfx-browser--tabs-on-kill-emacs ()
  "Delegate exit session save to `egfx-browser--session-on-kill-emacs'."
  (egfx-browser--session-on-kill-emacs))

(provide 'egfx-browser-tabs)
;;; egfx-browser-tabs.el ends here
