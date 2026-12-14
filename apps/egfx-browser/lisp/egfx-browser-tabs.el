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
(defvar egfx-browser--title)
(defvar egfx-browser--url)
(defvar egfx-browser--last-active)
(defvar egfx-browser-show-load-progress)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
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
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser-toggle-mute "egfx-browser-app" ())
(declare-function egfx-browser--popover-live-p "egfx-browser-hub" ())
(declare-function egfx-browser--popover-close "egfx-browser-hub" ())
(declare-function egfx-browser--hub-notify-changed "egfx-browser-hub" (section))
(declare-function egfx-browser-tabs-popover "egfx-browser-hub" ())
(declare-function egfx-browser--start-page-url-p "egfx-browser-start" (url))
(declare-function egfx-browser--start-page-refresh-all "egfx-browser-start" ())

(defcustom egfx-browser-tab-style 'compact
  "How `egfx-browser' presents open browser tabs without stacking top bars.
The top of every browser window always keeps a single `header-line' toolbar:
- `compact': Safari-style compact single-bar merging inline tabs with the
  expanded active address pill (title + URL) inside the top `header-line'
  (default).
- `fixed': Fixed-width single-bar tabs where every unpinned tab (active and
  inactive alike) shares the same width up to `egfx-browser-tab-max-width'
  (shrinking equally when crowded, or dividing the strip evenly when
  `egfx-browser-tab-max-width' is nil).  Active tabs show title only with no
  inline URL so switching tabs causes zero horizontal jitter; clicking the
  active tab does not open the URL minibuffer (use `O' / `s-l' to edit URL).
- `sidebar': Arc/Zen-style collapsible vertical tab sidebar (`v' / `s-b' or
  toolbar sidebar button), showing full titles without taking top height.
- `popover': Floating `child-frame' tab switcher card triggered from the
  toolbar `[N ▾]' button or `v' / `s-b', never resizing the page or video.
- `none': Minimal single-row address bar only (rely on Emacs `tab-bar-mode'
  or keyboard switchers `V' / `s-1..9' / `C-<tab>')."
  :type '(choice (const :tag "Safari compact single-bar" compact)
                 (const :tag "Fixed-width single-bar tabs" fixed)
                 (const :tag "Arc/Zen vertical sidebar" sidebar)
                 (const :tag "Floating tab popover card" popover)
                 (const :tag "None (minimal address bar only)" none))
  :group 'egfx-browser)

(defcustom egfx-browser-sidebar-width 28
  "Column width of the collapsible `*Browser Tabs*' vertical sidebar."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-sidebar-side 'left
  "Window side used by the collapsible `*Browser Tabs*' vertical sidebar."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'egfx-browser)

(defcustom egfx-browser-tab-max-width 24
  "Maximum display column width for top-bar tabs in `compact' and `fixed' styles.
- In `compact' style: caps inactive tab titles while the active tab expands.
- In `fixed' style: sets the target uniform width of every unpinned tab (active
  and inactive alike); tabs shrink equally only when crowded, or divide the
  entire tab bar evenly when set to nil."
  :type '(choice (integer :tag "Maximum width in columns")
                 (const :tag "No cap (divide bar evenly in fixed style)" nil))
  :group 'egfx-browser)

(defcustom egfx-browser-pinned-tab-style 'icon-only
  "How pinned tabs render in the top tab bar (`compact' and `fixed' styles).
- `icon-only': Show only a compact website favicon without a pin glyph or
  title text (Chrome-style, default).
- `icon-title': Show a pin badge together with a short title."
  :type '(choice (const :tag "Website icon only (Chrome-style)" icon-only)
                 (const :tag "Pin icon with short title" icon-title))
  :group 'egfx-browser)

