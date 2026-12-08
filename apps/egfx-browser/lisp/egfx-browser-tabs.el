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
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-favicon)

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
(declare-function egfx-browser--canvas-of "egfx-browser-app" (buffer))
(declare-function egfx-browser--short-host "egfx-browser-app" (url))
(declare-function egfx-browser--hl-escape "egfx-browser-app" (text))
(declare-function egfx-browser--hl-button "egfx-browser-app"
                  (text face help command &optional hover-face shift-command disabled icon-spec))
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
  active tab still edits the URL in the minibuffer.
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

(defcustom egfx-browser-popover-auto-search t
  "When non-nil, opening the floating tab popover starts live fuzzy search.
Typing immediately filters tabs by title, host, or URL (including OS IME);
use `C-n'/`C-p'/arrows to move and `RET' to open.  When nil, the popover opens
in single-key mode (`1-9', `j'/`k', `d', `x') and `/' activates live search."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-closed-tabs-max 50
  "Maximum number of recently closed tabs kept for `egfx-browser-undo-close'."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-auto-save-session t
  "When non-nil, automatically save open `egfx-browser' tabs on Emacs exit."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-auto-suspend-minutes nil
  "Idle minutes after which hidden browser tabs are suspended, or nil to disable."
  :type '(choice (const :tag "Disabled" nil)
                 (integer :tag "Minutes"))
  :group 'egfx-browser)

(defconst egfx-browser--tabs-buffer-name "*Browser Tabs*"
  "Name of the interactive vertical tab sidebar buffer.")

(defconst egfx-browser--popover-buffer-name " *Browser Tabs Popover*"
  "Name of the hidden buffer rendered inside the floating tab popover frame.")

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

(defvar egfx-browser--popover-frame nil
  "Active floating `child-frame' displaying the tab popover, or nil.")

(defvar egfx-browser--popover-index 0
  "0-based highlighted tab index inside the active tab popover.")

(defvar egfx-browser--popover-source-window nil
  "Browser window targeted when switching tabs from the floating popover.")

(defvar egfx-browser--popover-exit-fn nil
  "Transient-map exit function for the currently open tab popover.")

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
                 (svg (when body
                        (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>%s%s</svg>"
                                w h w h pill body)))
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

(defun egfx-browser--color-blend (c1 c2 alpha)
  "Blend color C1 toward C2 by ALPHA (0.0 = C1, 1.0 = C2)."
  (let ((rgb1 (and (stringp c1) (color-name-to-rgb c1)))
        (rgb2 (and (stringp c2) (color-name-to-rgb c2))))
    (if (and rgb1 rgb2)
        (apply #'color-rgb-to-hex
               (append (cl-mapcar (lambda (a b) (+ (* (- 1.0 alpha) a) (* alpha b)))
                                  rgb1 rgb2)
                       (list 2)))
      c1)))

(defun egfx-browser--color-hex (color fallback)
  "Convert COLOR (name or hex) into a standard `#rrggbb' hex string or FALLBACK."
  (let ((rgb (and (stringp color) (color-name-to-rgb color))))
    (if rgb
        (apply #'color-rgb-to-hex (append rgb (list 2)))
      fallback)))

(defun egfx-browser--color-luminance (color)
  "Return perceptual luminance (0.0..1.0) of COLOR, or nil if invalid."
  (let ((rgb (and (stringp color) (color-name-to-rgb color))))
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

(defun egfx-browser--chrome-palette ()
  "Return theme-derived surface and foreground colors for browser chrome.
Computes layered surfaces (`:strip-bg', `:toolbar-bg', `:pill-bg', `:hover-bg')
from the live Emacs theme as standard `#rrggbb' hex strings so both Emacs faces
and inline vector SVG icons render with crisp contrast in dark and light themes."
  (let* ((frame (selected-frame))
         (raw-bg (face-background 'default frame t))
         (raw-fg (face-foreground 'default frame t))
         (bg-lum (egfx-browser--color-luminance raw-bg))
         (dark-p (if bg-lum
                     (< bg-lum 0.5)
                   (eq (frame-parameter frame 'background-mode) 'dark)))
         (raw-acc (or (face-foreground 'link frame t)
                      (face-foreground 'font-lock-keyword-face frame t)))
         (raw-warn (face-foreground 'warning frame t))
         (raw-ok (face-foreground 'success frame t))
         (raw-err (face-foreground 'error frame t))
         (raw-priv (face-foreground 'font-lock-constant-face frame t))
         (key (list dark-p raw-bg raw-fg raw-acc raw-warn raw-ok raw-err raw-priv)))
    (if (and egfx-browser--chrome-palette-cache
             (equal (car egfx-browser--chrome-palette-cache) key))
        (cdr egfx-browser--chrome-palette-cache)
      (let* ((bg   (egfx-browser--color-hex raw-bg (if dark-p "#1e242a" "#ffffff")))
             (fg   (egfx-browser--color-hex raw-fg (if dark-p "#e5e7eb" "#1f2937")))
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
             (hover-bg   (if dark-p
                             (egfx-browser--color-blend toolbar-bg fg 0.14)
                           (egfx-browser--color-blend toolbar-bg "#000000" 0.09)))
             (tab-hover  (if dark-p
                             (egfx-browser--color-blend strip-bg fg 0.10)
                           (egfx-browser--color-blend strip-bg "#000000" 0.08)))
             (fg-muted   (egfx-browser--color-blend fg toolbar-bg 0.32))
             (fg-dim     (egfx-browser--color-blend fg toolbar-bg 0.56))
             (sep        (egfx-browser--color-blend fg strip-bg 0.72))
             (pal (list :dark dark-p
                        :strip-bg strip-bg
                        :toolbar-bg toolbar-bg
                        :pill-bg pill-bg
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
                        :priv priv)))
        (setq egfx-browser--chrome-palette-cache (cons key pal))
        pal))))

(defun egfx-browser--apply-chrome-faces (&optional buffer)
  "Apply theme-derived single-row `header-line' face remapping to BUFFER."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (let* ((pal (egfx-browser--chrome-palette))
                 (tbg (plist-get pal :toolbar-bg))
                 (fg  (plist-get pal :fg)))
            (setq-local face-remapping-alist
                        `((header-line
                           (:background ,tbg :foreground ,fg
                                        :box (:line-width (0 . 6) :color ,tbg)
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
    (let* ((tabs (egfx-browser--ordered-tabs))
           (idx (cl-position buf tabs))
           (rest (delq buf (copy-sequence tabs)))
           (next (when rest
                   (nth (min (or idx 0) (1- (length rest))) rest))))
      (when (and next (buffer-live-p next))
        (dolist (w (get-buffer-window-list buf nil t))
          (when (window-live-p w)
            (set-window-buffer w next))))
      (kill-buffer buf))))

(defun egfx-browser--tab-display-title (st)
  "Return a clean human-readable title for tab snapshot plist ST."
  (let ((ttl (string-trim (or (plist-get st :title) ""))))
    (if (not (string-empty-p ttl))
        ttl
      (egfx-browser--short-host (plist-get st :url)))))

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
               (not (string= prof "default")))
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
         (pinned (plist-get st :pinned))
         (icon-only-pin (and pinned (eq egfx-browser-pinned-tab-style 'icon-only)))
         (susp (or (plist-get st :suspended) (plist-get st :pending-load)))
         (raw-title (egfx-browser--tab-display-title st))
         (bg (plist-get pal :strip-bg))
         (hover-bg (plist-get pal :tab-hover))
         (fg (if susp (plist-get pal :fg-dim) (plist-get pal :fg-muted)))
         (base-face `(:background ,bg :foreground ,fg
                                  :box (:line-width (0 . 4) :color ,bg)))
         (hover-face `(:background ,hover-bg :foreground ,(plist-get pal :fg)
                                   :box (:line-width (0 . 4) :color ,hover-bg)))
         (gui-p (display-graphic-p))
         (char-w (if gui-p (max 1 (frame-char-width)) 1))
         (pad (egfx-browser--px-space 6 bg 4))
         (icon-pair (egfx-browser--tab-status-icon st pal bg 4 t))
         (icon-cols (car icon-pair))
         (icon-str (egfx-browser--hl-escape (cdr icon-pair)))
         (tooltip (format "%s\n%s\nClick to switch%s"
                          raw-title (or (plist-get st :url) "")
                          (if pinned " (pinned)" " · Middle-click to close")))
         (tab-map (let ((m (make-sparse-keymap)))
                    (define-key m [header-line down-mouse-1] #'ignore)
                    (define-key m [header-line mouse-1]
                                (lambda (event)
                                  (interactive "e")
                                  (let ((win (posn-window (event-start event))))
                                    (when (window-live-p win) (select-window win)))
                                  (egfx-browser--switch-browser-window-to buf)))
                    (unless pinned
                      (define-key m [header-line down-mouse-2] #'ignore)
                      (define-key m [header-line mouse-2]
                                  (lambda (event)
                                    (interactive "e")
                                    (let ((win (posn-window (event-start event))))
                                      (when (window-live-p win) (select-window win)))
                                    (egfx-browser--close-buffer buf))))
                    m))
         (close-part
          (if pinned
              ""
            (let ((cmap (let ((m (make-sparse-keymap)))
                          (define-key m [header-line down-mouse-1] #'ignore)
                          (define-key m [header-line mouse-1]
                                      (lambda (event)
                                        (interactive "e")
                                        (let ((win (posn-window (event-start event))))
                                          (when (window-live-p win) (select-window win)))
                                        (egfx-browser--close-buffer buf)))
                          m)))
              (concat
               (propertize
                (egfx-browser--icon-str "×" 'close (plist-get pal :fg-dim) 15 15)
                'face `(:background ,bg :foreground ,(plist-get pal :fg-dim)
                                    :box (:line-width (0 . 4) :color ,bg))
                'mouse-face `(:background ,hover-bg :foreground ,(plist-get pal :err)
                                          :weight bold
                                          :box (:line-width (0 . 4) :color ,hover-bg))
                'help-echo "Close tab"
                'local-map cmap)
               (egfx-browser--px-space 5 bg 4)))))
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
                                      (egfx-browser--px-space rem-px bg 4))))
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
                                (egfx-browser--px-space 4 bg 4)))))
              (add-text-properties 0 (length s)
                                   (list 'mouse-face hover-face
                                         'help-echo tooltip
                                         'local-map tab-map)
                                   s)
              s))))
    (concat body close-part)))

(defun egfx-browser--header-compact-strip (active-pill-fn win-cols left-cols right-cols pal &optional avail-px)
  "Render single-bar inline tabs inside `header-line' (`compact' or `fixed').
ACTIVE-PILL-FN is called with `(BUDGET EXPAND-P &optional FIXED-PX)' to build
the active tab pill.  WIN-COLS, LEFT-COLS, RIGHT-COLS, and optional AVAIL-PX
determine responsive tab compression and fixed-width tab sizing."
  (let* ((tabs (egfx-browser--ordered-tabs))
         (cur (current-buffer))
         (n (max 1 (length tabs)))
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
         (tight-sp (egfx-browser--px-space sep-px tbg 4))
         (tab-sep (if (and gui-p (egfx-browser--svg-available-p))
                      (propertize
                       (egfx-browser--icon-str "|" 'tab-sep (plist-get pal :sep) 4 20)
                       'face `(:background ,tbg :box (:line-width (0 . 4) :color ,tbg)))
                    tight-sp))
         (new-btn (egfx-browser--hl-button
                   " + "
                   `(:background ,tbg :foreground ,fgm :weight bold
                                 :box (:line-width (0 . 4) :color ,tbg))
                   "New browser tab (t / s-t)"
                   #'egfx-browser-open
                   `(:background ,hbg :foreground ,fg :weight bold
                                 :box (:line-width (0 . 4) :color ,hbg))
                   nil nil (list 'plus fgm 24 20)))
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
                                            :box (:line-width (0 . 4) :color ,(plist-get pal :strip-bg)))
                              (format "%d more tab(s) — click to open tab popover" hidden-count)
                              #'egfx-browser-tabs-popover
                              `(:background ,hbg :foreground ,fg :weight semibold
                                            :box (:line-width (0 . 4) :color ,hbg)))))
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
                    (define-key m [down-mouse-1] #'ignore)
                    (define-key m [mouse-1]
                                (lambda (_event)
                                  (interactive "e")
                                  (egfx-browser--switch-browser-window-to buf)))
                    (unless pinned
                      (define-key m [down-mouse-2] #'ignore)
                      (define-key m [mouse-2]
                                  (lambda (_event)
                                    (interactive "e")
                                    (egfx-browser--close-buffer buf)
                                    (egfx-browser--tabs-refresh-buffer)
                                    (let ((bw (egfx-browser--target-browser-window)))
                                      (when (window-live-p bw) (select-window bw))))))
                    m))
         (close-map (let ((m (make-sparse-keymap)))
                      (define-key m [down-mouse-1] #'ignore)
                      (define-key m [mouse-1]
                                  (lambda (_event)
                                    (interactive "e")
                                    (egfx-browser--close-buffer buf)
                                    (egfx-browser--tabs-refresh-buffer)
                                    (let ((bw (egfx-browser--target-browser-window)))
                                      (when (window-live-p bw) (select-window bw)))))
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
                                            (lambda (_e)
                                              (interactive "e")
                                              (let ((bw (egfx-browser--target-browser-window)))
                                                (when (window-live-p bw) (select-window bw)))
                                              (call-interactively #'egfx-browser-open)))
                                m))
                     (cls-map (let ((m (make-sparse-keymap)))
                                (define-key m [down-mouse-1] #'ignore)
                                (define-key m [mouse-1]
                                            (lambda (_e)
                                              (interactive "e")
                                              (egfx-browser-sidebar-toggle)))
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
                 (propertize (format " · %d" (length tabs))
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
                                   (when (window-live-p bw) (select-window bw)))
                                 (call-interactively #'egfx-browser-open)))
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
                                    (when (window-live-p bw) (select-window bw)))
                                  (egfx-browser-undo-close)))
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
    (when (egfx-browser--popover-live-p)
      (egfx-browser--popover-render))))

(defun egfx-browser--tabs-schedule-refresh ()
  "Coalesce `*Browser Tabs*' refreshes during rapid native event bursts."
  (when (or (get-buffer egfx-browser--tabs-buffer-name)
            (egfx-browser--popover-live-p))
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
  "Forward inherited `egfx-browser-mode-map' commands to the main browser window.
Makes `*Browser Tabs*' feel like one unified browser with the main WebView pane."
  (when (and (derived-mode-p 'egfx-browser-tabs-mode)
             (boundp 'egfx-browser-mode-map)
             (keymapp egfx-browser-mode-map))
    (let* ((keys (this-command-keys-vector))
           (parent (keymap-parent egfx-browser-tabs-mode-map))
           (own (unwind-protect
                    (progn
                      (set-keymap-parent egfx-browser-tabs-mode-map nil)
                      (lookup-key egfx-browser-tabs-mode-map keys))
                  (set-keymap-parent egfx-browser-tabs-mode-map parent)))
           (parent-cmd (and (or (null own) (integerp own))
                            (or (let ((c (lookup-key egfx-browser-mode-map keys)))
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
                                egfx-browser-session-menu egfx-browser-privacy-menu
                                egfx-browser-tools-menu)))
              (when-let* ((fallback (or (and (bufferp tab-at-pt) (buffer-live-p tab-at-pt) tab-at-pt)
                                        (egfx-browser--active-browser-buffer)
                                        (car (egfx-browser--ordered-tabs)))))
                (switch-to-buffer fallback)))))))))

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
;; Mode 2: Floating Child-Frame Tab Popover (`egfx-browser-tabs-popover')
;; ---------------------------------------------------------------------------

(defun egfx-browser--popover-live-p ()
  "Return non-nil when the floating tab popover child frame is visible."
  (and (framep egfx-browser--popover-frame)
       (frame-live-p egfx-browser--popover-frame)
       (frame-visible-p egfx-browser--popover-frame)))

(defvar egfx-browser--popover-frame-state nil
  "Cached `(ROWS BG SEP)' layout key for `egfx-browser--popover-frame'.
Used to skip frame resize/reposition and `egfx-refresh' during selection moves
and live fuzzy filtering so the card never flickers.")

(defvar egfx-browser--popover-query ""
  "Active fuzzy search query inside the floating tab popover.")

(defvar egfx-browser--popover-search-active nil
  "Non-nil while the floating tab popover is driven by live minibuffer search.")

(defvar egfx-browser--popover-win-start 0
  "Top visible row offset in the floating tab popover when scrolled.")

(defun egfx-browser--popover-token-score (token text)
  "Return positive fuzzy match score for lowercase TOKEN in lowercase TEXT, or nil."
  (let ((tlen (length token)))
    (cond
     ((= tlen 0) 0)
     ((string-prefix-p token text) (+ 60 (* 2 tlen)))
     ((let ((pos (string-search token text)))
        (when pos
          (let ((boundary (or (= pos 0)
                              (memq (aref text (1- pos)) '(?\s ?/ ?- ?_ ?. ?:)))))
            (+ (if boundary 45 30) (max 0 (- 15 (min 15 pos))))))))
     (t
      ;; Ordered character subsequence match (e.g., "emch" -> "emacs china")
      (let ((ti 0) (si 0) (slen (length text))
            (first-pos nil) (last-pos 0) (consec 0) (prev -2))
        (while (and (< ti tlen) (< si slen))
          (when (= (aref token ti) (aref text si))
            (unless first-pos (setq first-pos si))
            (when (= si (1+ prev)) (setq consec (1+ consec)))
            (setq prev si last-pos si ti (1+ ti)))
          (setq si (1+ si)))
        (when (= ti tlen)
          (let ((spread (max 0 (- (- last-pos first-pos) tlen))))
            (max 1 (+ 12 (* 3 consec) (- (min 10 spread)))))))))))

(defun egfx-browser--popover-fuzzy-score (query text)
  "Return aggregate orderless fuzzy score for QUERY against TEXT, or nil."
  (let* ((q (downcase (string-trim (or query ""))))
         (hay (downcase (or text ""))))
    (if (string-empty-p q)
        1
      (let ((tokens (split-string q "[ \t]+" t))
            (total 0)
            (ok t))
        (while (and ok tokens)
          (let ((sc (egfx-browser--popover-token-score (pop tokens) hay)))
            (if sc
                (setq total (+ total sc))
              (setq ok nil))))
        (when ok total)))))

(defun egfx-browser--popover-filter-tabs (tabs query)
  "Filter and rank TABS by fuzzy QUERY over title, host, and URL."
  (let ((q (string-trim (or query ""))))
    (if (string-empty-p q)
        tabs
      (let ((scored nil))
        (dolist (tb tabs)
          (let* ((st (egfx-browser--tabs-buffer-snapshot tb))
                 (title (egfx-browser--tab-display-title st))
                 (url (or (plist-get st :url) ""))
                 (host (egfx-browser--short-host url))
                 (sc-title (egfx-browser--popover-fuzzy-score q title))
                 (sc-all (egfx-browser--popover-fuzzy-score
                          q (concat title " " host " " url)))
                 (sc (cond
                      ((and sc-title sc-all) (max (+ sc-title 20) sc-all))
                      (sc-title (+ sc-title 20))
                      (t sc-all))))
            (when sc
              (push (cons sc tb) scored))))
        (mapcar #'cdr (sort (nreverse scored)
                            (lambda (a b) (> (car a) (car b)))))))))

(defun egfx-browser--popover-visible-tabs ()
  "Return visible popover tabs filtered by `egfx-browser--popover-query'."
  (egfx-browser--popover-filter-tabs (egfx-browser--ordered-tabs)
                                     egfx-browser--popover-query))

(defun egfx-browser--popover-close ()
  "Dismiss the floating tab popover child frame and clear `egfx' occlusion."
  (let ((exit-fn egfx-browser--popover-exit-fn)
        (frame egfx-browser--popover-frame)
        (sw egfx-browser--popover-source-window))
    (setq egfx-browser--popover-exit-fn nil
          egfx-browser--popover-frame nil
          egfx-browser--popover-source-window nil
          egfx-browser--popover-frame-state nil
          egfx-browser--popover-query ""
          egfx-browser--popover-search-active nil)
    (when (functionp exit-fn)
      (funcall exit-fn))
    (egfx-browser--popup-delete-frame frame sw)))

(defun egfx-browser--popover-switch (buf)
  "Switch the source browser window to BUF and close the tab popover."
  (if egfx-browser--popover-search-active
      (throw 'egfx-browser--popover-action (cons 'switch buf))
    (let ((sw egfx-browser--popover-source-window))
      (egfx-browser--popover-close)
      (when (buffer-live-p buf)
        (when (window-live-p sw)
          (select-window sw))
        (egfx-browser--switch-browser-window-to buf)))))

(defun egfx-browser--popover-center-frame ()
  "Center `egfx-browser--popover-frame' over its source browser window."
  (egfx-browser--popup-center-frame
   egfx-browser--popover-frame egfx-browser--popover-source-window 12))

(defun egfx-browser--popover-render (&optional refit)
  "Render the open tab list inside the floating popover buffer.
When REFIT is non-nil (or when total tab count or theme colors changed), refit
and re-center `egfx-browser--popover-frame'; selection moves and live fuzzy
filtering update only buffer text in place with zero frame resizing or flicker."
  (let* ((all-tabs (egfx-browser--ordered-tabs))
         (total-n (length all-tabs))
         (query (or egfx-browser--popover-query ""))
         (filtering (not (string-empty-p (string-trim query))))
         (tabs (egfx-browser--popover-filter-tabs all-tabs query))
         (n (length tabs))
         (max-rows 12)
         (pal (egfx-browser--chrome-palette))
         (bg (plist-get pal :toolbar-bg))
         (pill-bg (plist-get pal :pill-bg))
         (sel-bg (plist-get pal :hover-bg))
         (hov-bg (plist-get pal :tab-hover))
         (fg (plist-get pal :fg))
         (fgm (plist-get pal :fg-muted))
         (fgd (plist-get pal :fg-dim))
         (acc (plist-get pal :accent))
         (sep (plist-get pal :sep))
         (err (plist-get pal :err))
         (parent-fr (or (and (framep egfx-browser--popover-frame)
                             (frame-live-p egfx-browser--popover-frame)
                             (frame-parent egfx-browser--popover-frame))
                        (selected-frame)))
         (card-w (min 56 (max 34 (- (frame-width parent-fr) 6))))
         (buf (get-buffer-create egfx-browser--popover-buffer-name))
         (slot-rows (min max-rows (max 1 total-n)))
         (state-key (list card-w slot-rows bg sep))
         (need-layout (or refit
                          (not (equal state-key egfx-browser--popover-frame-state)))))
    (setq egfx-browser--popover-index
          (if (> n 0)
              (max 0 (min egfx-browser--popover-index (1- n)))
            0))
    (let* ((win-start (if (<= n max-rows)
                          0
                        (max 0 (min (- n max-rows)
                                    (- egfx-browser--popover-index (/ max-rows 2))))))
           (visible (cl-subseq tabs win-start (min n (+ win-start max-rows)))))
      (setq egfx-browser--popover-win-start win-start)
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (when need-layout
            (setq-local mode-line-format nil)
            (setq-local header-line-format nil)
            (setq-local cursor-type nil)
            (setq-local cursor-in-non-selected-windows nil)
            (setq-local truncate-lines t)
            (setq-local fringe-indicator-alist '((truncation nil nil)))
            (when (boundp 'display-line-numbers)
              (setq-local display-line-numbers nil))
            (setq-local face-remapping-alist `((default (:background ,bg :foreground ,fg)))))
          (erase-buffer)
          ;; Header row
          (let* ((new-map (let ((m (make-sparse-keymap)))
                            (define-key m [down-mouse-1] #'ignore)
                            (define-key m [mouse-1]
                                        (lambda (_e)
                                          (interactive "e")
                                          (if egfx-browser--popover-search-active
                                              (throw 'egfx-browser--popover-action '(new-tab))
                                            (let ((sw egfx-browser--popover-source-window))
                                              (egfx-browser--popover-close)
                                              (when (window-live-p sw) (select-window sw))
                                              (call-interactively #'egfx-browser-open)))))
                            m))
                 (new-btn (propertize (concat (egfx-browser--icon-str "+" 'plus acc 18 18) " New Tab")
                                      'face `(:background ,bg :foreground ,acc :weight semibold
                                                          :box (:line-width (0 . 4) :color ,bg))
                                      'mouse-face `(:background ,sel-bg :foreground ,fg :weight semibold
                                                                :box (:line-width (0 . 4) :color ,sel-bg))
                                      'help-echo "Open new tab (C-t / t)"
                                      'keymap new-map)))
            (insert
             (propertize (if filtering
                             (format " Open Tabs (%d / %d)" n total-n)
                           (format " Open Tabs (%d)" total-n))
                         'face `(:background ,bg :foreground ,fg :weight semibold
                                             :box (:line-width (0 . 4) :color ,bg)))
             (propertize " " 'display (egfx-browser--align-right-buffer-spec new-btn 6)
                         'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg)))
             new-btn
             (propertize "\n" 'face `(:background ,bg :extend t))))
          ;; Inline fuzzy search bar
          (let* ((smap (let ((m (make-sparse-keymap)))
                         (define-key m [down-mouse-1] #'ignore)
                         (define-key m [mouse-1]
                                     (lambda (_e)
                                       (interactive "e")
                                       (unless egfx-browser--popover-search-active
                                         (egfx-browser--popover-start-search-from-transient))))
                         m))
                 (sface `(:background ,pill-bg :foreground ,(if filtering fg fgd)
                                      :box (:line-width (0 . 4) :color ,pill-bg)
                                      :extend t))
                 (prompt-icon (propertize " / "
                                          'face `(:background ,pill-bg
                                                              :foreground ,(if egfx-browser--popover-search-active acc fgd)
                                                              :weight bold
                                                              :box (:line-width (0 . 4) :color ,pill-bg))))
                 (qtext (cond
                         (filtering
                          (concat (truncate-string-to-width query (- card-w 10) nil nil "…")
                                  (if egfx-browser--popover-search-active "▎" "")))
                         (egfx-browser--popover-search-active
                          "Type to fuzzy search tabs (title, host, URL)...")
                         (t
                          "Press / to fuzzy search tabs...")))
                 (sline (let ((s (concat prompt-icon (propertize qtext 'face sface))))
                          (add-text-properties 0 (length s) (list 'keymap smap) s)
                          s)))
            (insert sline
                    (propertize "\n" 'face `(:background ,pill-bg :extend t))))
          (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                              'face `(:background ,bg :foreground ,sep :extend t)))
          ;; Filtered tab rows
          (if (null visible)
              (insert (propertize "  No matching tabs"
                                  'face `(:background ,bg :foreground ,fgd
                                                      :box (:line-width (0 . 4) :color ,bg)
                                                      :extend t))
                      (propertize "\n" 'face `(:background ,bg :extend t)))
            (let ((idx win-start))
              (dolist (tb visible)
                (let* ((sel (= idx egfx-browser--popover-index))
                       (st (egfx-browser--tabs-buffer-snapshot tb))
                       (pinned (plist-get st :pinned))
                       (raw-title (egfx-browser--tab-display-title st))
                       (host (egfx-browser--short-host (plist-get st :url)))
                       (rbg (if sel sel-bg bg))
                       (rhov (if sel sel-bg hov-bg))
                       (rfg (if sel fg fgm))
                       (rface `(:background ,rbg :foreground ,rfg
                                            :weight ,(if sel 'semibold 'normal)
                                            :box (:line-width (0 . 4) :color ,rbg)
                                            :extend t))
                       (hface (unless sel
                                `(:background ,rhov :foreground ,fg
                                              :box (:line-width (0 . 4) :color ,rhov)
                                              :extend t)))
                       (icon-pair (egfx-browser--tab-status-icon st pal rbg 4))
                       (icon-cols (car icon-pair))
                       (icon-str (cdr icon-pair))
                       (disp-num (1+ (- idx win-start)))
                       (num-str (propertize
                                 (if (<= disp-num 9) (format "%d " disp-num) "· ")
                                 'face `(:background ,rbg :foreground ,(if sel acc fgd)
                                                     :weight ,(if sel 'bold 'normal)
                                                     :box (:line-width (0 . 4) :color ,rbg))))
                       (bar (propertize (if sel "▎" " ")
                                        'face `(:background ,rbg :foreground ,acc
                                                            :box (:line-width (0 . 4) :color ,rbg))))
                       (show-host (and (not (string-empty-p host))
                                       (not (string= host raw-title))))
                       (host-str (if show-host (truncate-string-to-width host 13 nil nil "…") ""))
                       (title-budget (max 10 (- card-w 12 icon-cols
                                                (if show-host (+ 2 (string-width host-str)) 0))))
                       (short-title (truncate-string-to-width raw-title title-budget nil nil "…"))
                       (host-tail (if show-host
                                      (propertize
                                       (concat "  " host-str)
                                       'face `(:background ,rbg :foreground ,fgd
                                                           :box (:line-width (0 . 4) :color ,rbg)))
                                    ""))
                       (rmap (let ((target tb)
                                   (m (make-sparse-keymap)))
                               (define-key m [down-mouse-1] #'ignore)
                               (define-key m [mouse-1]
                                           (lambda (_e)
                                             (interactive "e")
                                             (egfx-browser--popover-switch target)))
                               (unless pinned
                                 (define-key m [down-mouse-2] #'ignore)
                                 (define-key m [mouse-2]
                                             (lambda (_e)
                                               (interactive "e")
                                               (egfx-browser--close-buffer target)
                                               (if (egfx-browser--ordered-tabs)
                                                   (egfx-browser--popover-render)
                                                 (if egfx-browser--popover-search-active
                                                     (throw 'egfx-browser--popover-action nil)
                                                   (egfx-browser--popover-close))))))
                               m))
                       (cmap (let ((target tb)
                                   (m (make-sparse-keymap)))
                               (define-key m [down-mouse-1] #'ignore)
                               (define-key m [mouse-1]
                                           (lambda (_e)
                                             (interactive "e")
                                             (egfx-browser--close-buffer target)
                                             (if (egfx-browser--ordered-tabs)
                                                 (egfx-browser--popover-render)
                                               (if egfx-browser--popover-search-active
                                                   (throw 'egfx-browser--popover-action nil)
                                                 (egfx-browser--popover-close)))))
                               m))
                       (cbtn (if pinned
                                 ""
                               (propertize
                                (egfx-browser--icon-str "×" 'close fgd 18 18)
                                'face `(:background ,rbg :foreground ,fgd
                                                    :box (:line-width (0 . 4) :color ,rbg))
                                'mouse-face `(:background ,rhov :foreground ,err :weight bold
                                                          :box (:line-width (0 . 4) :color ,rhov))
                                'help-echo "Close tab"
                                'keymap cmap)))
                       (pad (propertize " "
                                        'display (egfx-browser--align-right-buffer-spec cbtn 6)
                                        'face rface))
                       (row-s (let ((s (concat bar num-str icon-str
                                               (propertize short-title 'face rface)
                                               host-tail pad)))
                                (add-text-properties
                                 0 (length s)
                                 (list 'mouse-face hface
                                       'help-echo (format "%s\n%s" raw-title (or (plist-get st :url) ""))
                                       'keymap rmap)
                                 s)
                                s)))
                  (insert row-s
                          cbtn
                          (propertize "\n" 'face `(:background ,rbg :extend t))))
                (setq idx (1+ idx)))))
          (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                              'face `(:background ,bg :foreground ,sep :extend t)))
          (insert (propertize
                   (if egfx-browser--popover-search-active
                       " ↑↓/C-n p move · RET open · M-1..9 · M-d close · M-p pin · ESC"
                     " 1-9 / j k RET · / search · d close · x pin · t new · ESC")
                   'face `(:background ,bg :foreground ,fgd
                                       :box (:line-width (0 . 4) :color ,bg)
                                       :extend t)))
          (goto-char (point-min)))))
    ;; Fit child-frame height and sync frame colors ONLY when layout or theme changed
    (when (and need-layout
               (framep egfx-browser--popover-frame)
               (frame-live-p egfx-browser--popover-frame))
      (let* ((f egfx-browser--popover-frame)
             (cw (frame-char-width f))
             (ch (frame-char-height f))
             (px-w (+ (* card-w cw) 20))
             (fallback-h (+ (* (+ slot-rows 3) (+ ch 8)) (* 2 ch) 12))
             (sz (egfx-browser--popup-measure-size f :ignore-eol t))
             (content-h (if (and (consp sz) (> (cdr sz) 0))
                            (+ (cdr sz) (max 8 (/ ch 2)))
                          fallback-h))
             (px-h (min (* 26 ch) content-h))
             (first-fit (null egfx-browser--popover-frame-state)))
        (setq egfx-browser--popover-frame-state state-key)
        (egfx-browser--popup-apply-theme f bg sep)
        (egfx-browser--popup-apply-geometry
         f px-w px-h
         :anchor-window egfx-browser--popover-source-window
         :margin 12
         :tolerance 2
         :force first-fit
         :use-pixel-size t)))))

(defun egfx-browser--popover-on-search-change (&rest _args)
  "Update floating tab popover live when minibuffer fuzzy search input changes."
  (when (and egfx-browser--popover-search-active
             (minibufferp))
    (let ((q (minibuffer-contents-no-properties)))
      (unless (equal q egfx-browser--popover-query)
        (setq egfx-browser--popover-query q
              egfx-browser--popover-index 0)
        (egfx-browser--popover-render nil)))))

(defun egfx-browser--popover-run-search ()
  "Drive the live floating tab popover with minibuffer fuzzy search + IME."
  (let* ((sw egfx-browser--popover-source-window)
         (smap (let ((m (make-sparse-keymap)))
                 (set-keymap-parent m minibuffer-local-map)
                 (let ((move (lambda (delta)
                               (lambda ()
                                 (interactive)
                                 (let ((cnt (length (egfx-browser--popover-visible-tabs))))
                                   (when (> cnt 0)
                                     (setq egfx-browser--popover-index
                                           (mod (+ egfx-browser--popover-index delta) cnt))
                                     (egfx-browser--popover-render nil)))))))
                   (define-key m (kbd "C-n") (funcall move 1))
                   (define-key m (kbd "<down>") (funcall move 1))
                   (define-key m (kbd "TAB") (funcall move 1))
                   (define-key m (kbd "C-p") (funcall move -1))
                   (define-key m (kbd "<up>") (funcall move -1))
                   (define-key m (kbd "<backtab>") (funcall move -1))
                   (define-key m (kbd "S-TAB") (funcall move -1)))
                 (let ((choose (lambda ()
                                 (interactive)
                                 (let ((tb (nth egfx-browser--popover-index
                                                (egfx-browser--popover-visible-tabs))))
                                   (when tb
                                     (throw 'egfx-browser--popover-action
                                            (cons 'switch tb)))))))
                   (define-key m (kbd "RET") choose)
                   (define-key m (kbd "<return>") choose))
                 (dotimes (i 9)
                   (let ((slot i))
                     (define-key m (kbd (format "M-%d" (1+ slot)))
                                 (lambda ()
                                   (interactive)
                                   (let* ((abs-idx (+ (or egfx-browser--popover-win-start 0) slot))
                                          (tb (nth abs-idx (egfx-browser--popover-visible-tabs))))
                                     (when tb
                                       (throw 'egfx-browser--popover-action
                                              (cons 'switch tb))))))))
                 (let ((close-cur
                        (lambda ()
                          (interactive)
                          (let ((tb (nth egfx-browser--popover-index
                                         (egfx-browser--popover-visible-tabs))))
                            (cond
                             ((not (buffer-live-p tb)) nil)
                             ((buffer-local-value 'egfx-browser--pinned tb)
                              (message "Tab is pinned (press M-p to unpin first)"))
                             (t
                              (egfx-browser--close-buffer tb)
                              (if (egfx-browser--ordered-tabs)
                                  (egfx-browser--popover-render t)
                                (throw 'egfx-browser--popover-action nil))))))))
                   (define-key m (kbd "M-d") close-cur)
                   (define-key m (kbd "C-S-k") close-cur))
                 (define-key m (kbd "M-p")
                             (lambda ()
                               (interactive)
                               (let ((tb (nth egfx-browser--popover-index
                                              (egfx-browser--popover-visible-tabs))))
                                 (when (buffer-live-p tb)
                                   (egfx-browser--toggle-pin-buffer tb)
                                   (setq egfx-browser--popover-index
                                         (or (cl-position tb (egfx-browser--popover-visible-tabs))
                                             egfx-browser--popover-index))
                                   (egfx-browser--popover-render nil)))))
                 (define-key m (kbd "M-m")
                             (lambda ()
                               (interactive)
                               (let ((tb (nth egfx-browser--popover-index
                                              (egfx-browser--popover-visible-tabs))))
                                 (when (buffer-live-p tb)
                                   (with-current-buffer tb (egfx-browser-toggle-mute))
                                   (egfx-browser--popover-render nil)))))
                 (define-key m (kbd "C-t")
                             (lambda ()
                               (interactive)
                               (throw 'egfx-browser--popover-action '(new-tab))))
                 (define-key m (kbd "<escape>")
                             (lambda ()
                               (interactive)
                               (throw 'egfx-browser--popover-action nil)))
                 m))
         (action
          (let ((egfx-browser--popover-search-active t))
            (egfx-browser--popover-render nil)
            (catch 'egfx-browser--popover-action
              (unwind-protect
                  (minibuffer-with-setup-hook
                      (lambda ()
                        (add-hook 'after-change-functions
                                  #'egfx-browser--popover-on-search-change nil t))
                    (read-from-minibuffer "Switch tab (fuzzy): "
                                          egfx-browser--popover-query smap))
                (egfx-browser--popover-close))))))
    (egfx-browser--popover-close)
    (pcase action
      (`(switch . ,buf)
       (when (buffer-live-p buf)
         (when (window-live-p sw)
           (select-window sw))
         (egfx-browser--switch-browser-window-to buf)))
      (`(new-tab)
       (when (window-live-p sw)
         (select-window sw))
       (call-interactively #'egfx-browser-open)))))

(defun egfx-browser--popover-start-search-from-transient ()
  "Transition an open single-key popover cleanly into live fuzzy search."
  (let ((exit-fn egfx-browser--popover-exit-fn))
    (setq egfx-browser--popover-search-active t
          egfx-browser--popover-exit-fn nil)
    (when (functionp exit-fn)
      (funcall exit-fn)))
  (if (egfx-browser--popover-live-p)
      (egfx-browser--popover-run-search)
    (setq egfx-browser--popover-search-active nil)))

(defun egfx-browser-tabs-popover ()
  "Toggle the centered floating `child-frame' tab switcher card.
Supports live fuzzy search (`egfx-browser-popover-auto-search') or single-key
navigation without resizing the underlying WebView or video viewport."
  (interactive)
  (if (egfx-browser--popover-live-p)
      (progn
        (egfx-browser--popover-close)
        nil)
    (let ((tabs (egfx-browser--ordered-tabs)))
      (unless tabs
        (user-error "No open egfx-browser tabs"))
      (if (not (display-graphic-p))
          (call-interactively #'egfx-browser-switch-tab)
        (let* ((parent (selected-frame))
               (sw (egfx-browser--target-browser-window))
               (cur (egfx-browser--active-browser-buffer))
               (pal (egfx-browser--chrome-palette))
               (bg (plist-get pal :toolbar-bg))
               (fg (plist-get pal :fg))
               (border (plist-get pal :sep))
               (card-w (min 56 (max 34 (- (frame-width parent) 6))))
               (rows (min 24 (+ (min 12 (length tabs)) 6)))
               (buf (get-buffer-create egfx-browser--popover-buffer-name))
               (want-search (and egfx-browser-popover-auto-search
                                 (called-interactively-p 'any)
                                 (not noninteractive))))
          (setq egfx-browser--popover-source-window sw
                egfx-browser--popover-index (or (cl-position cur tabs) 0)
                egfx-browser--popover-query ""
                egfx-browser--popover-search-active want-search
                egfx-browser--popover-frame-state nil)
          (egfx-browser--popover-render t)
          (setq egfx-browser--popover-frame
                (egfx-browser--popup-make-frame
                 parent
                 :width card-w
                 :height rows
                 :bg bg
                 :fg fg
                 :border-color border
                 :fringe 10
                 :minibuffer nil))
          (let ((pwin (frame-root-window egfx-browser--popover-frame)))
            (set-window-buffer pwin buf)
            (set-window-dedicated-p pwin t))
          (egfx-browser--popover-render t)
          (make-frame-visible egfx-browser--popover-frame)
          (select-frame parent)
          (when (window-live-p sw)
            (select-window sw))
          (egfx-browser--popover-center-frame)
          (if want-search
              (progn
                (redisplay t)
                (egfx-browser--popover-render t)
                (egfx-browser--popover-run-search))
            (run-at-time 0 nil (lambda ()
                                 (when (egfx-browser--popover-live-p)
                                   (egfx-browser--popover-render t))))
            (let ((kmap (make-sparse-keymap)))
              (let ((move (lambda (delta)
                            (lambda ()
                              (interactive)
                              (let ((cnt (length (egfx-browser--popover-visible-tabs))))
                                (when (> cnt 0)
                                  (setq egfx-browser--popover-index
                                        (mod (+ egfx-browser--popover-index delta) cnt))
                                  (egfx-browser--popover-render nil)))))))
                (define-key kmap (kbd "j") (funcall move 1))
                (define-key kmap (kbd "n") (funcall move 1))
                (define-key kmap (kbd "<down>") (funcall move 1))
                (define-key kmap (kbd "k") (funcall move -1))
                (define-key kmap (kbd "p") (funcall move -1))
                (define-key kmap (kbd "<up>") (funcall move -1)))
              (let ((choose (lambda ()
                              (interactive)
                              (let ((tb (nth egfx-browser--popover-index
                                             (egfx-browser--popover-visible-tabs))))
                                (when tb
                                  (egfx-browser--popover-switch tb))))))
                (define-key kmap (kbd "RET") choose)
                (define-key kmap (kbd "<return>") choose)
                (define-key kmap (kbd "SPC") choose))
              (dotimes (i 9)
                (let ((slot i))
                  (define-key kmap (kbd (number-to-string (1+ slot)))
                              (lambda ()
                                (interactive)
                                (let* ((abs-idx (+ (or egfx-browser--popover-win-start 0) slot))
                                       (tb (nth abs-idx (egfx-browser--popover-visible-tabs))))
                                  (when tb
                                    (egfx-browser--popover-switch tb)))))))
              (dolist (skey '("/" "s" "C-s"))
                (define-key kmap (kbd skey)
                            (lambda ()
                              (interactive)
                              (egfx-browser--popover-start-search-from-transient))))
              (define-key kmap (kbd "d")
                          (lambda ()
                            (interactive)
                            (let ((tb (nth egfx-browser--popover-index
                                           (egfx-browser--popover-visible-tabs))))
                              (cond
                               ((not (buffer-live-p tb)) nil)
                               ((buffer-local-value 'egfx-browser--pinned tb)
                                (message "Tab is pinned (press x to unpin first)"))
                               (t
                                (egfx-browser--close-buffer tb)
                                (if (egfx-browser--ordered-tabs)
                                    (egfx-browser--popover-render t)
                                  (egfx-browser--popover-close)))))))
              (define-key kmap (kbd "x")
                          (lambda ()
                            (interactive)
                            (let ((tb (nth egfx-browser--popover-index
                                           (egfx-browser--popover-visible-tabs))))
                              (when (buffer-live-p tb)
                                (egfx-browser--toggle-pin-buffer tb)
                                (setq egfx-browser--popover-index
                                      (or (cl-position tb (egfx-browser--popover-visible-tabs))
                                          egfx-browser--popover-index))
                                (egfx-browser--popover-render nil)))))
              (define-key kmap (kbd "m")
                          (lambda ()
                            (interactive)
                            (let ((tb (nth egfx-browser--popover-index
                                           (egfx-browser--popover-visible-tabs))))
                              (when (buffer-live-p tb)
                                (with-current-buffer tb (egfx-browser-toggle-mute))
                                (egfx-browser--popover-render nil)))))
              (define-key kmap (kbd "t")
                          (lambda ()
                            (interactive)
                            (let ((sw0 egfx-browser--popover-source-window))
                              (egfx-browser--popover-close)
                              (when (window-live-p sw0) (select-window sw0))
                              (call-interactively #'egfx-browser-open))))
              (dolist (qkey '("q" "<escape>" "C-g" "v" "s-b"))
                (define-key kmap (kbd qkey)
                            (lambda ()
                              (interactive)
                              (egfx-browser--popover-close))))
              (setq egfx-browser--popover-exit-fn
                    (set-transient-map
                     kmap
                     (lambda ()
                       (and (egfx-browser--popover-live-p)
                            (or (eq (lookup-key kmap (this-command-keys-vector)) this-command)
                                (let ((ev last-input-event))
                                  (and (listp ev)
                                       (let* ((pos (event-start ev))
                                              (w (and (consp pos) (posn-window pos))))
                                         (and (window-live-p w)
                                              (eq (window-frame w) egfx-browser--popover-frame))))))))
                     (lambda ()
                       (unless egfx-browser--popover-search-active
                         (egfx-browser--popover-close))))))
            egfx-browser--popover-frame))))))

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
      (list :live (and (egfx-browser--canvas-of buf) t)
            :suspended (and egfx-browser--suspended t)
            :pending-load (and egfx-browser--pending-load t)
            :web-focused (and egfx-browser--web-focused t)
            :private (and egfx-browser--private t)
            :profile egfx-browser--profile-name
            :pinned (and egfx-browser--pinned t)
            :muted (and egfx-browser--muted t)
            :playing-audio (and egfx-browser--playing-audio t)
            :loading (and egfx-browser--loading t)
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
             table nil t nil nil cur)))))
  (unless (memq style '(compact fixed sidebar popover none))
    (user-error "Unknown tab style: %S (expected compact, fixed, sidebar, popover, or none)" style))
  (setq egfx-browser-tab-style style)
  (when (egfx-browser--popover-live-p)
    (egfx-browser--popover-close))
  (when (and (not (eq style 'sidebar)) (egfx-browser--sidebar-open-p))
    (egfx-browser--tabs-quit-sidebar))
  (egfx-browser--refresh-all-chrome)
  (when (called-interactively-p 'any)
    (message "Browser tab style set to %s" style))
  style)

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
  "Save all open `egfx-browser' tabs under session NAME (default \"default\").
Return the number of saved tabs."
  (interactive
   (list (let ((s (read-string "Save session name (default \"default\"): "
                               nil nil "default")))
           (if (string-empty-p (string-trim s)) "default" (string-trim s)))))
  (let* ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default"))
         (cur (egfx-browser--active-browser-buffer))
         (bufs (egfx-browser--all-buffers))
         (entries nil))
    (dolist (b bufs)
      (let ((e (egfx-browser--buffer-session-entry b (eq b cur))))
        (when (and (not (plist-get e :private))
                   (stringp (plist-get e :url))
                   (not (string-empty-p (plist-get e :url)))
                   (not (string= (plist-get e :url) "about:blank")))
          (push e entries))))
    (let ((n (egfx-browser--store-session-save sname (nreverse entries))))
      (when (called-interactively-p 'any)
        (message "Saved %d browser tab(s) to session \"%s\"" n sname))
      n)))

(defun egfx-browser-session-restore (&optional name)
  "Restore saved session NAME (default \"default\") with lazy background tabs.
Only the active tab is mounted immediately; all other restored tabs mount
lazily when first displayed.  Returns the list of restored buffers."
  (interactive
   (let ((names (egfx-browser--store-session-names)))
     (unless names
       (user-error "No saved browser sessions"))
     (let ((def (if (member "default" names) "default" (car names))))
       (list (completing-read (format "Restore session [%s]: " def)
                              names nil t nil nil def)))))
  (let* ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default"))
         (entries (egfx-browser--store-session-load sname)))
    (unless entries
      (user-error "No saved browser session named \"%s\"" sname))
    (let* ((active-entry (or (cl-find-if (lambda (e) (plist-get e :active)) entries)
                             (car (last entries))))
           (restored nil))
      (dolist (e entries)
        (let* ((is-active (eq e active-entry))
               (buf (egfx-browser--open-restored-tab e (not is-active))))
          (when (buffer-live-p buf)
            (push buf restored))))
      (egfx-browser--tabs-refresh-buffer)
      (setq restored (nreverse restored))
      (when (called-interactively-p 'any)
        (message "Restored %d tab(s) from session \"%s\" (lazy background)"
                 (length restored) sname))
      restored)))

(defun egfx-browser-session-list ()
  "Return the list of saved session names."
  (interactive)
  (let ((names (egfx-browser--store-session-names)))
    (when (called-interactively-p 'any)
      (message "Saved sessions: %s" (if names (string-join names ", ") "(none)")))
    names))

(defun egfx-browser-session-delete (name)
  "Delete saved browser session NAME."
  (interactive
   (let ((names (egfx-browser--store-session-names)))
     (unless names
       (user-error "No saved browser sessions"))
     (let ((pick (completing-read "Delete session: " names nil t nil nil (car names))))
       (when (string-empty-p (string-trim (or pick "")))
         (user-error "Session deletion canceled"))
       (unless (y-or-n-p (format "Delete saved session \"%s\"? " pick))
         (user-error "Session deletion canceled"))
       (list pick))))
  (when (string-empty-p (string-trim (or name "")))
    (user-error "Session name cannot be empty"))
  (egfx-browser--store-session-delete name)
  (when (called-interactively-p 'any)
    (message "Deleted session \"%s\"" name))
  t)

(defun egfx-browser--tabs-on-kill-emacs ()
  "Auto-save the default browser session when Emacs exits."
  (when (and egfx-browser-auto-save-session
             (fboundp 'egfx-browser--all-buffers)
             (egfx-browser--all-buffers))
    (ignore-errors (egfx-browser-session-save "default"))))

(add-hook 'kill-emacs-hook #'egfx-browser--tabs-on-kill-emacs)

(provide 'egfx-browser-tabs)
;;; egfx-browser-tabs.el ends here