(defcustom egfx-browser-chrome-theme 'auto
  "Color theme used for `egfx-browser' chrome (`header-line', sidebar, and Hub).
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

(defcustom egfx-browser-header-height nil
  "Target pixel height for the `egfx-browser' top `header-line', or nil.
When nil, uses the default compact bar height (~30-34 px depending on font).
Set to an integer pixel height (24-72, e.g. 38, 42, or 46) for a taller,
more spacious toolbar on large or HiDPI monitors."
  :type '(choice (const :tag "Default compact height" nil)
                 (integer :tag "Target height in pixels (24-72)"))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome))
         (when (fboundp 'egfx-refresh)
           (run-at-time 0 nil #'egfx-refresh)))
  :group 'egfx-browser)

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
  "Idle minutes after which hidden browser tabs are suspended, or nil to disable."
  :type '(choice (const :tag "Disabled" nil)
                 (integer :tag "Minutes"))
  :group 'egfx-browser)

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

(defun egfx-browser--header-metrics ()
  "Return derived pixel metrics plist for the top `header-line' toolbar.
Honors `egfx-browser-header-height' as a single source of truth so buttons,
pills, separators, icons, and the outer `header-line' box stay aligned."
  (let* ((target (and (integerp egfx-browser-header-height)
                      (max 24 (min 72 egfx-browser-header-height))))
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

(defun egfx-browser--chrome-palette ()
  "Return surface and foreground colors for browser chrome.
Honors `egfx-browser-chrome-theme' (`auto', `chrome', `light', or `dark') and
returns standard `#rrggbb' hex strings so Emacs faces and vector SVG icons
render with crisp contrast across all themes."
  (let* ((frame (selected-frame))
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
                        (face-foreground 'font-lock-keyword-face frame t))))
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
                      (acc  (egfx-browser--pick-semantic-color raw-acc  dark-p "#60a5fa" "#2563eb"))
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

(defun egfx-browser--tab-register (buffer)
  "Register BUFFER at the end of `egfx-browser--tab-order'."
  (when (and (buffer-live-p buffer)
             (not (memq buffer egfx-browser--tab-order)))
    (setq egfx-browser--tab-order (append egfx-browser--tab-order (list buffer)))))

(defun egfx-browser--tab-unregister (buffer)
  "Remove BUFFER from `egfx-browser--tab-order'."
  (setq egfx-browser--tab-order (delq buffer egfx-browser--tab-order)))

(defun egfx-browser--ordered-tabs ()
  "Return live `egfx-browser-mode' buffers in stable visual tab order.
Pinned tabs appear first (in creation order), followed by unpinned tabs."
  (let ((live (if (fboundp 'egfx-browser--all-buffers)
                  (egfx-browser--all-buffers)
                nil)))
    (setq egfx-browser--tab-order
          (cl-remove-if-not (lambda (b) (memq b live)) egfx-browser--tab-order))
    (dolist (b live)
      (unless (memq b egfx-browser--tab-order)
        (setq egfx-browser--tab-order (append egfx-browser--tab-order (list b)))))
    (let ((pinned nil)
          (regular nil))
      (dolist (b egfx-browser--tab-order)
        (if (buffer-local-value 'egfx-browser--pinned b)
            (push b pinned)
          (push b regular)))
      (nconc (nreverse pinned) (nreverse regular)))))

(defun egfx-browser--tab-reorder (source-buf target-buf &optional after-p)
  "Move SOURCE-BUF relative to TARGET-BUF inside `egfx-browser--tab-order'.
Keeps pinned tabs partitioned before unpinned tabs; dragging across the
partition clamps SOURCE-BUF to the boundary of its own partition.  When
AFTER-P is non-nil, inserts SOURCE-BUF immediately after TARGET-BUF (else
before).  Returns non-nil when the visual tab order changed."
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
                     tabs)))
        (when (> (length group) 1)
          (let* ((without (delq source-buf (copy-sequence group)))
                 (new-group
                  (cond
                   ((not (eq src-pin tgt-pin))
                    ;; Dragging an unpinned tab onto a pinned tab clamps to front of
                    ;; unpinned group; dragging a pinned tab onto an unpinned tab
                    ;; clamps to end of pinned group.
                    (if src-pin
                        (append without (list source-buf))
                      (cons source-buf without)))
                   (t
                    (let* ((pos (or (cl-position target-buf without) 0))
                           (ins (if after-p (1+ pos) pos)))
                      (append (cl-subseq without 0 ins)
                              (list source-buf)
                              (cl-subseq without ins)))))))
            (unless (equal new-group group)
              (setq egfx-browser--tab-order
                    (if src-pin
                        (append new-group other)
                      (append other new-group)))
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
  "Return non-nil when the `*Browser Tabs*' vertical sidebar is open."
  (window-live-p (egfx-browser--sidebar-window)))

(defun egfx-browser--target-browser-window ()
  "Return the best live non-sidebar window for displaying browser tabs."
  (let ((sb-win (egfx-browser--sidebar-window)))
    (cond
     ((and (window-live-p (selected-window))
           (not (eq (selected-window) sb-win))
           (with-current-buffer (window-buffer (selected-window))
             (derived-mode-p 'egfx-browser-mode)))
      (selected-window))
     ((and (window-live-p egfx-browser--last-browser-window)
           (eq (window-frame egfx-browser--last-browser-window) (selected-frame))
           (not (eq egfx-browser--last-browser-window sb-win)))
      egfx-browser--last-browser-window)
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
    (let ((win (egfx-browser--target-browser-window)))
      (when (window-live-p win)
        (select-window win))
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
        (egfx-browser-focus-emacs))
      (switch-to-buffer target)
      (setq egfx-browser--last-browser-window (selected-window))
      (egfx-browser--tabs-refresh-buffer)
      target)))

(defun egfx-browser--active-browser-buffer ()
  "Return the currently active `egfx-browser-mode' buffer, or nil."
  (let ((win (egfx-browser--target-browser-window)))
    (cond
     ((and (window-live-p win)
           (with-current-buffer (window-buffer win)
             (derived-mode-p 'egfx-browser-mode)))
      (window-buffer win))
     ((derived-mode-p 'egfx-browser-mode)
      (current-buffer))
     (t (car (egfx-browser--ordered-tabs))))))

(defun egfx-browser--close-buffer (buf)
  "Close browser buffer BUF, switching visible windows to an adjacent tab."
  (when (buffer-live-p buf)
    (let* ((closing-priv (buffer-local-value 'egfx-browser--private buf))
           (closing-url (or (buffer-local-value 'egfx-browser--url buf) ""))
           (closing-ephemeral-page
            (or (string-empty-p closing-url)
                (string= closing-url "about:blank")
                (and (fboundp 'egfx-browser--start-page-url-p)
                     (egfx-browser--start-page-url-p closing-url))))
           (tabs (egfx-browser--ordered-tabs))
           (idx (cl-position buf tabs))
           (rest (delq buf (copy-sequence tabs)))
           (next (when rest
                   (nth (min (or idx 0) (1- (length rest))) rest))))
      (when (and next (buffer-live-p next))
        (dolist (w (get-buffer-window-list buf nil t))
          (when (window-live-p w)
            (set-window-buffer w next))))
      (kill-buffer buf)
      (when (and (null rest)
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
         (max-w (if (and (integerp egfx-browser-tab-max-width)
                         (> egfx-browser-tab-max-width 0))
                    egfx-browser-tab-max-width
                  nil))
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
                              egfx-browser-sidebar-width))))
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
  "Toggle the Arc/Zen-style vertical `*Browser Tabs*' sidebar atomically.
Suppresses intermediate 50/50 split hooks during `display-buffer-in-side-window'
so the native WebView resizes in a single flicker-free step after Emacs paints.
When FOCUS is non-nil, move focus into the sidebar for keyboard navigation."
  (interactive)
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
                       (window-width . ,egfx-browser-sidebar-width)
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
        buf))))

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
  "Ensure the idle auto-suspend timer matches `egfx-browser-auto-suspend-minutes'."
  (let ((has-tabs (and (fboundp 'egfx-browser--all-buffers)
                       (egfx-browser--all-buffers)))
        (mins egfx-browser-auto-suspend-minutes))
    (if (and has-tabs (numberp mins) (> mins 0))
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
            :url (or egfx-browser--url "")))))

(defun egfx-browser--tabs-auto-suspend-tick ()
  "Suspend hidden non-pinned browser buffers idle beyond threshold."
  (when (and (numberp egfx-browser-auto-suspend-minutes)
             (> egfx-browser-auto-suspend-minutes 0)
             (fboundp 'egfx-browser--all-buffers))
    (let ((cutoff (- (float-time) (* (float egfx-browser-auto-suspend-minutes) 60.0))))
      (dolist (buf (egfx-browser--all-buffers))
        (when (and (buffer-live-p buf)
                   (not (get-buffer-window buf t)))
          (let ((st (egfx-browser--tabs-buffer-snapshot buf)))
            (when (and st
                       (plist-get st :live)
                       (not (plist-get st :pinned))
                       (not (plist-get st :playing-audio))
                       (< (or (plist-get st :last-active) (float-time)) cutoff))
              (egfx-browser--suspend-buffer buf))))))))

;; ---------------------------------------------------------------------------
;; Public Tab & Session Commands
;; ---------------------------------------------------------------------------

(defconst egfx-browser--tab-style-descriptions
  '(("compact" . "Safari compact single-bar (active tab expands with URL, default)")
    ("fixed"   . "Fixed-width single-bar tabs (title only, zero switch jitter)")
    ("sidebar" . "Arc/Zen collapsible vertical sidebar (v / s-b)")
    ("popover" . "Centered floating child-frame tab card (v)")
    ("none"    . "Minimal single-row address bar only"))
  "Ordered alist of tab UI style names and descriptions for completion.")

(defun egfx-browser-tab-style-set (style)
  "Switch `egfx-browser-tab-style' live to STYLE across all open tabs.
STYLE is one of `compact', `fixed', `sidebar', `popover', or `none'."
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
  (let ((saved (egfx-browser--pref-set 'egfx-browser-tab-style style)))
    (when (egfx-browser--popover-live-p)
      (egfx-browser--popover-close))
    (when (and (not (eq style 'sidebar)) (egfx-browser--sidebar-open-p))
      (egfx-browser--tabs-quit-sidebar))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (message "Browser tab style set to %s [%s]"
               style (if saved "saved" "session only")))
    style))

(defun egfx-browser-undo-close ()
  "Reopen the most recently closed `egfx-browser' tab and return its buffer."
  (interactive)
  (unless egfx-browser--closed-tabs
    (user-error "No recently closed browser tabs"))
  (let* ((entry (pop egfx-browser--closed-tabs))
         (buf (egfx-browser--open-restored-tab entry nil)))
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
  "Open or toggle the browser tabs UI according to `egfx-browser-tab-style'.
In `popover', `compact', or `fixed' style when called interactively on a GUI
frame, toggles the floating `child-frame' tab popover.  Otherwise opens or
focuses the vertical `*Browser Tabs*' sidebar and returns its buffer."
  (interactive)
  (if (and (called-interactively-p 'any)
           (display-graphic-p)
           (memq egfx-browser-tab-style '(popover compact fixed)))
      (call-interactively #'egfx-browser-tabs-popover)
    (if (and (called-interactively-p 'any) (egfx-browser--sidebar-open-p))
        (egfx-browser--tabs-quit-sidebar)
      (egfx-browser-sidebar-toggle t))))

(defun egfx-browser-tab-next ()
  "Switch to the next open `egfx-browser' tab in visual tab order."
  (interactive)
  (let* ((tabs (egfx-browser--ordered-tabs))
         (n (length tabs)))
    (cond
     ((<= n 1)
      (when (called-interactively-p 'any)
        (message "Only one browser tab open"))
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
        (message "Only one browser tab open"))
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
        (message "No previously visited browser tab"))
      nil)))

(defun egfx-browser-switch-tab ()
  "Switch to an open `egfx-browser' buffer via `completing-read'."
  (interactive)
  (let ((bufs (egfx-browser--ordered-tabs)))
    (unless bufs
      (user-error "No open egfx-browser buffers"))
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
          (egfx-browser--switch-browser-window-to target))))))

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
        (message "Saved %d browser tab(s) to session \"%s\"" n sname))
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
                (message "Switched to session \"%s\" (%d tab(s), lazy background)"
                         sname (length restored)))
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
                  (message "Restored %d tab(s) from session \"%s\" (lazy background)"
                           (length restored) sname)
                (message "All tabs from session \"%s\" are already open" sname)))
            restored))))))

(defun egfx-browser-session-list ()
  "Return the list of saved local session names."
  (interactive)
  (let ((names (egfx-browser--store-session-names)))
    (when (called-interactively-p 'any)
      (message "Saved local sessions: %s" (if names (string-join names ", ") "(none)")))
    names))

(defun egfx-browser-session-delete (name)
  "Delete saved browser session NAME."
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
  (egfx-browser--store-session-delete name)
  (when (and (equal name (bound-and-true-p egfx-browser--active-session-id))
             (not (equal name "default")))
    (setq egfx-browser--active-session-id "default")
    (egfx-browser--refresh-lease))
  (when (called-interactively-p 'any)
    (message "Deleted session \"%s\"" name))
  t)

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
                                            (message
                                             "Restored %d tab(s) from session \"%s\" (lazy background)"
                                             (length restored) sid)
                                          (message "Previous session tabs are already open"))))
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
