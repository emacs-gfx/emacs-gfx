;;; egfx-browser-shell.el --- EGAF 120 FPS native-styled multi-tab shell, Omni-Switcher & Split View -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hardware-accelerated 120 FPS GPU browser shell for `egfx-browser' built on
;; `egaf' while faithfully preserving `egfx-browser''s crisp Emacs-native
;; architectural dark-slate aesthetic, frame font stack, full-size icons, real
;; cached 16x16 website favicons, and 100% of original toolbar badges/controls:
;;   1. Fluid 3-State Adaptive Chrome (`topbar' 40px single-row toolbar with
;;      live WebView hover thumbnail preview cards, `sidebar' 260px full-height
;;      rail with 0px top bar on wide windows, and `drawer' floating child-frame
;;      overlay on `< 900px' Emacs split windows so pages never squish).
;;   2. Zero-Effort Butler UI: 4-column Pinned Dock with real favicons,
;;      home-URL reset, and 1-click audio badge mute; colored Auto-Stack & named
;;      groups with 1-click collapse and archive-to-bookmarks; quiet `Earlier'
;;      auto-archive drawer; middle-click close & right-click context menu; and
;;      3-in-1 Space switcher footer (Tabs + Cookie Profile + Route).
;;   3. Unified In-Card EGAF Omni-Switcher (`egfx-browser-omni-switcher') with
;;      direct in-card typing + native OS IME (zero bottom minibuffer split),
;;      searching open tabs, `Earlier' drawer, hierarchical bookmark folders,
;;      and FTS5 full-text page memory with a live WebView snapshot preview.
;;   4. Built-in Dual-WebView Split View (`egfx-browser-split-view',
;;      `egfx-browser-split-toggle', `egfx-browser-split-swap',
;;      `egfx-browser-split-close') mounting two native WebViews side-by-side.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-downloads)
(require 'egfx-browser-privacy)
(require 'egfx-browser-favicon)
(require 'egfx-browser-session)
(require 'egfx-browser-tabs)
(require 'egfx-browser-hub)
(require 'egfx-browser-enhance)
(require 'egfx-browser-devtools)

(defvar egfx-browser--can-back)
(defvar egfx-browser--can-forward)
(defvar egfx-browser--show-header-line)
(defvar egfx-browser--pip-frame)
(defvar egfx-browser--pip-buffer)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--loading)
(defvar egfx-browser--progress)
(defvar egfx-browser--playing-audio)
(defvar egfx-browser--muted)
(defvar egfx-browser--pinned)
(defvar egfx-browser--suspended)
(defvar egfx-browser--pending-load)
(defvar egfx-browser--passthrough)
(defvar egfx-browser--web-focused)
(defvar egfx-browser--input-active)
(defvar egfx-browser-caret-mode)
(defvar egfx-browser--caret-visual)
(defvar egfx-browser--reader-active)
(defvar egfx-browser--syscall-recording)
(defvar egfx-browser--need-human)
(defvar egfx-browser--act-msg)
(defvar egfx-browser--hover-url)
(defvar egfx-browser--last-error)
(defvar egfx-browser--zoom)
(defvar egfx-browser--find-query)
(defvar egfx-browser--find-found)
(defvar egfx-browser--find-count)
(defvar egfx-browser--find-index)
(defvar egfx-browser--find-case-sensitive)
(defvar egfx-browser--host-window)
(defvar egfx-browser-auto-focus)
(defvar egfx-browser-home-url)
(defvar egfx-browser-active-profile)
(defvar egfx-browser-proxy)
(defvar egfx-browser-adblock-enabled)
(defvar egfx-browser-font-latin)
(defvar egfx-browser-font-cjk)
(defvar egfx-browser-chrome-layout)
(defvar egfx-browser-ui-scale)
(defvar egfx-browser-topbar-height)
(defvar egfx-browser-tab-max-width)
(defvar egfx-browser-pinned-tab-style)
(defvar egfx-browser-sidebar-width)
(defvar egfx-browser-sidebar-side)
(defvar egfx-browser-chrome-theme)
(defvar egfx-browser-show-favicons)
(defvar egfx-browser-show-load-progress)

(declare-function egfx-browser--all-buffers "egfx-browser-app" (&optional all-spaces))
(declare-function egfx-browser--header-line "egfx-browser-app" ())
(declare-function egfx-browser--canvas-of "egfx-browser-app" (buffer))
(declare-function egfx-browser--short-host "egfx-browser-app" (url))
(declare-function egfx-browser--security-state "egfx-browser-app" ())
(declare-function egfx-browser--keep-alive-p "egfx-browser-app" (&optional buf))
(declare-function egfx-browser--mount-in-window "egfx-browser-app" (buf win))
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser--open-with-options "egfx-browser-app" (url-or-query &rest args))
(declare-function egfx-browser-goto "egfx-browser-app" (url-or-query))
(declare-function egfx-browser-edit-url "egfx-browser-app" ())
(declare-function egfx-browser-back "egfx-browser-app" ())
(declare-function egfx-browser-forward "egfx-browser-app" ())
(declare-function egfx-browser-caret-exit "egfx-browser-caret" ())
(declare-function egfx-browser--pw-chrome-badge-state "egfx-browser-passwords" (buf))
(declare-function egfx-browser--pw-dismiss-pending "egfx-browser-passwords" (&optional never-for-site buf))
(declare-function egfx-browser-password-fill "egfx-browser-passwords" (&optional choose))
(declare-function egfx-browser-password-save "egfx-browser-passwords" (&optional url username password totp))
(declare-function egfx-browser-password-generate "egfx-browser-passwords" (&optional passphrase length))
(declare-function egfx-browser--sync-peer-tabs-fast "egfx-browser-sync" ())
(declare-function egfx-browser-reload "egfx-browser-app" (&optional bypass-cache))
(declare-function egfx-browser-stop "egfx-browser-app" ())
(declare-function egfx-browser-close "egfx-browser-app" (&optional force))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser-toggle-mute "egfx-browser-app" ())
(declare-function egfx-browser-toggle-mute-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser-duplicate "egfx-browser-app" ())
(declare-function egfx-browser-suspend "egfx-browser-app" ())
(declare-function egfx-browser--suspend-buffer "egfx-browser-app" (buf))
(declare-function egfx-browser--toggle-pin-buffer "egfx-browser-app" (buf))
(declare-function egfx-browser-screenshot "egfx-browser-devtools"
                  (&optional file full-page callback))
(declare-function egfx-browser-zoom-reset "egfx-browser-app" ())
(declare-function egfx-browser-find "egfx-browser-app" (query &optional backward))
(declare-function egfx-browser-find-next "egfx-browser-app" ())
(declare-function egfx-browser-find-previous "egfx-browser-app" ())
(declare-function egfx-browser-find-toggle-case "egfx-browser-app" ())
(declare-function egfx-browser-find-clear "egfx-browser-app" ())
(declare-function egfx-browser-page-info "egfx-browser-app" ())
(declare-function egfx-browser-tab-resolve-activity "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser--transition-cover-window-for "egfx-browser-app" (buffer))
(declare-function egfx-browser--transition-cover-clear "egfx-browser-app" (&optional refresh-p))
(declare-function egfx-browser--spare-discard "egfx-browser-app" ())
(declare-function egfx-browser-syscall-record "egfx-browser-app" ())
(declare-function egfx-browser-keep-alive-toggle "egfx-browser-app" ())
(declare-function egfx-browser-remote-ports "egfx-browser-app" ())
(declare-function egfx-browser-reader-mode "egfx-browser-enhance" (&optional to-buffer))
(declare-function egfx-browser-font-toggle "egfx-browser-enhance" (&optional global))
(declare-function egfx-browser--font-override-effective "egfx-browser-enhance" (&optional buf))
(declare-function egfx-browser-adblock-toggle-site "egfx-browser-privacy" ())
(declare-function egfx-browser--adblock-site-allowed-p "egfx-browser-privacy" (url &optional profile-dir))
(declare-function egfx-browser-downloads "egfx-browser-downloads" (&optional full-buffer))
(declare-function egfx-browser-download-list "egfx-browser-downloads" ())
(declare-function egfx-browser-download-cancel "egfx-browser-downloads" (id))
(declare-function egfx-browser-download-clear "egfx-browser-downloads" ())
(declare-function egfx-browser--downloads-active-summary "egfx-browser-downloads" ())
(declare-function egfx-browser--downloads-progress-text "egfx-browser-downloads" (rec))
(declare-function egfx-browser--downloads-tramp-or-local-path "egfx-browser-downloads" (rec))
(declare-function egfx-browser--download-in-progress-p "egfx-browser-downloads" (rec))
(declare-function egfx-browser--download-reveal-label "egfx-browser-downloads" (&optional rec))
(declare-function egfx-browser--download-reveal-short-noun "egfx-browser-downloads" ())
(declare-function egfx-browser--download-open-record "egfx-browser-downloads" (rec &optional action))
(declare-function egfx-browser--download-reveal-record "egfx-browser-downloads" (rec))
(declare-function egfx-browser--download-dired-record "egfx-browser-downloads" (rec))
(declare-function egfx-browser-bookmarks "egfx-browser-library" (&optional full-buffer))
(declare-function egfx-browser-history "egfx-browser-library" (&optional full-buffer))
(declare-function egfx-browser-bookmark-toggle "egfx-browser-library" (&optional edit))
(declare-function egfx-browser-bookmark-open-folder-as-group "egfx-browser-library" (folder))
(declare-function egfx-browser--omnibar-relative-time "egfx-browser-omnibar" (ts))
(declare-function egfx-browser--info-card-close "egfx-browser-popup" ())
(declare-function egfx-browser--session-toast-close "egfx-browser-popup" (&optional suppress-flush))
(declare-function egfx-browser-menu "egfx-browser-menu" ())
(declare-function egfx-browser-group-menu "egfx-browser-menu" ())
(declare-function egfx-browser--menu-view-data "egfx-browser-menu" (view &optional buf))
(declare-function egfx-browser--menu-all-search-items "egfx-browser-menu" (&optional buf))
(declare-function egfx-browser-group-add-tab "egfx-browser-tabs" (&optional group-id buffer))
(declare-function egfx-browser-group-remove-tab "egfx-browser-tabs" (&optional buffer))
(declare-function egfx-browser-group-set-color "egfx-browser-tabs" (group-id color))
(declare-function egfx-browser-group-new-tab "egfx-browser-tabs" (group-id &optional url))
(declare-function egfx-browser--client-memory-search-fast "egfx-browser-client"
                  (query &optional limit))
(declare-function egfx-browser--client-memory-status-fast "egfx-browser-client" ())
(declare-function egfx-browser--client-invalidate-memory-caches "egfx-browser-client" ())
(declare-function egfx-browser-server-connect "egfx-browser-client" ())
(declare-function egfx-browser--client-remote-entry-for "egfx-browser-client"
                  (profile-name &optional session-id))
(declare-function egfx-browser--start-page-url-p "egfx-browser-start" (url))
(declare-function egfx-browser--bookmarked-buffer-p "egfx-browser-app" (&optional buffer))

;; ---------------------------------------------------------------------------
;; Public Shell Customization (Zero `-mode' Suffixes)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-chrome-engine 'egaf
  "Rendering engine used for `egfx-browser' tab chrome and command palette.
- `egaf': 120 FPS hardware-accelerated EGAF GPU fluid shell on GUI frames
  (falls back automatically to `text' on TTY terminals).
- `text': Classic Emacs character `header-line', side-window, and `transient'."
  :type '(choice (const :tag "EGAF 120 FPS GPU fluid shell (default)" egaf)
                 (const :tag "Classic Emacs text chrome" text))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--shell-sync))
           (egfx-browser--shell-sync t)))
  :group 'egfx-browser)

(defcustom egfx-browser-narrow-drawer-threshold 'auto
  "Window width below which the sidebar opens as a floating overlay drawer.
Prevents side-by-side Emacs code + browser splits from squeezing web pages.
- `auto' (or nil, default): Automatically derives `~50em' (`900 dp' scaled by
  `egfx-browser--ui-scale').
- integer N: Threshold in Emacs character columns (like `split-width-threshold',
  e.g. 100).
- float F (0.0-1.0): Fraction of parent frame width.
- float F (>= 1.0): Multiple of frame font height (`em').
- `(dp . N)': Explicit logical pixels (scaled by OS DPI / font).
- `(px . N)' or `(text-pixels . N)': Raw unscaled frame pixels."
  :type '(choice (const :tag "Automatic (scale with DPI & font)" auto)
                 (integer :tag "Threshold in character columns (e.g. 100)")
                 (float :tag "Frame ratio (0.0-1.0) or em multiple (>= 1.0)")
                 (cons :tag "Logical pixels (dp)" (const dp) (integer :tag "dp"))
                 (cons :tag "Raw pixels (px)" (const px) (integer :tag "px")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--shell-sync))
           (egfx-browser--shell-sync t)))
  :group 'egfx-browser)

(defcustom egfx-browser-hover-preview t
  "When non-nil, hovering inactive top-bar tabs shows a live page preview card."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-show-mode-line t
  "When non-nil, keep Emacs's bottom `mode-line' visible on EGAF browser windows.
Defaults to t so Emacs window numbers (`winum'), project status, split-window
boundaries, and global mode-line segments stay visible.  Automatically hides
the window's `mode-line' during `<f11>' or HTML5 fullscreen (or on active EGAF
browser windows when customized to nil) and restores it immediately on exit or
buffer switch."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--shell-sync-window-mode-lines)
           (egfx-browser--shell-sync-window-mode-lines))
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--shell-sync))
           (egfx-browser--shell-sync t)))
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Internal Shell, Drawer, Preview, Omni-Switcher & Split-View State
;; ---------------------------------------------------------------------------

(defvar egfx-browser--force-egaf-shell nil
  "When bound non-nil in headless ERT tests, activates the EGAF shell on `'mock'.")

(defvar egfx-browser--shell-sidebar-expanded nil
  "Non-nil when the EGAF vertical sidebar / floating drawer is toggled open.")

(defvar egfx-browser--shell-earlier-expanded nil
  "Non-nil when the bottom `Earlier' auto-archive drawer is expanded.")

(defvar egfx-browser--shell-app nil
  "Persistent mounted `egaf-app' rendering the active browser chrome.")

(defvar egfx-browser--shell-buffer nil
  "Internal hidden buffer hosting `egfx-browser--shell-app'.")

(defvar egfx-browser--shell-last-style-sig nil
  "Cached `(FONT-STACK BASE-SZ PALETTE)' signature synced into live EGAF apps.")

(defvar egfx-browser--drawer-frame nil
  "Hide-and-reuse floating `child-frame' for `< 900px' narrow overlay drawer.")

(defvar egfx-browser--drawer-app nil
  "Mounted `egaf-app' inside `egfx-browser--drawer-frame'.")

(defvar egfx-browser--preview-frame nil
  "Hide-and-reuse floating `child-frame' for top-bar tab hover preview cards.")

(defvar egfx-browser--preview-app nil
  "Mounted `egaf-app' inside `egfx-browser--preview-frame'.")

(defvar egfx-browser--preview-timer nil
  "Debounce timer triggering top-bar tab hover preview cards.")

(defvar egfx-browser--preview-hide-timer nil
  "Short grace timer hiding the hover preview card when pointer leaves.")

(defvar egfx-browser--omni-frame nil
  "Hide-and-reuse centered floating `child-frame' for `egfx-browser-omni-switcher'.")

(defvar egfx-browser--omni-app nil
  "Mounted `egaf-app' driving `egfx-browser-omni-switcher'.")

(defvar egfx-browser--omni-open-p nil
  "Non-nil while the floating Omni-Switcher card is visible.")

(defvar egfx-browser--omni-parent-frame nil
  "Parent Emacs frame saved when `egfx-browser-omni-switcher' opens.")

(defvar egfx-browser--omni-source-window nil
  "Browser window saved when `egfx-browser-omni-switcher' opens.")

(defvar egfx-browser--info-egaf-frame nil
  "Hide-and-reuse centered floating `child-frame' for EGAF Page Info card.")

(defvar egfx-browser--info-egaf-app nil
  "Mounted `egaf-app' driving the EGAF Page Info card.")

(defvar egfx-browser--info-egaf-open-p nil
  "Non-nil while the EGAF Page Info card is visible.")

(defvar egfx-browser--info-egaf-parent nil
  "Parent Emacs frame saved when the EGAF Page Info card opens.")

(defvar egfx-browser--info-egaf-source-window nil
  "Browser window saved when the EGAF Page Info card opens.")

(defvar egfx-browser--info-egaf-emulation-map nil
  "Top-priority keymap active while the EGAF Page Info card is open.")

(defvar egfx-browser--info-egaf-emulation-alist nil
  "Emulation alist `(egfx-browser--info-egaf-open-p . MAP)' at top priority.")

(defvar egfx-browser--toast-egaf-frame nil
  "Hide-and-reuse top-right `child-frame' for EGAF Session Restore Toast.")

(defvar egfx-browser--toast-egaf-app nil
  "Mounted `egaf-app' driving the EGAF Session Restore Toast.")

(defvar egfx-browser--toast-egaf-open-p nil
  "Non-nil while the EGAF Session Restore Toast is visible.")

(defvar egfx-browser--toast-egaf-timer nil
  "Auto-dismiss timer for the EGAF Session Restore Toast.")

(defvar egfx-browser--toast-egaf-anchor-window nil
  "Anchor browser window for positioning the EGAF Session Restore Toast.")

(defvar egfx-browser--cmd-egaf-frame nil
  "Hide-and-reuse centered floating `child-frame' for the EGAF Command Palette.")

(defvar egfx-browser--cmd-egaf-app nil
  "Mounted `egaf-app' driving the EGAF GPU Command Palette.")

(defvar egfx-browser--cmd-egaf-open-p nil
  "Non-nil while the EGAF GPU Command Palette is visible.")

(defvar egfx-browser--cmd-egaf-parent nil
  "Parent Emacs frame saved when the EGAF Command Palette opens.")

(defvar egfx-browser--cmd-egaf-source-window nil
  "Browser window saved when the EGAF Command Palette opens.")

(defvar egfx-browser--cmd-egaf-source-buffer nil
  "Browser buffer saved when the EGAF Command Palette opens.")

(defvar egfx-browser--cmd-egaf-emulation-map nil
  "Top-priority keymap active while the EGAF Command Palette is open.")

(defvar egfx-browser--cmd-egaf-emulation-alist nil
  "Emulation alist `(egfx-browser--cmd-egaf-open-p . MAP)' at top priority.")

(defvar egfx-browser--toast-egaf-pending-perm nil
  "Pending permission response callback active in `egfx-browser--toast-egaf-app'.")

(defvar egfx-browser--find-egaf-frame nil
  "Hide-and-reuse top-right `child-frame' for the live EGAF Find Bar.")

(defvar egfx-browser--find-egaf-app nil
  "Mounted `egaf-app' driving the live top-right EGAF Find Bar.")

(defvar egfx-browser--find-egaf-open-p nil
  "Non-nil while the live top-right EGAF Find Bar is visible.")

(defvar egfx-browser--find-egaf-parent nil
  "Parent Emacs frame saved when the EGAF Find Bar opens.")

(defvar egfx-browser--find-egaf-source-window nil
  "Browser window saved when the EGAF Find Bar opens.")

(defvar egfx-browser--find-egaf-source-buffer nil
  "Browser buffer targeted by the active EGAF Find Bar.")

(defvar egfx-browser--find-egaf-emulation-map nil
  "Top-priority keymap active while the EGAF Find Bar holds keyboard focus.")

(defvar egfx-browser--find-egaf-emulation-alist nil
  "Emulation alist `(egfx-browser--find-egaf-open-p . MAP)' at top priority.")

(defvar egfx-browser--ctx-menu-frame nil
  "Hide-and-reuse floating `child-frame' for EGAF right-click context menus.")

(defvar egfx-browser--ctx-menu-app nil
  "Mounted `egaf-app' driving EGAF right-click context menus.")

(defvar egfx-browser--ctx-menu-open-p nil
  "Non-nil while an EGAF right-click context menu is visible.")

(defvar egfx-browser--ctx-menu-parent nil
  "Parent Emacs frame saved when an EGAF context menu opens.")

(defvar egfx-browser--ctx-menu-source-window nil
  "Browser window saved when an EGAF context menu opens.")

(defvar egfx-browser--ctx-menu-emulation-map nil
  "Top-priority keymap active while an EGAF context menu is open.")

(defvar egfx-browser--ctx-menu-emulation-alist nil
  "Emulation alist `(egfx-browser--ctx-menu-open-p . MAP)' at top priority.")

(defvar egfx-browser--inline-url-open-p nil
  "Non-nil while the in-place topbar/sidebar inline URL editor is active.")

(defvar egfx-browser--inline-url-target-app nil
  "Live `egaf-app' (`shell' or `drawer') currently hosting inline URL input.")

(defvar egfx-browser--inline-url-source-buffer nil
  "Browser buffer targeted by the active inline URL editor.")

(defvar egfx-browser--inline-url-emulation-map nil
  "Top-priority keymap active while the inline URL editor is open.")

(defvar egfx-browser--inline-url-emulation-alist nil
  "Emulation alist `(egfx-browser--inline-url-open-p . MAP)' at top priority.")

(defvar egfx-browser--modal-scrim-canvas nil
  "Reusable transparent GPU backdrop scrim dimmed beneath centered modals.")

(defconst egfx-browser--modal-scrim-buffer-name " *egfx-browser-scrim*"
  "Canonical internal buffer name hosting the singleton modal backdrop scrim.")

(defvar egfx-browser--modal-scrim-buffer nil
  "Internal hidden buffer hosting `egfx-browser--modal-scrim-canvas'.")

(defconst egfx-browser--modal-scrim-dark-alpha 0.44
  "Subtle backdrop dimming opacity beneath centered modals in dark themes.")

(defconst egfx-browser--modal-scrim-light-alpha 0.24
  "Subtle backdrop dimming opacity beneath centered modals in light themes.")

(defconst egfx-browser--modal-scrim-z-index 250
  "GPU layer z-index placing the modal scrim above WebView and chrome bars.")

(defvar egfx-browser--split-secondary-buffer nil
  "Secondary `egfx-browser-mode' buffer paired side-by-side in Split View.")

(defvar egfx-browser--split-ratio 0.5
  "Horizontal fraction `(0.25..0.75)' allocated to the left Split View pane.")

(defvar egfx-browser--split-focused-pane 'primary
  "Currently active pane symbol in Split View (`primary' or `secondary').")

(defvar egfx-browser--thumb-timers (make-hash-table :test #'eq)
  "Per-buffer debounce timers scheduling async WebView PNG thumbnail snapshots.")

(defvar egfx-browser--shell-sync-timer nil
  "Coalesced 0ms timer synchronizing EGAF shell and WebView geometry.")

(defvar egfx-browser--drag-tab-state nil
  "Active horizontal top-bar drag state `(:buf BUF :start-x X)' or nil.")

;; ---------------------------------------------------------------------------
;; Emacs Frame Font Stack & 1:1 Original `egfx-browser--chrome-palette' Bridge
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-ui-scale-override ()
  "Return per-app UI scale override for browser EGAF apps (`inherit' default)."
  (if (boundp 'egfx-browser-ui-scale)
      egfx-browser-ui-scale
    'inherit))

(defun egfx-browser--shell-modal-size (dp-w dp-h &optional parent)
  "Return scaled `(WIDTH . HEIGHT)' for a floating modal clamped inside PARENT."
  (let* ((f (or (and (framep parent) (frame-live-p parent)
                     (or (frame-parent parent) parent))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (sc (egfx-browser--ui-scale f))
         (fw (if (and f (display-graphic-p f))
                 (max (round (* 280.0 sc)) (- (frame-pixel-width f) (round (* 32.0 sc))))
               (round (* 1248.0 sc))))
         (fh (if (and f (display-graphic-p f))
                 (max (round (* 180.0 sc)) (- (frame-pixel-height f) (round (* 48.0 sc))))
               (round (* 752.0 sc)))))
    (cons (min fw (round (* (float dp-w) sc)))
          (min fh (round (* (float dp-h) sc))))))

(defun egfx-browser--shell-sync-child-canvas-size (frame app w h)
  "Resize child FRAME to W x H and match APP and its canvas to inner client edges."
  (let ((frame-resize-pixelwise t))
    (set-frame-size frame w h t)
    (let* ((ie (ignore-errors (frame-edges frame 'inner-edges)))
           (cw (if (and ie (> (- (nth 2 ie) (nth 0 ie)) 0))
                   (- (nth 2 ie) (nth 0 ie))
                 w))
           (ch (if (and ie (> (- (nth 3 ie) (nth 1 ie)) 0))
                   (- (nth 3 ie) (nth 1 ie))
                 h)))
      (when (egaf-live-p app)
        (setf (egaf-app-width app) (float cw)
              (egaf-app-height app) (float ch))
        (when-let* ((cv (egaf-canvas-of app)))
          (egfx-configure cv :width cw :height ch))))))

(defun egfx-browser--shell-effective-topbar-height (&optional frame win-h)
  "Return effective top-bar pixel height honoring `egfx-browser-topbar-height'."
  (let* ((classic-p (and (eq (egfx-browser--effective-chrome-layout) 'classic)
                         (not (and (fboundp 'egfx-browser--shell-sidebar-open-p)
                                   (egfx-browser--shell-sidebar-open-p)))))
         (spec (and (boundp 'egfx-browser-topbar-height)
                    egfx-browser-topbar-height))
         (eff-spec (if (and classic-p (or (null spec) (eq spec 'auto)))
                       'auto
                     spec)))
    (round (egfx-browser--resolve-dim
            eff-spec :axis 'y :default-dp (if classic-p 74.0 40.0)
            :container-px win-h
            :min-dp (if classic-p 64.0 24.0)
            :max-dp (if classic-p 112.0 72.0) :frame frame))))

(defun egfx-browser--shell-topbar-height-dp (&optional app)
  "Return effective top-bar height in logical EGAF `dp' units for APP."
  (let* ((win (and (fboundp 'egfx-browser--primary-browser-window)
                   (egfx-browser--primary-browser-window)))
         (frame (and (window-live-p win) (window-frame win)))
         (sc (max 0.5 (if (egaf-app-p app)
                          (egaf-app-effective-scale app)
                        (egfx-browser--ui-scale frame)))))
    (/ (float (egfx-browser--shell-effective-topbar-height frame)) sc)))

(defun egfx-browser--shell-effective-sidebar-width (&optional frame win-w)
  "Return effective sidebar pixel width honoring `egfx-browser-sidebar-width'."
  (let ((spec (and (boundp 'egfx-browser-sidebar-width)
                   egfx-browser-sidebar-width)))
    (round (egfx-browser--resolve-dim
            spec :axis 'x :default-dp 260.0 :container-px win-w
            :min-dp 180.0 :max-dp 420.0 :frame frame))))

(defun egfx-browser--shell-effective-narrow-threshold (&optional frame)
  "Return effective narrow-drawer width threshold in FRAME pixels."
  (let ((spec (and (boundp 'egfx-browser-narrow-drawer-threshold)
                   egfx-browser-narrow-drawer-threshold)))
    (round (egfx-browser--resolve-dim
            spec :axis 'x :default-dp 900.0 :min-dp 560.0 :frame frame))))

(defun egfx-browser--shell-effective-tab-max-width (strip-viewport-w vw &optional frame)
  "Return max tab width in logical `dp', or nil when `egfx-browser-tab-max-width'
is nil or `fill' (no cap, evenly fill visible strip)."
  (let ((spec (if (boundp 'egfx-browser-tab-max-width)
                  egfx-browser-tab-max-width
                'auto)))
    (unless (or (null spec) (eq spec 'fill))
      (let* ((sc (max 0.5 (egfx-browser--ui-scale frame)))
             (resolved-px (egfx-browser--resolve-dim
                           spec :axis 'x :default-dp 188.0
                           :container-px (and strip-viewport-w
                                              (* (float strip-viewport-w) sc))
                           :min-dp 96.0 :max-dp 360.0 :frame frame))
             (resolved-dp (/ resolved-px sc)))
        (if (< (float vw) 640.0)
            (min resolved-dp 144.0)
          resolved-dp)))))

(defun egfx-browser--shell-font-spec (&optional frame)
  "Return `(FONT-STACK . BASE-DP)' matching FRAME's real Latin + CJK fonts.
BASE-DP stays in logical 1x `dp' because EGAF scales the entire GPU scene
and rasterizes glyphs natively at `dp * ui-scale * OS-DPI'."
  (let* ((f (if (and (framep frame) (frame-live-p frame)) frame (selected-frame)))
         (def-fam (and (facep 'default)
                       (ignore-errors
                         (egfx-browser--font-family-name
                          (face-attribute 'default :family f t)))))
         (latin (or def-fam
                    (and (boundp 'egfx-browser-font-latin)
                         (egfx-browser--font-family-name egfx-browser-font-latin))))
         (cjk-live (when (and (display-graphic-p f) (fboundp 'font-at))
                     (ignore-errors
                       (egfx-browser--font-family-name (font-at 0 nil "中")))))
         (cjk-cfg (and (boundp 'egfx-browser-font-cjk)
                       (egfx-browser--font-family-name egfx-browser-font-cjk)))
         (parts nil)
         (base-px 13.5))
    (dolist (cand (list latin cjk-live cjk-cfg "LXGW WenKai" "PingFang SC"))
      (when (and (stringp cand)
                 (not (string-empty-p (string-trim cand)))
                 (not (member (string-trim cand) parts)))
        (push (string-trim cand) parts)))
    (cons (string-join (nreverse parts) ", ") base-px)))

(defun egfx-browser--shell-theme-tokens (&optional frame)
  "Build refined, theme-adaptive EGAF style tokens harmonized with FRAME."
  (let* ((pframe (or (and (framep frame) (frame-live-p frame)
                          (not (frame-parent frame)) frame)
                     (let ((sf (selected-frame)))
                       (or (frame-parent sf) sf))))
         (pal (egfx-browser--chrome-palette pframe))
         (fspec (egfx-browser--shell-font-spec pframe))
         (fstack (car fspec))
         (base-px (cdr fspec))
         (dark-p (plist-get pal :dark))
         (explicit-theme (and (boundp 'egfx-browser-chrome-theme)
                              (memq egfx-browser-chrome-theme '(dark light chrome))))
         (host-bg (if explicit-theme
                      (or (plist-get pal :toolbar-bg) (if dark-p "#202124" "#f1f3f5"))
                    (let ((v (and (facep 'default)
                                  (ignore-errors (face-background 'default pframe t)))))
                      (if (and (stringp v) (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" v))
                          v
                        (if dark-p "#263238" "#f8fafc")))))
         (fg (or (plist-get pal :fg) (if dark-p "#f1f3f4" "#1f2328")))
         (fgm (or (plist-get pal :fg-muted) (if dark-p "#c4c7cc" "#424a53")))
         (fgd (or (plist-get pal :fg-dim) (if dark-p "#8e99a2" "#656d76")))
         ;; Calm recessed chrome bar derived seamlessly from Emacs host `bg'.
         (tbg (if dark-p
                  (egfx-browser--color-blend host-bg "#0b1014" 0.32)
                (egfx-browser--color-blend host-bg "#0f172a" 0.055)))
         ;; Elevated matte active tab & selected row — lifted gently above `tbg'.
         (act-bg (if dark-p
                     (egfx-browser--color-blend host-bg fg 0.09)
                   "#ffffff"))
         ;; Soft translucent hover/chip/hairline surfaces (zero harsh chalk outlines).
         (surf2 (egaf-color-alpha fg (if dark-p 0.065 0.055)))
         (hbg (egaf-color-alpha fg (if dark-p 0.10 0.085)))
         (pbg (if dark-p
                  (egfx-browser--color-blend host-bg fg 0.06)
                "#ffffff"))
         (sunken-bg (if dark-p
                        (egfx-browser--color-blend tbg "#000000" 0.16)
                      "#ffffff"))
         (bdr-sub (egaf-color-alpha fg (if dark-p 0.08 0.10)))
         (bdr (egaf-color-alpha fg (if dark-p 0.14 0.16)))
         (bdr-modal (egaf-color-alpha fg (if dark-p 0.22 0.20)))
         (acc (or (plist-get pal :accent) (if dark-p "#8ab4f8" "#1a73e8")))
         (acc-fg (egfx-browser--contrast-fg acc))
         ;; Tasteful elevated primary action button (calm contrast, never glaring).
         (cta-bg (if dark-p
                     (egfx-browser--color-blend host-bg fg 0.19)
                   (egfx-browser--color-blend host-bg fg 0.84)))
         (cta-hov (if dark-p
                      (egfx-browser--color-blend host-bg fg 0.27)
                    (egfx-browser--color-blend host-bg fg 0.94)))
         (cta-fg (if dark-p fg "#ffffff"))
         (warn (or (plist-get pal :warn) (if dark-p "#fbbf24" "#b45309")))
         (ok (or (plist-get pal :ok) (if dark-p "#4ade80" "#15803d")))
         (err (or (plist-get pal :err) (if dark-p "#f87171" "#dc2626")))
         (priv (or (plist-get pal :priv) (if dark-p "#c084fc" "#7c3aed"))))
    (list :dark dark-p
          :font-sans fstack
          :font-mono fstack
          :shell-base-px base-px
          :bg tbg
          :surface tbg
          :surface-chrome tbg
          :surface-elevated act-bg
          :surface-2 surf2
          :surface-hover hbg
          :surface-active act-bg
          :pill-bg pbg
          :input-bg sunken-bg
          :border bdr
          :border-chrome bdr-sub
          :border-subtle bdr-sub
          :border-strong bdr-modal
          :border-modal bdr-modal
          :border-focus (egaf-color-alpha acc 0.55)
          :text fg
          :text-secondary fgm
          :text-muted fgd
          :text-subtle fgd
          :accent acc
          :accent-text acc-fg
          :cta-bg cta-bg
          :cta-hover cta-hov
          :cta-text cta-fg
          :warning warn
          :success ok
          :danger err
          :priv priv
          :radius-xs 2.0
          :radius-sm 3.0
          :radius-md 4.0
          :radius-lg 6.0
          :radius-control 3.0
          :radius-card 6.0
          :radius-badge 3.0)))

(defun egfx-browser--shell-sync-app-styles (&optional frame)
  "Synchronize ALL live EGAF browser apps & child-frames with FRAME theme."
  (let ((toks (egfx-browser--shell-theme-tokens frame)))
    (unless (equal toks egfx-browser--shell-last-style-sig)
      (setq egfx-browser--shell-last-style-sig toks)
      (let ((cbg (plist-get toks :surface-chrome))
            (cfg (plist-get toks :text)))
        (dolist (f (list egfx-browser--drawer-frame
                         egfx-browser--preview-frame
                         egfx-browser--omni-frame
                         egfx-browser--info-egaf-frame
                         egfx-browser--toast-egaf-frame
                         egfx-browser--cmd-egaf-frame
                         egfx-browser--find-egaf-frame
                         egfx-browser--ctx-menu-frame))
          (when (and (framep f) (frame-live-p f))
            (ignore-errors
              (modify-frame-parameters
               f `((background-color . ,cbg)
                   (foreground-color . ,cfg)))))))
      (dolist (a (list egfx-browser--shell-app
                       egfx-browser--drawer-app
                       egfx-browser--preview-app
                       egfx-browser--omni-app
                       egfx-browser--info-egaf-app
                       egfx-browser--toast-egaf-app
                       egfx-browser--cmd-egaf-app
                       egfx-browser--find-egaf-app
                       egfx-browser--ctx-menu-app))
        (when (egaf-live-p a)
          (egaf-set-style a :palette 'emacs :overrides toks)
          (ignore-errors (egaf-update a :rev #'1+))
          (ignore-errors (egaf-refresh a))))
      (when (fboundp 'egfx-browser--modal-scrim-sync)
        (egfx-browser--modal-scrim-sync)))))

(defun egfx-browser--shell-on-ui-scale-change ()
  "Propagate `egaf-scale' or `egfx-browser-ui-scale' to browser EGAF apps."
  (let ((ov (egfx-browser--shell-ui-scale-override)))
    (dolist (a (list egfx-browser--shell-app
                     egfx-browser--drawer-app
                     egfx-browser--preview-app
                     egfx-browser--omni-app
                     egfx-browser--info-egaf-app
                     egfx-browser--toast-egaf-app
                     egfx-browser--cmd-egaf-app
                     egfx-browser--find-egaf-app
                     egfx-browser--ctx-menu-app))
      (when (egaf-live-p a)
        (egaf-set-scale a ov)))
    (when (and egfx-browser--find-egaf-open-p
               (fboundp 'egfx-browser--find-egaf-sync-geometry))
      (egfx-browser--find-egaf-sync-geometry))
    (when (and egfx-browser--omni-open-p
               (not egfx-browser--force-egaf-shell)
               (framep egfx-browser--omni-frame)
               (frame-live-p egfx-browser--omni-frame)
               (frame-visible-p egfx-browser--omni-frame))
      (let* ((frame-resize-pixelwise t)
             (parent (or egfx-browser--omni-parent-frame (selected-frame)))
             (win (if (window-live-p egfx-browser--omni-source-window)
                      egfx-browser--omni-source-window
                    (selected-window)))
             (msz (egfx-browser--shell-modal-size 780 496 parent)))
        (egfx-browser--shell-sync-child-canvas-size
         egfx-browser--omni-frame egfx-browser--omni-app (car msz) (cdr msz))
        (egfx-browser--popup-center-frame egfx-browser--omni-frame win)
        (when (fboundp 'egfx-refresh) (egfx-refresh))
        (when (egaf-live-p egfx-browser--omni-app)
          (egaf-refresh egfx-browser--omni-app))))
    (when (and egfx-browser--cmd-egaf-open-p
               (fboundp 'egfx-browser--cmd-egaf-sync-geometry))
      (egfx-browser--cmd-egaf-sync-geometry))
    (when (and (fboundp 'egfx-browser--all-buffers)
               (egfx-browser--all-buffers t))
      (when (fboundp 'egfx-browser--shell-sync)
        (egfx-browser--shell-sync t))
      (when (fboundp 'egfx-refresh)
        (run-at-time 0 nil #'egfx-refresh)))))

(add-hook 'egaf-scale-change-hook #'egfx-browser--shell-on-ui-scale-change)

;; ---------------------------------------------------------------------------
;; Pure 3-State Shell & Dual-WebView Split Geometry Engine
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-active-p (&optional window)
  "Return non-nil when the EGAF 120 FPS GPU chrome shell should drive WINDOW."
  (and (eq egfx-browser-chrome-engine 'egaf)
       (or egfx-browser--force-egaf-shell
           (let ((f (if (window-live-p window)
                        (window-frame window)
                      (selected-frame))))
             (and (not noninteractive)
                  (display-graphic-p f)
                  (egfx-available-p 'native-gpu f))))
       t))

(defun egfx-browser--shell-sidebar-open-p ()
  "Return non-nil when the EGAF sidebar or narrow floating drawer is open."
  (or egfx-browser--shell-sidebar-expanded
      (eq (egfx-browser--effective-chrome-layout) 'sidebar)))

(defun egfx-browser--window-viewport (win)
  "Resolve full-bleed viewport plist for live browser window WIN."
  (when (window-live-p win)
    (if (fboundp 'egfx-window-viewport)
        (egfx-window-viewport win)
      (let* ((frame (window-frame win))
             (edges (window-inside-pixel-edges win))
             (p-edges (window-pixel-edges win))
             (out-r (max 0 (- (nth 2 p-edges) (nth 2 edges))))
             (has-right-neighbor (not (window-at-side-p win 'right)))
             (cw (max 4 (or (ignore-errors (frame-char-width frame)) 7)))
             (need-div (and has-right-neighbor (< out-r 5)))
             (div-r (if (and need-div (= out-r 0)) 1 0))
             (hit-r (if need-div
                        (float (min (1- cw) (max 0 (- 6 out-r div-r))))
                      0.0)))
        (list :x (nth 0 edges)
              :y (nth 1 edges)
              :w (max 0 (- (nth 2 edges) (nth 0 edges)))
              :h (max 0 (- (nth 3 edges) (nth 1 edges)))
              :right-div div-r
              :right-hit-inset hit-r)))))

(defun egfx-browser--window-divider-insets (win)
  "Return `(DIV-VIS-R . HIT-R)' preserving Emacs right-neighbor resize border."
  (if-let* ((vp (egfx-browser--window-viewport win)))
      (cons (or (plist-get vp :right-div) 0)
            (float (or (plist-get vp :right-hit-inset) 0.0)))
    (cons 0 0.0)))

(cl-defun egfx-browser--compute-shell-geometry
    (win-x win-y win-w win-h
     &key (show-chrome t) sidebar-open split-active (split-ratio 0.5)
          (right-div 0) (right-hit 0.0) frame)
  "Compute deterministic 3-state fluid chrome and Split-View pixel rects.
Returns plist with `:mode' (`topbar', `sidebar', `drawer', or `none'),
`:chrome-rect', `:drawer-rect', `:content-rect', `:primary-rect',
`:secondary-rect', `:primary-hit-r', and `:secondary-hit-r'."
  (let* ((sc (egfx-browser--ui-scale frame))
         (top-h (egfx-browser--shell-effective-topbar-height frame win-h))
         (sb-w (egfx-browser--shell-effective-sidebar-width frame win-w))
         (right-side-p (and (boundp 'egfx-browser-sidebar-side)
                            (eq egfx-browser-sidebar-side 'right)))
         (narrow-th (egfx-browser--shell-effective-narrow-threshold frame))
         (usable-w (max 1 (- win-w right-div)))
         (usable-h (max 1 win-h))
         (mode (cond
                ((not show-chrome) 'none)
                ((and sidebar-open (>= win-w narrow-th)) 'sidebar)
                (sidebar-open 'drawer)
                (t 'topbar)))
         (eff-sb-w (min sb-w (max 1 (- usable-w (round (* 120.0 sc))))))
         (eff-dr-w (min (round (* 268.0 sc))
                        (max (round (* 190.0 sc))
                             (- usable-w (round (* 36.0 sc))))))
         (chrome-rect
          (pcase mode
            ('none nil)
            ('sidebar (if right-side-p
                          (list (+ win-x (- usable-w eff-sb-w)) win-y eff-sb-w usable-h)
                        (list win-x win-y eff-sb-w usable-h)))
            (_ (list win-x win-y usable-w
                     (min top-h (max 1 (- usable-h (round (* 40.0 sc)))))))))
         (drawer-rect
          (when (eq mode 'drawer)
            (if right-side-p
                (list (+ win-x (- usable-w eff-dr-w)) win-y eff-dr-w usable-h)
              (list win-x win-y eff-dr-w usable-h))))
         (content-rect
          (pcase mode
            ('none (list win-x win-y usable-w usable-h))
            ('sidebar
             (let ((cw (nth 2 chrome-rect)))
               (if right-side-p
                   (list win-x win-y (max 1 (- usable-w cw)) usable-h)
                 (list (+ win-x cw) win-y (max 1 (- usable-w cw)) usable-h))))
            (_
             (let ((ch (nth 3 chrome-rect)))
               (list win-x (+ win-y ch) usable-w (max 1 (- usable-h ch)))))))
         (cx (nth 0 content-rect))
         (cy (nth 1 content-rect))
         (cw (nth 2 content-rect))
         (ch (nth 3 content-rect))
         (ratio (max 0.25 (min 0.75 (float (or split-ratio 0.5)))))
         (can-split (and split-active (>= cw 320)))
         (gap 2)
         (left-w (if can-split
                     (max 140 (min (- cw 140 gap) (round (* (- cw gap) ratio))))
                   cw))
         (right-w (if can-split (max 1 (- cw left-w gap)) 0))
         (primary-rect (list cx cy left-w ch))
         (secondary-rect (when can-split
                           (list (+ cx left-w gap) cy right-w ch))))
    (list :mode mode
          :chrome-rect chrome-rect
          :drawer-rect drawer-rect
          :content-rect content-rect
          :primary-rect primary-rect
          :secondary-rect secondary-rect
          :primary-hit-r (if can-split 0.0 right-hit)
          :secondary-hit-r (if can-split right-hit 0.0))))

(defun egfx-browser--primary-browser-window (&optional frame)
  "Return the active visible window displaying an `egfx-browser-mode' buffer.
Preserves `egfx-browser--last-browser-window' when `selected-window' is a
transient native-split duplicate (`C-x 3' / `C-x 2') showing the exact same
browser buffer, preventing the chrome and WebView from ping-ponging across
windows when the user moves focus into the newly split window."
  (let* ((f (or frame
                (and egfx-browser--omni-open-p
                     (frame-live-p egfx-browser--omni-parent-frame)
                     egfx-browser--omni-parent-frame)
                (selected-frame)))
         (pip-f (and (boundp 'egfx-browser--pip-frame) egfx-browser--pip-frame))
         (sel (selected-window))
         (last egfx-browser--last-browser-window)
         (last-browser-p
          (and (window-live-p last)
               (eq (window-frame last) f)
               (not (eq f pip-f))
               (with-current-buffer (window-buffer last)
                 (derived-mode-p 'egfx-browser-mode))))
         (sel-browser-p
          (and (window-live-p sel)
               (eq (window-frame sel) f)
               (not (eq f pip-f))
               (with-current-buffer (window-buffer sel)
                 (derived-mode-p 'egfx-browser-mode))))
         (host (and sel-browser-p
                    (buffer-local-value 'egfx-browser--host-window
                                        (window-buffer sel))))
         (host-same-buf-p
          (and (window-live-p host)
               (not (eq host sel))
               (or (eq (window-frame host) f)
                   (and (null frame)
                        (memq (frame-visible-p (window-frame host)) '(t icon))))
               (not (eq (window-frame host) pip-f))
               (eq (window-buffer host) (window-buffer sel)))))
    (cond
     ;; Duplicate split clone of the exact same buffer: stay anchored on LAST or HOST!
     ((and last-browser-p sel-browser-p
           (not (eq sel last))
           (eq (window-buffer last) (window-buffer sel)))
      last)
     (host-same-buf-p host)
     (sel-browser-p sel)
     (last-browser-p last)
     (t
      (or (cl-find-if
           (lambda (w)
             (and (window-live-p w)
                  (not (eq (window-frame w) pip-f))
                  (with-current-buffer (window-buffer w)
                    (derived-mode-p 'egfx-browser-mode))))
           (window-list f 'no-minibuf))
          ;; When FRAME was omitted and another Emacs frame currently holds focus
          ;; (multi-frame or `emacs --daemon' workflow), prefer a `t'-visible
          ;; browser frame first, then fall back to an iconified (`icon') GUI
          ;; browser frame so minimizing never flips EGAF chrome back to text
          ;; `header-line-format'.  Hidden (`nil') popup frames stay excluded.
          (when (null frame)
            (or (and (window-live-p last)
                     (not (eq (window-frame last) pip-f))
                     (eq (frame-visible-p (window-frame last)) t)
                     (with-current-buffer (window-buffer last)
                       (derived-mode-p 'egfx-browser-mode))
                     last)
                (cl-loop for fr in (frame-list)
                         when (and (frame-live-p fr)
                                   (not (eq fr f))
                                   (not (eq fr pip-f))
                                   (eq (frame-visible-p fr) t))
                         thereis (cl-find-if
                                  (lambda (w)
                                    (and (window-live-p w)
                                         (with-current-buffer (window-buffer w)
                                           (derived-mode-p 'egfx-browser-mode))))
                                  (window-list fr 'no-minibuf)))
                (and (window-live-p last)
                     (not (eq (window-frame last) pip-f))
                     (eq (frame-visible-p (window-frame last)) 'icon)
                     (with-current-buffer (window-buffer last)
                       (derived-mode-p 'egfx-browser-mode))
                     last)
                (cl-loop for fr in (frame-list)
                         when (and (frame-live-p fr)
                                   (not (eq fr f))
                                   (not (eq fr pip-f))
                                   (eq (frame-visible-p fr) 'icon))
                         thereis (cl-find-if
                                  (lambda (w)
                                    (and (window-live-p w)
                                         (with-current-buffer (window-buffer w)
                                           (derived-mode-p 'egfx-browser-mode))))
                                  (window-list fr 'no-minibuf))))))))))

(defun egfx-browser--buffer-host-window (buffer)
  "Return the sticky non-PiP Emacs window hosting BUFFER's native WebView.
When native `C-x 3' / `C-x 2' splits clone BUFFER into a second window, keeps
BUFFER anchored on its existing `egfx-browser--host-window' while that window
remains live and still displays BUFFER.  Re-anchors cleanly as soon as the
original host window closes or switches to a different buffer."
  (when (buffer-live-p buffer)
    (let* ((pip-f (and (boundp 'egfx-browser--pip-frame) egfx-browser--pip-frame))
           (sticky (buffer-local-value 'egfx-browser--host-window buffer)))
      (if (and (window-live-p sticky)
               (not (eq (window-frame sticky) pip-f))
               (eq (window-buffer sticky) buffer))
          sticky
        (let* ((wins (cl-remove-if
                      (lambda (w)
                        (or (not (window-live-p w))
                            (eq (window-frame w) pip-f)))
                      (get-buffer-window-list buffer nil t)))
               (sel (selected-window))
               (win (cond
                     ((memq sel wins) sel)
                     (t (car wins)))))
          (when (window-live-p win)
            (with-current-buffer buffer
              (setq egfx-browser--host-window win)))
          win)))))

(defun egfx-browser--split-live-secondary (primary-buf)
  "Return live Split-View secondary buffer paired with PRIMARY-BUF, or nil."
  (let ((sec egfx-browser--split-secondary-buffer))
    (when (and (bufferp sec)
               (buffer-live-p sec)
               (not (eq sec primary-buf))
               (with-current-buffer sec (derived-mode-p 'egfx-browser-mode)))
      sec)))

(defun egfx-browser--window-shell-geometry (win)
  "Resolve live 3-state shell geometry plist for Emacs browser window WIN."
  (when-let* ((vp (egfx-browser--window-viewport win)))
    (let* ((buf (window-buffer win))
           (wx (plist-get vp :x))
           (wy (plist-get vp :y))
           (ww (max 1 (plist-get vp :w)))
           (wh (max 1 (plist-get vp :h)))
           (fs-active (plist-get (frame-parameter (window-frame win)
                                                  'egfx-browser-fullscreen-state)
                                 :active))
           (show-hl (and (not fs-active)
                         (with-current-buffer buf
                           (and (derived-mode-p 'egfx-browser-mode)
                                egfx-browser--show-header-line))))
           (sec (egfx-browser--split-live-secondary buf)))
      (egfx-browser--compute-shell-geometry
       wx wy ww wh
       :show-chrome show-hl
       :sidebar-open (egfx-browser--shell-sidebar-open-p)
       :split-active (and sec t)
       :split-ratio egfx-browser--split-ratio
       :right-div (or (plist-get vp :right-div) 0)
       :right-hit (float (or (plist-get vp :right-hit-inset) 0.0))
       :frame (window-frame win)))))

(defun egfx-browser--shell-strip-stale-header-line (win)
  "Ensure browser buffer in WIN never displays `header-line' alongside EGAF chrome."
  (when (window-live-p win)
    (let ((buf (window-buffer win)))
      (when (and (buffer-live-p buf)
                 (buffer-local-value 'header-line-format buf)
                 (with-current-buffer buf
                   (and (derived-mode-p 'egfx-browser-mode)
                        (not (and (boundp 'egfx-browser--pip-buffer)
                                  (eq buf egfx-browser--pip-buffer))))))
        (with-current-buffer buf
          (setq-local header-line-format nil))))))

(defun egfx-browser--window-primary-webview-rect (win &optional buffer)
  "Return primary WebView geometry plist for live browser window WIN."
  (when (window-live-p win)
    (let ((frame (window-frame win)))
      (if (and (egfx-browser--shell-active-p win)
               (eq win (egfx-browser--primary-browser-window frame)))
          (progn
            (egfx-browser--shell-strip-stale-header-line win)
            (let* ((geom (egfx-browser--window-shell-geometry win))
                   (r (plist-get geom :primary-rect))
                   (hit-r (plist-get geom :primary-hit-r))
                   (rx (nth 0 r)) (ry (nth 1 r))
                   (rw (nth 2 r)) (rh (nth 3 r)))
              (list :frame frame :window win :buffer buffer
                    :x rx :y ry :w rw :h rh
                    :clip (list rx ry rw rh)
                    :right-hit-inset hit-r
                    :visible (and (> rw 0) (> rh 0)
                                  (eq (frame-visible-p frame) t) t))))
        (when-let* ((vp (egfx-browser--window-viewport win)))
          (let* ((rx (plist-get vp :x))
                 (ry (plist-get vp :y))
                 (rw (max 0 (- (plist-get vp :w) (or (plist-get vp :right-div) 0))))
                 (rh (max 0 (plist-get vp :h)))
                 (hit-r (float (or (plist-get vp :right-hit-inset) 0.0))))
            (list :frame frame :window win :buffer buffer
                  :x rx :y ry :w rw :h rh
                  :clip (list rx ry rw rh)
                  :right-hit-inset hit-r
                  :visible (and (> rw 0) (> rh 0)
                                (eq (frame-visible-p frame) t) t))))))))

(defun egfx-browser--shell-webview-rect (buffer)
  "Custom `egfx' `:rect-fn' positioning BUFFER's native WebView container."
  (when (buffer-live-p buffer)
    (cond
     ((and (boundp 'egfx-browser--pip-buffer)
           (eq buffer egfx-browser--pip-buffer)
           (framep egfx-browser--pip-frame)
           (frame-live-p egfx-browser--pip-frame))
      (let* ((w (frame-root-window egfx-browser--pip-frame))
             (edges (window-inside-pixel-edges w))
             (x (nth 0 edges))
             (y (nth 1 edges))
             (pw (max 1 (- (nth 2 edges) x)))
             (ph (max 1 (- (nth 3 edges) y))))
        (list :frame egfx-browser--pip-frame :window w :buffer buffer
              :x x :y y :w pw :h ph :clip (list x y pw ph)
              :visible (eq (frame-visible-p egfx-browser--pip-frame) t))))
     ((let ((win (egfx-browser--buffer-host-window buffer)))
        (when (window-live-p win)
          (egfx-browser--window-primary-webview-rect win buffer))))
     ((eq buffer egfx-browser--split-secondary-buffer)
      (when-let* ((win (egfx-browser--primary-browser-window))
                  ((not (eq (window-buffer win) buffer)))
                  (frame (window-frame win))
                  (geom (egfx-browser--window-shell-geometry win))
                  (r (plist-get geom :secondary-rect)))
        (let ((rx (nth 0 r)) (ry (nth 1 r))
              (rw (nth 2 r)) (rh (nth 3 r))
              (hit-r (plist-get geom :secondary-hit-r)))
          (list :frame frame :window win :buffer buffer
                :x rx :y ry :w rw :h rh
                :clip (list rx ry rw rh)
                :right-hit-inset hit-r
                :visible (and (> rw 0) (> rh 0)
                              (eq (frame-visible-p frame) t) t)))))
     ((and (fboundp 'egfx-browser--transition-cover-window-for)
           (egfx-browser--transition-cover-window-for buffer))
      (let ((win (egfx-browser--transition-cover-window-for buffer)))
        (egfx-browser--window-primary-webview-rect win buffer))))))

(defun egfx-browser--spare-webview-rect ()
  "Return background geometry for the pre-warmed spare WebView, or nil.
Positions the spare behind the active primary WebView (`:z-index -10')
only while a live native WebView tab occupies the primary browser window."
  (when-let* ((win (egfx-browser--primary-browser-window))
              ((window-live-p win))
              ((egfx-browser--shell-active-p win))
              (frame (window-frame win))
              ((eq (frame-visible-p frame) t))
              (active-buf (window-buffer win))
              ((buffer-live-p active-buf))
              (active-cv (buffer-local-value 'egfx-browser--canvas active-buf))
              ((and active-cv (egfx-live-p active-cv)))
              (geom (egfx-browser--window-shell-geometry win))
              (r (plist-get geom :primary-rect)))
    (let ((rx (nth 0 r)) (ry (nth 1 r))
          (rw (nth 2 r)) (rh (nth 3 r)))
      (when (and (> rw 0) (> rh 0))
        (list :frame frame :window win
              :x rx :y ry :w rw :h rh
              :clip (list rx ry rw rh)
              :visible t)))))

(defun egfx-browser--shell-webview-target (buffer window)
  "Return `egfx-canvas' `:in' target for BUFFER mounted in WINDOW."
  (if (or (egfx-browser--shell-active-p window)
          egfx-browser--split-secondary-buffer)
      (list :buffer buffer
            :rect-fn (lambda () (egfx-browser--shell-webview-rect buffer)))
    window))

(defun egfx-browser--shell-chrome-rect ()
  "Custom `egfx' `:rect-fn' positioning the persistent EGAF chrome surface."
  (when-let* ((win (egfx-browser--primary-browser-window))
              ((egfx-browser--shell-active-p win))
              ((progn (egfx-browser--shell-strip-stale-header-line win) t))
              (frame (window-frame win))
              (geom (egfx-browser--window-shell-geometry win))
              (r (plist-get geom :chrome-rect)))
    (let ((rx (nth 0 r)) (ry (nth 1 r))
          (rw (nth 2 r)) (rh (nth 3 r)))
      (list :frame frame :window win :buffer egfx-browser--shell-buffer
            :x rx :y ry :w rw :h rh
            :clip (list rx ry rw rh)
            :visible (and (> rw 0) (> rh 0)
                          (eq (frame-visible-p frame) t) t)))))

;; ---------------------------------------------------------------------------
;; Async WebView PNG Viewport Thumbnail Cache (Zero Private-Tab Disk Writes)
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-thumb-dir ()
  "Return cache directory storing per-tab PNG viewport preview thumbnails."
  (let* ((nat-dir (directory-file-name (egfx-native-cache-dir)))
         (root (file-name-directory nat-dir)))
    (expand-file-name "tab-thumbs" root)))

(defun egfx-browser--shell-thumb-path (tab-id)
  "Return PNG file path for durable TAB-ID."
  (when (and (stringp tab-id) (not (string-empty-p tab-id)))
    (let ((safe (replace-regexp-in-string "[^A-Za-z0-9_-]" "_" tab-id)))
      (expand-file-name (concat safe ".png") (egfx-browser--shell-thumb-dir)))))

(defun egfx-browser--shell-existing-thumb (tab-id)
  "Return readable PNG thumbnail path for TAB-ID when already cached, or nil."
  (let ((p (egfx-browser--shell-thumb-path tab-id)))
    (when (and p (file-readable-p p) (> (or (file-attribute-size (file-attributes p)) 0) 64))
      p)))

(defvar egfx-browser--last-scroll-activity-time 0.0
  "Timestamp (`float-time') of the latest web page scroll activity.")

(declare-function egfx-browser--screenshot-to-file "egfx-browser-devtools"
                  (file full-page callback &optional max-width))

(defun egfx-browser--shell-capture-thumb (buf)
  "Asynchronously capture a 360px PNG thumbnail for live non-private BUF.
Defers capture while BUF is loading or actively scrolling so WebKit snapshots
never compete with 60/120 Hz scroll compositing."
  (when (and (not noninteractive)
             (buffer-live-p buf)
             (not (buffer-local-value 'egfx-browser--private buf))
             (egfx-browser--canvas-of buf))
    (if (or (buffer-local-value 'egfx-browser--loading buf)
            (< (- (float-time) egfx-browser--last-scroll-activity-time) 0.9))
        (egfx-browser--shell-schedule-thumb buf 0.95)
      (let* ((tid (egfx-browser--ensure-tab-id buf))
             (path (egfx-browser--shell-thumb-path tid))
             (url (or (buffer-local-value 'egfx-browser--url buf) "")))
        (when (and path
                   (not (string-empty-p url))
                   (not (string= url "about:blank")))
          (ignore-errors
            (let ((dir (file-name-directory path)))
              (unless (file-directory-p dir)
                (make-directory dir t)
                (set-file-modes dir #o700))))
          (with-current-buffer buf
            (when (and (egfx-browser--canvas-of buf)
                       (fboundp 'egfx-browser--screenshot-to-file))
              (ignore-errors
                (egfx-browser--screenshot-to-file
                 path nil
                 (lambda (ok _out-path _err)
                   (when (and ok (file-exists-p path))
                     (ignore-errors (set-file-modes path #o600))
                     (when (and egfx-browser--preview-frame
                                (frame-live-p egfx-browser--preview-frame)
                                (frame-visible-p egfx-browser--preview-frame)
                                (egaf-live-p egfx-browser--preview-app))
                       (egaf-update egfx-browser--preview-app :rev #'1+))
                     (when (and egfx-browser--omni-open-p
                                (egaf-live-p egfx-browser--omni-app))
                       (egaf-update egfx-browser--omni-app :rev #'1+))))
                 360)))))))))

(defun egfx-browser--shell-schedule-thumb (buf &optional delay)
  "Schedule a debounced async thumbnail capture for BUF after DELAY seconds."
  (when (and (not noninteractive) (buffer-live-p buf))
    (when-let* ((old (gethash buf egfx-browser--thumb-timers)))
      (when (timerp old) (cancel-timer old)))
    (puthash buf
             (run-at-time (or delay 0.75) nil
                          (lambda ()
                            (remhash buf egfx-browser--thumb-timers)
                            (egfx-browser--shell-capture-thumb buf)))
             egfx-browser--thumb-timers)))

;; ---------------------------------------------------------------------------
;; Crisp 1:1 Pixel-Aligned Vector Icons (16x16 Integer Grid, Analytical SDF Arc)
;; & Real Cached 16x16 Website Favicons
;; ---------------------------------------------------------------------------

(defun egfx-browser--vec-back (color)
  "Render razor-sharp 1:1 `←' Back vector icon in opaque COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :line :x1 12.8 :y1 8.0 :x2 4.4 :y2 8.0
                         :stroke color :line-width 1.55)
                   (list :line :x1 7.8 :y1 4.0 :x2 3.8 :y2 8.0
                         :stroke color :line-width 1.55)
                   (list :line :x1 3.8 :y1 8.0 :x2 7.8 :y2 12.0
                         :stroke color :line-width 1.55)))))

(defun egfx-browser--vec-forward (color)
  "Render razor-sharp 1:1 `→' Forward vector icon in opaque COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :line :x1 3.2 :y1 8.0 :x2 11.6 :y2 8.0
                         :stroke color :line-width 1.55)
                   (list :line :x1 8.2 :y1 4.0 :x2 12.2 :y2 8.0
                         :stroke color :line-width 1.55)
                   (list :line :x1 12.2 :y1 8.0 :x2 8.2 :y2 12.0
                         :stroke color :line-width 1.55)))))

(defun egfx-browser--vec-reload (color)
  "Render smooth analytical SDF `↻' Reload vector icon in opaque COLOR.
Uses native GPU `:arc' + solid `:triangle' arrowhead (zero segmented kinks)."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :arc :cx 8.0 :cy 8.0 :r 5.55 :inner-r 4.05
                         :start 22.0 :sweep 296.0 :fill color)
                   (list :triangle :p0 '(13.4 2.4) :p1 '(13.4 6.2) :p2 '(9.6 6.2)
                         :fill color)))))

(defun egfx-browser--vec-stop (color &optional size)
  "Render crisp `×' Stop/Close vector icon in COLOR at SIZE."
  (let ((sz (float (or size 14.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :line :x1 4.2 :y1 4.2 :x2 11.8 :y2 11.8
                           :stroke color :line-width 1.5)
                     (list :line :x1 11.8 :y1 4.2 :x2 4.2 :y2 11.8
                           :stroke color :line-width 1.5))))))

(defun egfx-browser--vec-plus (color &optional size)
  "Render crisp `+' New-Tab vector icon in COLOR at SIZE."
  (let ((sz (float (or size 16.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :line :x1 8.0 :y1 3.2 :x2 8.0 :y2 12.8
                           :stroke color :line-width 1.55)
                     (list :line :x1 3.2 :y1 8.0 :x2 12.8 :y2 8.0
                           :stroke color :line-width 1.55))))))

(defun egfx-browser--vec-more (color &optional size)
  "Render crisp three-dot `⋯' More-Actions vector icon in COLOR at SIZE."
  (let ((sz (float (or size 14.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :circle :cx 3.5 :cy 8.0 :r 1.2 :fill color)
                     (list :circle :cx 8.0 :cy 8.0 :r 1.2 :fill color)
                     (list :circle :cx 12.5 :cy 8.0 :r 1.2 :fill color))))))

(defun egfx-browser--group-tone (gcol dark-p)
  "Return contrast-tuned accent tone for group color GCOL under DARK-P."
  (if dark-p
      gcol
    (egfx-browser--color-blend gcol "#000000" 0.24)))

(defun egfx-browser--vec-folder (stroke fill open-p &optional size)
  "Render a crisp pixel-aligned folder icon in STROKE / FILL.
When OPEN-P is non-nil, renders an open-pocket folder silhouette."
  (let ((sz (float (or size 15.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render
     (lambda (_w _h)
       (if open-p
           (list (list :rect :x 1.75 :y 2.75 :w 5.5 :h 2.6 :radius 0.9 :fill stroke)
                 (list :rect :x 1.75 :y 4.5 :w 12.5 :h 8.75 :radius 1.75
                       :stroke stroke :line-width 1.2)
                 (list :rect :x 1.75 :y 6.8 :w 12.5 :h 6.45 :radius 1.6
                       :fill fill :stroke stroke :line-width 1.3))
         (list (list :rect :x 1.75 :y 2.75 :w 5.5 :h 2.8 :radius 0.9 :fill stroke)
               (list :rect :x 1.75 :y 4.7 :w 12.5 :h 8.55 :radius 1.75
                     :fill fill :stroke stroke :line-width 1.3)))))))

(defun egfx-browser--vec-menu (color)
  "Render razor-sharp 1:1 three-bar `≡' Menu vector icon in COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :line :x1 2.8 :y1 4.25 :x2 13.2 :y2 4.25
                         :stroke color :line-width 1.5)
                   (list :line :x1 2.8 :y1 8.0 :x2 13.2 :y2 8.0
                         :stroke color :line-width 1.5)
                   (list :line :x1 2.8 :y1 11.75 :x2 13.2 :y2 11.75
                         :stroke color :line-width 1.5)))))

(defun egfx-browser--vec-sidebar (color)
  "Render razor-sharp 1:1 Sidebar toggle vector icon in COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :rect :x 2.0 :y 2.75 :w 12.0 :h 10.5 :radius 1.75
                         :stroke color :line-width 1.45)
                   (list :line :x1 6.0 :y1 3.0 :x2 6.0 :y2 13.0
                         :stroke color :line-width 1.4)))))

(defun egfx-browser--vec-split (color)
  "Render razor-sharp 1:1 side-by-side Split-View vector icon in COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :rect :x 2.0 :y 2.75 :w 12.0 :h 10.5 :radius 1.75
                         :stroke color :line-width 1.45)
                   (list :line :x1 8.0 :y1 3.0 :x2 8.0 :y2 13.0
                         :stroke color :line-width 1.4)))))

(defun egfx-browser--vec-star (color filled-p)
  "Render authentic 5-pointed star `☆' / `★' vector icon in COLOR."
  (egaf-vector
   :width 16.0 :height 16.0 :view-box '(0 0 16 16) :dom-ignore t
   :render
   (lambda (_w _h)
     (let ((pts '((8.0 1.8) (9.85 5.65) (14.1 6.2) (11.0 9.2) (11.75 13.45)
                  (8.0 11.45) (4.25 13.45) (5.0 9.2) (1.9 6.2) (6.15 5.65))))
       (if filled-p
           (let ((cx 8.0) (cy 8.15) (tris nil)
                 (ring (append pts (list (car pts)))))
             (while (cdr ring)
               (let ((a (car ring)) (b (cadr ring)))
                 (push (list :triangle :p0 (list cx cy) :p1 a :p2 b :fill color)
                       tris))
               (setq ring (cdr ring)))
             (nreverse tris))
         (list (list :polygon :points pts :stroke color :line-width 1.4)))))))

(defun egfx-browser--vec-speaker (color muted-p &optional compact-p)
  "Render speaker cone + sound waves (or `×' when MUTED-P) in COLOR."
  (let ((sz (if compact-p 14.0 16.0)))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 18 18) :dom-ignore t
     :render
     (lambda (_w _h)
       (let ((cone (list :polygon
                         :points '((2.4 6.6) (5.8 6.6) (10.0 3.2)
                                   (10.0 14.8) (5.8 11.4) (2.4 11.4))
                         :fill color)))
         (if muted-p
             (list cone
                   (list :line :x1 12.2 :y1 6.5 :x2 16.0 :y2 11.5
                         :stroke color :line-width 1.75)
                   (list :line :x1 16.0 :y1 6.5 :x2 12.2 :y2 11.5
                         :stroke color :line-width 1.75))
           (list cone
                 (list :polyline :points '((12.3 6.3) (13.6 9.0) (12.3 11.7))
                       :stroke color :line-width 1.65)
                 (list :polyline :points '((14.5 4.4) (16.3 9.0) (14.5 13.6))
                       :stroke color :line-width 1.65))))))))

(defun egfx-browser--vec-lock (color)
  "Render crisp HTTPS padlock vector icon in COLOR."
  (egaf-vector
   :width 14.0 :height 14.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :rect :x 3.4 :y 7.4 :w 9.2 :h 6.6 :radius 1.4
                         :stroke color :line-width 1.5)
                   (list :polyline :points '((5.3 7.4) (5.3 5.2) (6.4 3.6)
                                             (9.6 3.6) (10.7 5.2) (10.7 7.4))
                         :stroke color :line-width 1.5)))))

(defun egfx-browser--vec-tune (color)
  "Render crisp Page Controls sliders vector icon in COLOR."
  (egaf-vector
   :width 15.0 :height 15.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :line :x1 2.4 :y1 5.0 :x2 7.8 :y2 5.0
                         :stroke color :line-width 1.45)
                   (list :line :x1 12.2 :y1 5.0 :x2 13.6 :y2 5.0
                         :stroke color :line-width 1.45)
                   (list :circle :cx 10.0 :cy 5.0 :r 2.0
                         :stroke color :line-width 1.45)
                   (list :line :x1 2.4 :y1 11.0 :x2 3.8 :y2 11.0
                         :stroke color :line-width 1.45)
                   (list :line :x1 8.2 :y1 11.0 :x2 13.6 :y2 11.0
                         :stroke color :line-width 1.45)
                   (list :circle :cx 6.0 :cy 11.0 :r 2.0
                         :stroke color :line-width 1.45)))))

(defun egfx-browser--vec-alert (color)
  "Render crisp security warning/error alert triangle icon in COLOR."
  (egaf-vector
   :width 15.0 :height 15.0 :view-box '(0 0 16 16) :dom-ignore t
   :render (lambda (_w _h)
             (list (list :polygon :points '((8.0 2.3) (14.2 13.3) (1.8 13.3))
                         :stroke color :line-width 1.45)
                   (list :line :x1 8.0 :y1 6.0 :x2 8.0 :y2 9.4
                         :stroke color :line-width 1.55)
                   (list :circle :cx 8.0 :cy 11.35 :r 0.85 :fill color)))))

(defun egfx-browser--vec-globe (color &optional size)
  "Render clean web globe fallback vector icon in COLOR."
  (let ((sz (float (or size 15.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :circle :cx 8.0 :cy 8.0 :r 5.8
                           :stroke color :line-width 1.4)
                     (list :line :x1 2.4 :y1 8.0 :x2 13.6 :y2 8.0
                           :stroke color :line-width 1.25)
                     (list :polyline :points '((8.0 2.3) (6.1 5.2) (6.1 10.8) (8.0 13.7))
                           :stroke color :line-width 1.2)
                     (list :polyline :points '((8.0 2.3) (9.9 5.2) (9.9 10.8) (8.0 13.7))
                           :stroke color :line-width 1.2))))))

(defun egfx-browser--vec-doc (color &optional size)
  "Render clean local document fallback vector icon in COLOR."
  (let ((sz (float (or size 15.0))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :polygon :points '((3.5 2.2) (9.8 2.2) (12.5 4.9)
                                              (12.5 13.8) (3.5 13.8))
                           :stroke color :line-width 1.4)
                     (list :line :x1 5.6 :y1 7.6 :x2 10.4 :y2 7.6
                           :stroke color :line-width 1.3)
                     (list :line :x1 5.6 :y1 10.4 :x2 9.4 :y2 10.4
                           :stroke color :line-width 1.3))))))

(defun egfx-browser--vec-search (color &optional size)
  "Render crisp magnifying-glass vector icon in COLOR."
  (let ((sz (float (or size 14.5))))
    (egaf-vector
     :width sz :height sz :view-box '(0 0 16 16) :dom-ignore t
     :render (lambda (_w _h)
               (list (list :circle :cx 7.0 :cy 7.0 :r 4.4
                           :stroke color :line-width 1.65)
                     (list :line :x1 10.3 :y1 10.3 :x2 13.8 :y2 13.8
                           :stroke color :line-width 1.75))))))

(defun egfx-browser--shell-favicon (url st &optional private-p buf size)
  "Render contrast-adapted 16x16 website favicon for URL (honors `show-favicons')."
  (let* ((sz (float (or size 16.0)))
         (u (or url ""))
         (fgm (egaf-style-get st :text-secondary))
         (dark-p (egaf-style-get st :dark))
         (priv-col (or (egaf-style-get st :priv) "#c084fc")))
    (cond
     ((and (boundp 'egfx-browser-show-favicons) (not egfx-browser-show-favicons))
      nil)
     ((egfx-browser--start-page-url-p u)
      (egfx-browser--vec-globe fgm (max 14.0 (- sz 1.0))))
     (private-p
      (egaf-box :width sz :height sz :radius 4.0 :align 'center :justify 'center
                :flex-shrink 0.0 :bg (egaf-color-alpha priv-col 0.22)
        (egaf-text "P" :size (* sz 0.68) :weight 'bold :color priv-col :ellipsis nil)))
     ((string-prefix-p "file://" u)
      (egfx-browser--vec-doc fgm sz))
     (t
      (let* ((host (egfx-browser--short-host u))
             (info (and (fboundp 'egfx-browser--favicon-adapted-info)
                        (egfx-browser--favicon-adapted-info host dark-p private-p buf)))
             (fav (plist-get info :path))
             (fstyle (plist-get info :style)))
        (cond
         ((and (stringp fav) (not (string-empty-p fav)) (eq fstyle 'dark-opaque))
          (egaf-box :width (+ sz 2.0) :height (+ sz 2.0) :radius 4.0
                    :align 'center :justify 'center :flex-shrink 0.0
                    :border (list 1.0 (egaf-color-alpha "#ffffff" 0.24))
            (egaf-image fav :width sz :height sz :fit 'contain :radius 3.0)))
         ((and (stringp fav) (not (string-empty-p fav)) (eq fstyle 'light-opaque))
          (egaf-box :width (+ sz 2.0) :height (+ sz 2.0) :radius 4.0
                    :align 'center :justify 'center :flex-shrink 0.0
                    :border (list 1.0 (egaf-color-alpha "#000000" 0.16))
            (egaf-image fav :width sz :height sz :fit 'contain :radius 3.0)))
         ((and (stringp fav) (not (string-empty-p fav)))
          (egaf-image fav :width sz :height sz :fit 'contain :radius 3.0))
         (t
          (egfx-browser--vec-globe fgm sz))))))))

(defun egfx-browser--shell-icon-btn (id icon-node &rest props)
  "Render a clean borderless `28x28' ghost toolbar button around ICON-NODE."
  (let* ((st (plist-get props :style))
         (disabled (plist-get props :disabled))
         (active-p (plist-get props :active))
         (sz (float (or (plist-get props :size) 28.0)))
         (hov-bg (egaf-style-get st :surface-hover))
         (act-bg (egaf-style-get st :surface-2)))
    (egaf-box
     :key id :id id
     :width sz :height sz :radius 4.0
     :align 'center :justify 'center :flex-shrink 0.0
     :cursor (if disabled 'default 'pointer)
     :bg (if active-p act-bg 'transparent)
     :hover (unless disabled (list :bg hov-bg))
     :on-click (unless disabled (plist-get props :on-click))
     :on-pointer-up (plist-get props :on-pointer-up)
     icon-node)))

;; ---------------------------------------------------------------------------
;; Navigation Helpers & Native Right-Click Tab Context Menu
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-call-in-browser (fn)
  "Run zero-arg FN safely inside the active browser window outside minibuffers.
Schedules automatic echo-area cleanup for any notification emitted by FN."
  (let ((win (or (egfx-browser--primary-browser-window)
                 (egfx-browser--target-browser-window)
                 (selected-window))))
    (egfx-browser--run-outside-minibuffer
     win
     (lambda ()
       (egfx-browser--shell-hide-hover-preview)
       (when (window-live-p win)
         (let ((fr (window-frame win)))
           (when (and (frame-live-p fr) (not (eq (selected-frame) fr)))
             (select-frame fr)))
         (select-window win))
       (with-current-buffer (if (window-live-p win)
                                (window-buffer win)
                              (current-buffer))
         (when (and (derived-mode-p 'egfx-browser-mode)
                    (bound-and-true-p egfx-browser--web-focused)
                    (fboundp 'egfx-browser--release-web-focus))
           (egfx-browser--release-web-focus))
         (unwind-protect
             (if (commandp fn)
                 (call-interactively fn)
               (funcall fn))
           (egfx-browser--maybe-schedule-current-echo)))))))

(defun egfx-browser--shell-activate-tab (buf &optional from-drawer)
  "Switch active browser pane to BUF (capturing outgoing thumbnail first)."
  (egfx-browser--shell-call-in-browser
   (lambda ()
     (when-let* ((cur (egfx-browser--active-browser-buffer)))
       (unless (eq cur buf)
         (egfx-browser--shell-capture-thumb cur)))
     (when from-drawer
       (setq egfx-browser--shell-sidebar-expanded nil)
       (egfx-browser--shell-hide-drawer))
     (when (buffer-live-p buf)
       (if (and (eq egfx-browser--split-focused-pane 'secondary)
                (buffer-live-p egfx-browser--split-secondary-buffer)
                (not (eq buf (egfx-browser--active-browser-buffer))))
           (progn
             (setq egfx-browser--split-secondary-buffer buf)
             (egfx-browser--shell-ensure-split-mounted)
             (egfx-browser--shell-sync t))
         (egfx-browser--switch-browser-window-to buf))))))

(defun egfx-browser--shell-dispatch-tab-context-choice (buf gid has-grp pinned choice)
  "Execute right-click tab context-menu CHOICE on browser tab BUF."
  (when choice
    (egfx-browser--shell-call-in-browser
     (lambda ()
       (when (buffer-live-p buf)
         (pcase choice
           ('pin (egfx-browser--toggle-pin-buffer buf))
           ('mute (egfx-browser-toggle-mute-buffer buf))
           ('split (egfx-browser-split-view buf))
           ('dup (with-current-buffer buf (egfx-browser-duplicate)))
           ('suspend (egfx-browser--suspend-buffer buf)
                     (egfx-browser--refresh-all-chrome))
           ('earlier (egfx-browser-earlier-archive buf))
           ('group-new
            (let ((nm (string-trim (read-string "New tab group title: "))))
              (when (not (string-empty-p nm))
                (egfx-browser-group-create nm (list buf)))))
           (`(group-add . ,target-gid)
            (egfx-browser-group-add-tab target-gid buf))
           ('group-remove (egfx-browser-group-remove-tab buf))
           ('group-rename
            (let* ((cur-ttl (or (plist-get has-grp :title) ""))
                   (nt (string-trim (read-string "Rename tab group: " cur-ttl))))
              (when (not (string-empty-p nt))
                (egfx-browser-group-rename gid nt))))
           ('group-color
            (let ((current-prefix-arg nil))
              (egfx-browser-group-set-color
               gid
               (completing-read
                "Group color: "
                (mapcar #'car egfx-browser--group-color-choices)
                nil nil))))
           ('archive-group (egfx-browser-group-archive-to-bookmarks gid))
           ('ungroup (egfx-browser-group-ungroup gid))
           ('group-close (egfx-browser-group-close gid))
           ('close-others
            (dolist (ob (copy-sequence (egfx-browser--ordered-tabs)))
              (when (and (not (eq ob buf))
                         (not (buffer-local-value 'egfx-browser--pinned ob)))
                (egfx-browser--close-buffer ob))))
           ('close
            (if pinned
                (with-current-buffer buf (egfx-browser-close t))
              (egfx-browser--close-buffer buf)))))))))

(defun egfx-browser--shell-event-anchor-px (app ev &optional fallback-buf)
  "Convert EGAF pointer EVENT on APP into parent-frame pixel `(X . Y)'."
  (let ((ex (and (consp ev) (plist-get ev :x)))
        (ey (and (consp ev) (plist-get ev :y))))
    (cond
     ((and (numberp ex) (numberp ey) (egaf-live-p app))
      (let* ((sc (max 0.5 (egaf-app-effective-scale app)))
             (in-drawer-p (and (boundp 'egfx-browser--drawer-app)
                               (eq app egfx-browser--drawer-app)
                               (framep egfx-browser--drawer-frame)
                               (frame-live-p egfx-browser--drawer-frame)))
             (dpos (and in-drawer-p (ignore-errors (frame-position egfx-browser--drawer-frame))))
             (crect (unless in-drawer-p (egfx-browser--shell-chrome-rect)))
             (ox (if (consp dpos) (or (car dpos) 0) (or (plist-get crect :x) 0)))
             (oy (if (consp dpos) (or (cdr dpos) 0) (or (plist-get crect :y) 0))))
        (cons (+ ox (round (* sc (float ex))))
              (+ oy (round (* sc (float ey))) 4))))
     (fallback-buf
      (egfx-browser--shell-tab-anchor-px fallback-buf))
     (t nil))))

(defun egfx-browser--shell-tab-anchor-px (buf)
  "Return parent-frame pixel `(X . Y)' below tab pill BUF when laid out."
  (when (and (buffer-live-p buf) (egaf-live-p egfx-browser--shell-app))
    (let* ((tid (or (buffer-local-value 'egfx-browser--tab-id buf)
                    (buffer-name buf)))
           (r (or (egaf-layout-rect egfx-browser--shell-app
                                    (intern (format "shell-tab-%s" tid)))
                  (egaf-layout-rect egfx-browser--shell-app
                                    (intern (format "shell-pin-%s" tid)))
                  (egaf-layout-rect egfx-browser--shell-app
                                    (intern (format "sb-tab-%s" tid)))))
           (sc (max 0.5 (egaf-app-effective-scale egfx-browser--shell-app)))
           (crect (egfx-browser--shell-chrome-rect))
           (ox (or (plist-get crect :x) 0))
           (oy (or (plist-get crect :y) 0)))
      (when r
        (cons (+ ox (round (* sc (nth 0 r))))
              (+ oy (round (* sc (+ (nth 1 r) (nth 3 r))))))))))

(defun egfx-browser--shell-tab-context-menu (buf &optional anchor-px)
  "Open EGAF GPU (or fallback OS) right-click context menu for browser tab BUF."
  (when (and (buffer-live-p buf)
             (or egfx-browser--force-egaf-shell
                 (and (not noninteractive) (display-graphic-p))))
    (let* ((st (egfx-browser--tabs-buffer-snapshot buf))
           (title (egfx-browser--tab-display-title st))
           (pinned (plist-get st :pinned))
           (muted (plist-get st :muted))
           (gid (or (plist-get st :group-id) ""))
           (has-grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid)))
           (groups (egfx-browser-group-list))
           (other-groups (cl-remove-if
                          (lambda (g) (equal (plist-get g :group-id) gid))
                          groups)))
      (if (egfx-browser--shell-active-p)
          (let ((items
                 (append
                  (list (list :id 'pin :label (if pinned "Unpin Tab" "Pin Tab") :shortcut "x")
                        (list :id 'mute :label (if muted "Unmute Tab" "Mute Tab") :shortcut "m")
                        (list :id 'split :label "Open in Split View" :shortcut "|")
                        (list :id 'dup :label "Duplicate Tab" :shortcut "c")
                        (list :id 'suspend :label "Suspend Tab" :shortcut "z"))
                  (unless pinned
                    (list (list :id 'earlier :label "Move to Earlier")))
                  (list (list :id 'group-new :label "Add to New Group…" :shortcut "s n"
                              :separator-before t))
                  (mapcar (lambda (g)
                            (list :id (cons 'group-add (plist-get g :group-id))
                                  :label (format "Add to Group: %s" (plist-get g :title))))
                          other-groups)
                  (when has-grp
                    (list (list :id 'group-remove :label "Remove from Group" :shortcut "s r")
                          (list :id 'group-rename :label "Rename Group…" :shortcut "s R")
                          (list :id 'group-color :label "Change Group Color…" :shortcut "s C")
                          (list :id 'archive-group :label "Archive Group to Bookmarks" :shortcut "s A")
                          (list :id 'ungroup :label "Ungroup Tabs" :shortcut "s u")
                          (list :id 'group-close :label "Close Group" :shortcut "s X" :danger t)))
                  (list (list :id 'close-others :label "Close Other Unpinned Tabs"
                              :separator-before t)
                        (list :id 'close
                              :label (if pinned "Force Close Pinned Tab" "Close Tab")
                              :shortcut (unless pinned "q")
                              :danger t)))))
            (egfx-browser--ctx-menu-egaf-open
             title items
             (lambda (choice)
               (egfx-browser--shell-dispatch-tab-context-choice
                buf gid has-grp pinned choice))
             (or anchor-px
                 (let* ((win (egfx-browser--primary-browser-window))
                        (pf (and (window-live-p win) (window-frame win)))
                        (mp (ignore-errors (mouse-pixel-position))))
                   (unless (and pf (consp mp) (consp (cdr mp))
                                (numberp (cadr mp)) (numberp (cddr mp))
                                (or (eq (car mp) pf)
                                    (and (framep (car mp))
                                         (eq (frame-parent (car mp)) pf))))
                     (egfx-browser--shell-tab-anchor-px buf))))))
        (let* ((menu
                (list title
                      (append
                       (list "Tab Actions"
                             (cons (if pinned "Unpin Tab (x)" "Pin Tab (x)") 'pin)
                             (cons (if muted "Unmute Tab (m)" "Mute Tab (m)") 'mute)
                             (cons "Open in Split View (|)" 'split)
                             (cons "Duplicate Tab (c)" 'dup)
                             (cons "Suspend Tab (z)" 'suspend))
                       (unless pinned
                         (list (cons "Move to Earlier" 'earlier)))
                       (list (cons "Add to New Group… (s n)" 'group-new))
                       (mapcar (lambda (g)
                                 (cons (format "Add to Group: %s" (plist-get g :title))
                                       (cons 'group-add (plist-get g :group-id))))
                               other-groups)
                       (when has-grp
                         (list (cons "Remove from Group (s r)" 'group-remove)
                               (cons "Rename Group… (s R)" 'group-rename)
                               (cons "Change Group Color… (s C)" 'group-color)
                               (cons "Archive Group to Bookmarks (s A)" 'archive-group)
                               (cons "Ungroup Tabs (s u)" 'ungroup)
                               (cons "Close Group (s X)" 'group-close)))
                       (list (cons "Close Other Unpinned Tabs" 'close-others)
                             (cons (if pinned "Force Close Pinned Tab" "Close Tab (q)") 'close)))))
               (choice (ignore-errors (x-popup-menu t menu))))
          (egfx-browser--shell-dispatch-tab-context-choice
           buf gid has-grp pinned choice))))))

(defun egfx-browser--shell-dispatch-group-context-choice (gid ttl choice)
  "Execute right-click group context-menu CHOICE on tab group GID."
  (when choice
    (egfx-browser--shell-call-in-browser
     (lambda ()
       (pcase choice
         ('new-tab (egfx-browser-group-new-tab gid))
         ('toggle (egfx-browser-group-toggle-collapse gid))
         ('rename
          (let ((nt (string-trim (read-string "Rename tab group: " ttl))))
            (when (not (string-empty-p nt))
              (egfx-browser-group-rename gid nt))))
         ('color
          (egfx-browser-group-set-color
           gid
           (completing-read
            "Group color: "
            (mapcar #'car egfx-browser--group-color-choices)
            nil nil)))
         ('archive (egfx-browser-group-archive-to-bookmarks gid))
         ('ungroup (egfx-browser-group-ungroup gid))
         ('close (egfx-browser-group-close gid)))))))

(defun egfx-browser--shell-group-context-menu (gid &optional anchor-px)
  "Open EGAF GPU (or fallback OS) right-click context menu for tab group GID."
  (when (or egfx-browser--force-egaf-shell
            (and (not noninteractive) (display-graphic-p)))
    (when-let* ((grp (egfx-browser--group-get gid)))
      (let* ((ttl (or (plist-get grp :title) "Group"))
             (collapsed (plist-get grp :collapsed)))
        (if (egfx-browser--shell-active-p)
            (egfx-browser--ctx-menu-egaf-open
             (format "Group: %s" ttl)
             (list (list :id 'new-tab :label "New Tab in Group" :shortcut "s t")
                   (list :id 'toggle
                         :label (if collapsed "Expand Group" "Collapse Group")
                         :shortcut "s c")
                   (list :id 'rename :label "Rename Group…" :shortcut "s R"
                         :separator-before t)
                   (list :id 'color :label "Change Color…" :shortcut "s C")
                   (list :id 'archive :label "Archive to Bookmarks" :shortcut "s A")
                   (list :id 'ungroup :label "Ungroup Tabs" :shortcut "s u"
                         :separator-before t)
                   (list :id 'close :label "Close All Tabs in Group" :shortcut "s X"
                         :danger t))
             (lambda (choice)
               (egfx-browser--shell-dispatch-group-context-choice gid ttl choice))
             anchor-px)
          (let* ((menu
                  (list (format "Group: %s" ttl)
                        (list "Tab Group Actions"
                              (cons "New Tab in Group (s t)" 'new-tab)
                              (cons (if collapsed "Expand Group (s c)" "Collapse Group (s c)") 'toggle)
                              (cons "Rename Group… (s R)" 'rename)
                              (cons "Change Color… (s C)" 'color)
                              (cons "Archive to Bookmarks (s A)" 'archive)
                              (cons "Ungroup Tabs (s u)" 'ungroup)
                              (cons "Close All Tabs in Group (s X)" 'close))))
                 (choice (ignore-errors (x-popup-menu t menu))))
            (egfx-browser--shell-dispatch-group-context-choice gid ttl choice)))))))

(defun egfx-browser--shell-dispatch-space-context-choice (sid choice)
  "Execute right-click space context-menu CHOICE on workspace Space SID."
  (when choice
    (egfx-browser--shell-call-in-browser
     (lambda ()
       (pcase choice
         ('switch (egfx-browser-space-switch sid))
         ('configure
          (let* ((meta (egfx-browser--store-v4-ensure-session sid))
                 (lbl (read-string "Space label: " (or (plist-get meta :label) sid)))
                 (prof (read-string "Bound Cookie profile (empty = default): "
                                    (or (plist-get meta :profile) "")))
                 (prx (read-string "Bound proxy URL or \"direct\" (empty = global): "
                                   (or (plist-get meta :proxy) "")))
                 (col (read-string "Accent hex color (e.g. #38bdf8): "
                                   (or (plist-get meta :color) ""))))
            (egfx-browser-space-configure
             sid :label lbl :profile prof :proxy prx :color col)))
         ('fork (call-interactively #'egfx-browser-session-fork))
         ('delete
          (when (y-or-n-p (format "Delete Space \"%s\"? " sid))
            (egfx-browser-session-delete sid)
            (egfx-browser--refresh-all-chrome))))))))

(defun egfx-browser--shell-space-context-menu (sid &optional anchor-px)
  "Open EGAF GPU (or fallback OS) right-click context menu for workspace Space SID."
  (when (and (stringp sid)
             (or egfx-browser--force-egaf-shell
                 (and (not noninteractive) (display-graphic-p))))
    (let* ((cur (egfx-browser--active-session))
           (is-act (equal sid cur))
           (is-def (equal sid "default"))
           (is-rem (egfx-browser--store-remote-session-p sid)))
      (if (egfx-browser--shell-active-p)
          (let ((items
                 (append
                  (unless is-act
                    (list (list :id 'switch :label "Switch to Space")))
                  (unless is-rem
                    (list (list :id 'configure :label "Configure Space…")))
                  (when (and is-act (not is-rem))
                    (list (list :id 'fork :label "Fork / Duplicate Space…")))
                  (unless (or is-def is-rem)
                    (list (list :id 'delete :label "Delete Space…"
                                :danger t :separator-before t))))))
            (when items
              (egfx-browser--ctx-menu-egaf-open
               (format "Space: %s" sid) items
               (lambda (choice)
                 (egfx-browser--shell-dispatch-space-context-choice sid choice))
               anchor-px)))
        (let* ((menu
                (list (format "Space: %s" sid)
                      (append
                       (list "Space Actions")
                       (unless is-act
                         (list (cons "Switch to Space" 'switch)))
                       (unless is-rem
                         (list (cons "Configure Space (Label / Profile / Proxy / Color)…" 'configure)))
                       (when (and is-act (not is-rem))
                         (list (cons "Fork / Duplicate Space…" 'fork)))
                       (unless (or is-def is-rem)
                         (list (cons "Delete Space…" 'delete))))))
               (choice (ignore-errors (x-popup-menu t menu))))
          (egfx-browser--shell-dispatch-space-context-choice sid choice))))))

;; ---------------------------------------------------------------------------
;; Top-Bar Hover Thumbnail Preview Card (Hide-and-Reuse EGAF Child-Frame)
;; ---------------------------------------------------------------------------

(defun egfx-browser--preview-render (app st _vw _vh)
  "Render EGAF live WebView hover thumbnail preview card on APP with style ST."
  (let* ((title (or (egaf-get app :title) "New Tab"))
         (host (or (egaf-get app :host) ""))
         (url (or (egaf-get app :url) ""))
         (status (or (egaf-get app :status) ""))
         (thumb (egaf-get app :thumb))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (accent (egaf-style-get st :accent))
         (surf (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :input-bg))
         (bdr (egaf-style-get st :border)))
    (egaf-vstack :width 'fill :height 'fill :padding 8.0 :gap 7.0
                 :bg surf :border (list 1.0 bdr) :radius 6.0
      (if (and (stringp thumb) (file-readable-p thumb))
          (egaf-box :width 'fill :height 118.0 :radius 4.0 :overflow 'hidden
                    :bg surf2 :border (list 1.0 (egaf-style-get st :border-subtle))
            (egaf-image thumb :width 244.0 :height 118.0 :radius 4.0))
        (egaf-vstack :width 'fill :height 118.0 :radius 4.0 :align 'center
                     :justify 'center :gap 6.0 :bg surf2
                     :border (list 1.0 (egaf-style-get st :border-subtle))
          (egfx-browser--shell-favicon url st nil nil 24.0)
          (egaf-text (if (string-empty-p host) "Click to wake" host)
                     :size (- base-px 1.5)
                     :color (egaf-style-get st :text-secondary) :ellipsis t)))
      (egaf-vstack :width 'fill :gap 3.0
        (egaf-text title :size (- base-px 0.5) :weight 'semibold
                   :color (egaf-style-get st :text) :max-lines 1 :ellipsis t)
        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0
          (egaf-text host :size (- base-px 2.0)
                     :color (egaf-style-get st :text-muted) :ellipsis t)
          (egaf-text status :size (- base-px 2.0) :weight 'semibold
                     :color accent :flex-shrink 0.0))))))

(defun egfx-browser--shell-hide-hover-preview ()
  "Cancel timers and hide the top-bar hover thumbnail preview child-frame."
  (when (timerp egfx-browser--preview-timer)
    (cancel-timer egfx-browser--preview-timer)
    (setq egfx-browser--preview-timer nil))
  (when (timerp egfx-browser--preview-hide-timer)
    (cancel-timer egfx-browser--preview-hide-timer)
    (setq egfx-browser--preview-hide-timer nil))
  (when (and (framep egfx-browser--preview-frame)
             (frame-live-p egfx-browser--preview-frame)
             (frame-visible-p egfx-browser--preview-frame))
    (make-frame-invisible egfx-browser--preview-frame t)
    (when (fboundp 'egfx-refresh)
      (egfx-refresh))))

(defun egfx-browser--shell-show-hover-preview (buf anchor-x)
  "Display the live hover thumbnail preview card for BUF below ANCHOR-X."
  (when (and egfx-browser-hover-preview
             (not noninteractive)
             (display-graphic-p)
             (buffer-live-p buf)
             (not (eq buf (egfx-browser--active-browser-buffer))))
    (when-let* ((win (egfx-browser--primary-browser-window))
                (parent (window-frame win))
                ((frame-live-p parent)))
      (let* ((st (egfx-browser--tabs-buffer-snapshot buf))
             (tid (plist-get st :tab-id))
             (url (or (plist-get st :url) ""))
             (title (egfx-browser--tab-display-title st))
             (host (or (egfx-browser--short-host url) ""))
             (thumb (unless (plist-get st :private)
                      (egfx-browser--shell-existing-thumb tid)))
             (status (cond
                      ((plist-get st :playing-audio) "Playing audio")
                      ((plist-get st :muted) "Muted")
                      ((plist-get st :suspended) "Suspended · 0 MB")
                      ((not (plist-get st :live)) "Lazy background")
                      (t "Active")))
             (psz (egfx-browser--shell-modal-size 260 184 parent))
             (card-w (car psz))
             (card-h (cdr psz))
             (edges (window-inside-pixel-edges win))
             (wx (nth 0 edges))
             (wy (nth 1 edges))
             (ww (- (nth 2 edges) wx))
             (top-h (egfx-browser--shell-effective-topbar-height parent))
             (px (max wx (min (- (+ wx ww) card-w 6) (round anchor-x))))
             (py (+ wy top-h (round (* 4.0 (egfx-browser--ui-scale parent)))))
             (toks (egfx-browser--shell-theme-tokens parent)))
        (when (and (null thumb) (plist-get st :live) (not (plist-get st :private)))
          (egfx-browser--shell-capture-thumb buf))
        (unless (and (framep egfx-browser--preview-frame)
                     (frame-live-p egfx-browser--preview-frame)
                     (eq (frame-parent egfx-browser--preview-frame) parent))
          (when (egaf-live-p egfx-browser--preview-app)
            (ignore-errors (egaf-unmount egfx-browser--preview-app)))
          (setq egfx-browser--preview-app nil)
          (let ((frame-resize-pixelwise t)
                (pbuf (get-buffer-create " *egfx-browser-preview*")))
            (setq egfx-browser--preview-frame
                  (egfx-browser--popup-make-frame
                   parent :width 34 :height 11 :fringe 0
                   :bg (plist-get toks :surface-elevated)
                   :fg (plist-get toks :text)
                   :border-color (plist-get toks :border)
                   :extra-params `((width . (text-pixels . ,card-w))
                                   (height . (text-pixels . ,card-h))
                                   (internal-border-width . 0)
                                   (child-frame-border-width . 0))))
            (with-current-buffer pbuf
              (setq-local mode-line-format nil
                          header-line-format nil
                          cursor-type nil))
            (set-window-buffer (frame-root-window egfx-browser--preview-frame) pbuf)
            (setq egfx-browser--preview-app
                  (egaf-mount :name 'egfx-browser-preview
                              :buffer pbuf
                              :in egfx-browser--preview-frame
                              :palette 'emacs
                              :style-overrides toks
                              :scale (egfx-browser--shell-ui-scale-override)
                              :width card-w :height card-h
                              :state (list :title title :host host :url url
                                           :status status :thumb thumb :rev 0)
                              :render #'egfx-browser--preview-render))))
        (when (egaf-live-p egfx-browser--preview-app)
          (egaf-batch
            (egaf-set egfx-browser--preview-app :title title)
            (egaf-set egfx-browser--preview-app :host host)
            (egaf-set egfx-browser--preview-app :url url)
            (egaf-set egfx-browser--preview-app :status status)
            (egaf-set egfx-browser--preview-app :thumb thumb)))
        (let ((frame-resize-pixelwise t))
          (set-frame-size egfx-browser--preview-frame card-w card-h t)
          (when-let* ((cv (and (egaf-live-p egfx-browser--preview-app)
                               (egaf-canvas-of egfx-browser--preview-app))))
            (egfx-configure cv :width card-w :height card-h))
          (set-frame-position egfx-browser--preview-frame px py))
        (unless (frame-visible-p egfx-browser--preview-frame)
          (make-frame-visible egfx-browser--preview-frame))
        (when (eq (selected-frame) egfx-browser--preview-frame)
          (select-frame parent))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh))))))

(defun egfx-browser--shell-arm-hover-preview (app item-id buf)
  "Arm debounced hover preview timer for BUF anchored at ITEM-ID in APP."
  (unless egfx-browser--drag-tab-state
    (when (timerp egfx-browser--preview-hide-timer)
      (cancel-timer egfx-browser--preview-hide-timer)
      (setq egfx-browser--preview-hide-timer nil))
    (when (timerp egfx-browser--preview-timer)
      (cancel-timer egfx-browser--preview-timer))
    (setq egfx-browser--preview-timer
          (run-at-time
           0.26 nil
           (lambda ()
             (setq egfx-browser--preview-timer nil)
             (when (and (not egfx-browser--drag-tab-state)
                        (egaf-live-p app) (buffer-live-p buf))
               (let* ((win (egfx-browser--primary-browser-window))
                      (wx (if (window-live-p win)
                              (nth 0 (window-inside-pixel-edges win))
                            0))
                      (r (egaf-layout-rect app item-id))
                      (sc (egaf-app-effective-scale app))
                      (ax (+ wx (if r (* (nth 0 r) sc) (* 40.0 sc)))))
                 (egfx-browser--shell-show-hover-preview buf ax))))))))

(defun egfx-browser--shell-disarm-hover-preview ()
  "Cancel pending hover timer and fade out any visible preview card."
  (when (timerp egfx-browser--preview-timer)
    (cancel-timer egfx-browser--preview-timer)
    (setq egfx-browser--preview-timer nil))
  (when (and (framep egfx-browser--preview-frame)
             (frame-live-p egfx-browser--preview-frame)
             (frame-visible-p egfx-browser--preview-frame))
    (when (timerp egfx-browser--preview-hide-timer)
      (cancel-timer egfx-browser--preview-hide-timer))
    (setq egfx-browser--preview-hide-timer
          (run-at-time 0.10 nil #'egfx-browser--shell-hide-hover-preview))))

;; ---------------------------------------------------------------------------
;; Complete Active-Page Status Badges & Right-Side Dynamic Controls
;; (100% Feature Parity with `egfx-browser--header-line')
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-chip (id label bg-col fg-col base-px on-click &optional on-right)
  "Render a crisp `3px'-radius architectural status badge LABEL."
  (egaf-box
   :key id :id id
   :height 21.0 :padding '(0 6) :radius 3.0
   :align 'center :justify 'center :flex-shrink 0.0
   :cursor (if on-click 'pointer 'default)
   :bg bg-col
   :hover (when on-click
            (list :bg (egfx-browser--color-blend bg-col fg-col 0.14)))
   :on-click (when on-click
               (lambda (ev)
                 (egaf-stop-propagation ev)
                 (egfx-browser--shell-call-in-browser on-click)))
   :on-pointer-up (when on-right
                    (lambda (ev)
                      (when (eq (plist-get ev :button) 'right)
                        (egaf-stop-propagation ev)
                        (egfx-browser--shell-call-in-browser on-right))))
   (egaf-text label :size (- base-px 2.0) :weight 'bold :color fg-col :ellipsis nil)))

(defun egfx-browser--shell-active-badges (active st base-px &optional omit-security)
  "Build clickable state & site-override badge nodes for ACTIVE browser buffer.
When OMIT-SECURITY is non-nil, omits the standalone HTTPS padlock icon (e.g.
when the sidebar renders the padlock inline inside the address box)."
  (when (buffer-live-p active)
    (with-current-buffer active
      (let* ((acc (egaf-style-get st :accent))
             (acc-fg (egaf-style-get st :accent-text))
             (warn (egaf-style-get st :warning))
             (warn-fg (egfx-browser--contrast-fg warn))
             (ok (egaf-style-get st :success))
             (ok-fg (egfx-browser--contrast-fg ok))
             (err (egaf-style-get st :danger))
             (err-fg (egfx-browser--contrast-fg err))
             (priv-col (or (egaf-style-get st :priv) "#c084fc"))
             (surf2 (egaf-style-get st :surface-2))
             (fg (egaf-style-get st :text))
             (fgm (egaf-style-get st :text-secondary))
             (start-p (egfx-browser--start-page-url-p egfx-browser--url))
             (sec-state (and (not start-p) (egfx-browser--security-state)))
             (out nil))
        ;; 1. Primary mode / attention state badge
        (cond
         (egfx-browser--need-human
          (let ((msg (truncate-string-to-width
                      (if (and (stringp egfx-browser--act-msg)
                               (not (string-empty-p egfx-browser--act-msg)))
                          egfx-browser--act-msg
                        "NEED HUMAN")
                      18 nil nil "…")))
            (push (egfx-browser--shell-chip
                   'shell-badge-human (concat "! " msg) warn warn-fg base-px
                   #'egfx-browser-tab-resolve-activity)
                  out)))
         (egfx-browser--syscall-recording
          (push (egfx-browser--shell-chip
                 'shell-badge-rec "REC" err err-fg base-px
                 #'egfx-browser-syscall-record)
                out))
         ((egfx-browser--keep-alive-p active)
          (push (egfx-browser--shell-chip
                 'shell-badge-keepalive "KEEP-ALIVE" acc acc-fg base-px
                 #'egfx-browser-keep-alive-toggle)
                out))
         (egfx-browser--passthrough
          (push (egfx-browser--shell-chip
                 'shell-badge-pass "PASS" warn warn-fg base-px
                 #'egfx-browser-focus-emacs)
                out))
         ((bound-and-true-p egfx-browser-caret-mode)
          (push (egfx-browser--shell-chip
                 'shell-badge-caret
                 (if (bound-and-true-p egfx-browser--caret-visual) "VISUAL" "CARET")
                 ok ok-fg base-px
                 #'egfx-browser-caret-exit)
                out))
         ((and egfx-browser--web-focused
               (or egfx-browser--input-active (not egfx-browser-auto-focus)))
          (push (egfx-browser--shell-chip
                 'shell-badge-input "INPUT" ok ok-fg base-px
                 #'egfx-browser-focus-emacs)
                out))
         (egfx-browser--suspended
          (push (egfx-browser--shell-chip
                 'shell-badge-susp "SUSP" surf2 fgm base-px
                 #'egfx-browser-reload)
                out)))
        ;; 2. Privacy, Profile & Site-Override badges
        (when egfx-browser--private
          (push (egfx-browser--shell-chip
                 'shell-badge-priv "PRIV" (egaf-color-alpha priv-col 0.22)
                 priv-col base-px nil)
                out))
        (when (and (not egfx-browser--private)
                   (stringp egfx-browser--profile-name)
                   (not (string-empty-p egfx-browser--profile-name))
                   (not (string= egfx-browser--profile-name "default"))
                   (not (and (fboundp 'egfx-browser--client-remote-entry-for)
                             (egfx-browser--client-remote-entry-for
                              egfx-browser--profile-name))))
          (push (egfx-browser--shell-chip
                 'shell-badge-profile (format "[%s]" egfx-browser--profile-name)
                 surf2 acc base-px nil)
                out))
        (when (and egfx-browser-adblock-enabled
                   (not start-p)
                   (fboundp 'egfx-browser--adblock-site-allowed-p)
                   (egfx-browser--adblock-site-allowed-p
                    egfx-browser--url egfx-browser--profile-dir))
          (push (egfx-browser--shell-chip
                 'shell-badge-adoff "AD-OFF" (egaf-color-alpha warn 0.20)
                 warn base-px #'egfx-browser-adblock-toggle-site)
                out))
        (when egfx-browser--reader-active
          (push (egfx-browser--shell-chip
                 'shell-badge-read "READ" (egaf-color-alpha acc 0.20)
                 acc base-px #'egfx-browser-reader-mode)
                out))
        (when (and (not start-p)
                   (fboundp 'egfx-browser--font-override-effective)
                   (egfx-browser--font-override-effective active))
          (push (egfx-browser--shell-chip
                 'shell-badge-font "Aa" surf2 fg base-px
                 #'egfx-browser-font-toggle)
                out))
        (when-let* ((pw-st (and (not start-p)
                                (fboundp 'egfx-browser--pw-chrome-badge-state)
                                (egfx-browser--pw-chrome-badge-state active))))
          (let ((pkind (plist-get pw-st :kind))
                (plbl (plist-get pw-st :label)))
            (push (egfx-browser--shell-chip
                   'shell-badge-pw plbl
                   (if (eq pkind 'save) acc surf2)
                   (if (eq pkind 'save) acc-fg acc)
                   base-px
                   (pcase pkind
                     ('save #'egfx-browser-password-save)
                     ('gen #'egfx-browser-password-generate)
                     (_ #'egfx-browser-password-fill))
                   (when (eq pkind 'save)
                     (lambda () (egfx-browser--pw-dismiss-pending nil active))))
                  out)))
        ;; 3. TLS / Security status indicator
        (cond
         ((and egfx-browser--last-error (plist-get egfx-browser--last-error :tls))
          (push (egfx-browser--shell-chip
                 'shell-badge-sec "!TLS" err err-fg base-px #'egfx-browser-page-info)
                out))
         ((and egfx-browser--last-error (plist-get egfx-browser--last-error :crash))
          (push (egfx-browser--shell-chip
                 'shell-badge-sec "!CRASH" err err-fg base-px #'egfx-browser-page-info)
                out))
         ((eq sec-state 'error)
          (push (egfx-browser--shell-chip
                 'shell-badge-sec "!ERR" err err-fg base-px #'egfx-browser-page-info)
                out))
         ((eq sec-state 'insecure)
          (push (egfx-browser--shell-chip
                 'shell-badge-sec "!HTTP" (egaf-color-alpha warn 0.22)
                 warn base-px #'egfx-browser-page-info)
                out))
         ((and (not omit-security) (eq sec-state 'secure))
          (push (egaf-box :key 'shell-badge-lock :id 'shell-badge-lock
                          :width 20.0 :height 20.0 :radius 3.0
                          :align 'center :justify 'center :flex-shrink 0.0
                          :cursor 'pointer :hover (list :bg surf2)
                          :on-click (lambda (ev)
                                      (egaf-stop-propagation ev)
                                      (egfx-browser--shell-call-in-browser
                                       #'egfx-browser-page-info))
                  (egfx-browser--vec-lock fgm))
                out)))
        (nreverse out)))))

(defun egfx-browser--shell-page-controls-info (active)
  "Return fixed-slot Page Controls metadata plist for ACTIVE browser buffer.
Keys: `:start-p', `:security' (`error', `insecure', `secure', or `local'),
`:dot-kind' (`warn', `priv', `accent', or nil), and `:overrides' (list of tags)."
  (if (not (buffer-live-p active))
      (list :start-p t :security 'local :dot-kind nil :overrides nil)
    (with-current-buffer active
      (let* ((url (or egfx-browser--url ""))
             (start-p (egfx-browser--start-page-url-p url))
             (sec-raw (and (not start-p) (egfx-browser--security-state)))
             (sec (cond
                   ((and egfx-browser--last-error
                         (or (plist-get egfx-browser--last-error :tls)
                             (plist-get egfx-browser--last-error :crash)))
                    'error)
                   ((eq sec-raw 'error) 'error)
                   ((eq sec-raw 'insecure) 'insecure)
                   ((eq sec-raw 'secure) 'secure)
                   (t 'local)))
             (priv-p (and egfx-browser--private t))
             (prof-p (and (not priv-p)
                          (stringp egfx-browser--profile-name)
                          (not (string-empty-p egfx-browser--profile-name))
                          (not (string= egfx-browser--profile-name "default"))
                          (not (and (fboundp 'egfx-browser--client-remote-entry-for)
                                    (egfx-browser--client-remote-entry-for
                                     egfx-browser--profile-name)))))
             (adoff-p (and egfx-browser-adblock-enabled
                           (not start-p)
                           (fboundp 'egfx-browser--adblock-site-allowed-p)
                           (egfx-browser--adblock-site-allowed-p
                            url egfx-browser--profile-dir)))
             (read-p (and egfx-browser--reader-active t))
             (font-p (and (not start-p)
                          (fboundp 'egfx-browser--font-override-effective)
                          (egfx-browser--font-override-effective active)))
             (zoom-p (and (numberp egfx-browser--zoom)
                          (> (abs (- egfx-browser--zoom 1.0)) 0.01)))
             (ka-p (and (fboundp 'egfx-browser--keep-alive-p)
                        (egfx-browser--keep-alive-p active)))
             (ov (delq nil
                       (list (when adoff-p "AD-OFF")
                             (when priv-p "PRIV")
                             (when font-p "Aa")
                             (when zoom-p (format "%d%%" (round (* 100.0 egfx-browser--zoom))))
                             (when read-p "READ")
                             (when ka-p "KEEP-ALIVE")
                             (when prof-p (format "[%s]" egfx-browser--profile-name)))))
             (dot-kind (cond
                        (adoff-p 'warn)
                        (priv-p 'priv)
                        (ov 'accent)
                        (t nil))))
        (list :start-p start-p :security sec :dot-kind dot-kind :overrides ov)))))

(defun egfx-browser--shell-right-global-nodes (active st vw base-px)
  "Build session/global right-side status pills (Remote/DL) that never jitter tabs."
  (when (and (buffer-live-p active) (>= vw 620.0))
    (with-current-buffer active
      (let* ((acc (egaf-style-get st :accent))
             (warn (egaf-style-get st :warning))
             (ok (egaf-style-get st :success))
             (surf2 (egaf-style-get st :surface-2))
             (out nil))
        ;; 1. Remote Browser Server P2P / SSH status pill (session-scoped)
        (when-let* ((rem (and (fboundp 'egfx-browser--client-remote-entry-for)
                              (egfx-browser--client-remote-entry-for
                               egfx-browser--profile-name
                               (egfx-browser--active-session)))))
          (let* ((rhost (or (alist-get 'host rem) "remote"))
                 (short-h (car (split-string rhost "@\\|\\.")))
                 (lstate (or (alist-get 'link_state rem) "connected"))
                 (tr (or (alist-get 'transport rem) "ssh"))
                 (p2p-p (string-match-p "p2p" tr))
                 (rtt (alist-get 'rtt_ms rem))
                 (offline-p (equal lstate "offline"))
                 (reconn-p (member lstate '("reconnecting" "syncing" "connecting")))
                 (lbl (cond (offline-p (format "%s:OFFLINE" short-h))
                            (reconn-p (format "%s:SYNC" short-h))
                            (t (format "%s:%s%s" short-h (if p2p-p "P2P" "SSH")
                                       (if (and (numberp rtt) (> rtt 0))
                                           (format " %dms" (max 1 (round rtt)))
                                         "")))))
                 (bcol (cond ((or offline-p reconn-p) warn) (p2p-p ok) (t acc))))
            (push (egfx-browser--shell-chip
                   'shell-btn-remote lbl surf2 bcol base-px
                   #'egfx-browser-remote-ports)
                  out)))
        ;; 2. Active Download progress pill (`↓ 42%', global across tabs)
        (let ((dls (and (fboundp 'egfx-browser--downloads-active-summary)
                        (egfx-browser--downloads-active-summary))))
          (when (and (stringp dls) (not (string-empty-p (string-trim dls))))
            (push (egfx-browser--shell-chip
                   'shell-btn-dl (string-trim dls) surf2 warn base-px
                   #'egfx-browser-downloads)
                  out)))
        (nreverse out)))))

(defun egfx-browser--shell-topbar-transient-nodes (active st base-px)
  "Build transient interactive mode & find pills for the non-reflowing topbar HUD.
Covers live keyboard/agent states (`! NEED HUMAN', `REC', `PASS', `CARET'/
`VISUAL', `INPUT') and active in-page Find (`/query 3/17') without altering
tab-strip layout width (0.0px tab jitter)."
  (when (buffer-live-p active)
    (with-current-buffer active
      (let* ((acc (egaf-style-get st :accent))
             (warn (egaf-style-get st :warning))
             (warn-fg (egfx-browser--contrast-fg warn))
             (ok (egaf-style-get st :success))
             (ok-fg (egfx-browser--contrast-fg ok))
             (err (egaf-style-get st :danger))
             (err-fg (egfx-browser--contrast-fg err))
             (surf2 (egaf-style-get st :surface-2))
             (out nil))
        (cond
         (egfx-browser--need-human
          (let ((msg (truncate-string-to-width
                      (if (and (stringp egfx-browser--act-msg)
                               (not (string-empty-p egfx-browser--act-msg)))
                          egfx-browser--act-msg
                        "NEED HUMAN")
                      18 nil nil "…")))
            (push (egfx-browser--shell-chip
                   'shell-badge-human (concat "! " msg) warn warn-fg base-px
                   #'egfx-browser-tab-resolve-activity)
                  out)))
         (egfx-browser--syscall-recording
          (push (egfx-browser--shell-chip
                 'shell-badge-rec "REC" err err-fg base-px
                 #'egfx-browser-syscall-record)
                out))
         (egfx-browser--passthrough
          (push (egfx-browser--shell-chip
                 'shell-badge-pass "PASS" warn warn-fg base-px
                 #'egfx-browser-focus-emacs)
                out))
         ((bound-and-true-p egfx-browser-caret-mode)
          (push (egfx-browser--shell-chip
                 'shell-badge-caret
                 (if (bound-and-true-p egfx-browser--caret-visual) "VISUAL" "CARET")
                 ok ok-fg base-px
                 #'egfx-browser-caret-exit)
                out))
         ((and egfx-browser--web-focused
               (or egfx-browser--input-active (not egfx-browser-auto-focus)))
          (push (egfx-browser--shell-chip
                 'shell-badge-input "INPUT" ok ok-fg base-px
                 #'egfx-browser-focus-emacs)
                out)))
        (when (and (not (egfx-browser--find-egaf-live-p))
                   (stringp egfx-browser--find-query)
                   (not (string-empty-p egfx-browser--find-query)))
          (let* ((cnt (cond
                       ((eq egfx-browser--find-found 'pending) " …")
                       ((> (or egfx-browser--find-count 0) 0)
                        (if (> (or egfx-browser--find-index 0) 0)
                            (format " %d/%d" egfx-browser--find-index egfx-browser--find-count)
                          (format " %d" egfx-browser--find-count)))
                       ((eq egfx-browser--find-found nil) " 0/0")
                       (t "")))
                 (qshort (truncate-string-to-width egfx-browser--find-query 14 nil nil "…"))
                 (fcol (if (eq egfx-browser--find-found nil) err acc)))
            (push (egfx-browser--shell-chip
                   'shell-btn-find (format "/%s%s" qshort cnt)
                   surf2 fcol base-px
                   #'egfx-browser-find-next #'egfx-browser-find-clear)
                  out)))
        (when-let* ((pw-st (and (fboundp 'egfx-browser--pw-chrome-badge-state)
                                (egfx-browser--pw-chrome-badge-state active))))
          (let ((pkind (plist-get pw-st :kind))
                (plbl (plist-get pw-st :label))
                (acc-fg (egaf-style-get st :accent-text)))
            (push (egfx-browser--shell-chip
                   'shell-btn-pw plbl
                   (if (eq pkind 'save) acc surf2)
                   (if (eq pkind 'save) acc-fg acc)
                   base-px
                   (pcase pkind
                     ('save #'egfx-browser-password-save)
                     ('gen #'egfx-browser-password-generate)
                     (_ #'egfx-browser-password-fill))
                   (when (eq pkind 'save)
                     (lambda () (egfx-browser--pw-dismiss-pending nil active))))
                  out)))
        (nreverse out)))))

(defun egfx-browser--shell-right-dynamic-nodes (active st vw base-px)
  "Build right-side dynamic status & control pills for `minimal' address bar."
  (when (and (buffer-live-p active) (>= vw 620.0))
    (with-current-buffer active
      (let* ((acc (egaf-style-get st :accent))
             (warn (egaf-style-get st :warning))
             (ok (egaf-style-get st :success))
             (err (egaf-style-get st :danger))
             (fgm (egaf-style-get st :text-secondary))
             (fgd (egaf-style-get st :text-muted))
             (surf2 (egaf-style-get st :surface-2))
             (out nil))
        ;; 1. Remote Browser Server P2P / SSH status pill
        (when-let* ((rem (and (fboundp 'egfx-browser--client-remote-entry-for)
                              (egfx-browser--client-remote-entry-for
                               egfx-browser--profile-name
                               (egfx-browser--active-session)))))
          (let* ((rhost (or (alist-get 'host rem) "remote"))
                 (short-h (car (split-string rhost "@\\|\\.")))
                 (lstate (or (alist-get 'link_state rem) "connected"))
                 (tr (or (alist-get 'transport rem) "ssh"))
                 (p2p-p (string-match-p "p2p" tr))
                 (rtt (alist-get 'rtt_ms rem))
                 (offline-p (equal lstate "offline"))
                 (reconn-p (member lstate '("reconnecting" "syncing" "connecting")))
                 (lbl (cond (offline-p (format "%s:OFFLINE" short-h))
                            (reconn-p (format "%s:SYNC" short-h))
                            (t (format "%s:%s%s" short-h (if p2p-p "P2P" "SSH")
                                       (if (and (numberp rtt) (> rtt 0))
                                           (format " %dms" (max 1 (round rtt)))
                                         "")))))
                 (bcol (cond ((or offline-p reconn-p) warn) (p2p-p ok) (t acc))))
            (push (egfx-browser--shell-chip
                   'shell-btn-remote lbl surf2 bcol base-px
                   #'egfx-browser-remote-ports)
                  out)))
        ;; 2. Active-page Audio Mute speaker button (minimal mode has no tab pills)
        (when (or egfx-browser--playing-audio egfx-browser--muted)
          (push (egfx-browser--shell-icon-btn
                 'shell-btn-audio
                 (egfx-browser--vec-speaker (if egfx-browser--muted fgd ok)
                                            egfx-browser--muted)
                 :style st :size 28.0
                 :on-click (lambda (_e)
                             (egfx-browser--shell-call-in-browser
                              #'egfx-browser-toggle-mute)))
                out))
        ;; 3. Non-100% Zoom badge (`125%' -> click resets to 100%)
        (when (and (numberp egfx-browser--zoom)
                   (> (abs (- egfx-browser--zoom 1.0)) 0.01))
          (push (egfx-browser--shell-chip
                 'shell-btn-zoom
                 (format "%d%%" (round (* 100.0 egfx-browser--zoom)))
                 surf2 fgm base-px #'egfx-browser-zoom-reset)
                out))
        ;; 4. Counted In-Page Find pill (`/query 3/17' -> left next, right clear)
        (when (and (not (egfx-browser--find-egaf-live-p))
                   (stringp egfx-browser--find-query)
                   (not (string-empty-p egfx-browser--find-query)))
          (let* ((cnt (cond
                       ((eq egfx-browser--find-found 'pending) " …")
                       ((> (or egfx-browser--find-count 0) 0)
                        (if (> (or egfx-browser--find-index 0) 0)
                            (format " %d/%d" egfx-browser--find-index egfx-browser--find-count)
                          (format " %d" egfx-browser--find-count)))
                       ((eq egfx-browser--find-found nil) " 0/0")
                       (t "")))
                 (qshort (truncate-string-to-width egfx-browser--find-query 14 nil nil "…"))
                 (fcol (if (eq egfx-browser--find-found nil) err acc)))
            (push (egfx-browser--shell-chip
                   'shell-btn-find (format "/%s%s" qshort cnt)
                   surf2 fcol base-px
                   #'egfx-browser-find-next #'egfx-browser-find-clear)
                  out)))
        (when-let* ((pw-st (and (fboundp 'egfx-browser--pw-chrome-badge-state)
                                (egfx-browser--pw-chrome-badge-state active))))
          (let ((pkind (plist-get pw-st :kind))
                (plbl (plist-get pw-st :label))
                (acc-fg (egaf-style-get st :accent-text)))
            (push (egfx-browser--shell-chip
                   'shell-btn-pw plbl
                   (if (eq pkind 'save) acc surf2)
                   (if (eq pkind 'save) acc-fg acc)
                   base-px
                   (pcase pkind
                     ('save #'egfx-browser-password-save)
                     ('gen #'egfx-browser-password-generate)
                     (_ #'egfx-browser-password-fill))
                   (when (eq pkind 'save)
                     (lambda () (egfx-browser--pw-dismiss-pending nil active))))
                  out)))
        ;; 5. Active Download progress pill (`↓ 42%')
        (let ((dls (and (fboundp 'egfx-browser--downloads-active-summary)
                        (egfx-browser--downloads-active-summary))))
          (when (and (stringp dls) (not (string-empty-p (string-trim dls))))
            (push (egfx-browser--shell-chip
                   'shell-btn-dl (string-trim dls) surf2 warn base-px
                   #'egfx-browser-downloads)
                  out)))
        (nreverse out)))))

;; ---------------------------------------------------------------------------
;; 120 FPS Cursor-Following Tab Drag & Group Drop Engine (Topbar + Sidebar)
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-drag-hit-group (app axis x y exclude-gid)
  "Return target group ID when pointer (X, Y) hovers a group badge/header in APP."
  (let ((prefix (if (eq axis 'x) "shell-grp-" "sb-grp-"))
        (pad 4.0)
        (hit nil))
    (dolist (g egfx-browser--tab-groups)
      (unless hit
        (let ((gid (plist-get g :group-id)))
          (when (and (stringp gid) (not (string-empty-p gid))
                     (not (equal gid exclude-gid)))
            (when-let* ((r (egaf-layout-rect app (intern (concat prefix gid)))))
              (let ((rx (- (nth 0 r) pad))
                    (ry (- (nth 1 r) pad))
                    (rw (+ (nth 2 r) (* 2.0 pad)))
                    (rh (+ (nth 3 r) (* 2.0 pad))))
                (when (and (>= x rx) (<= x (+ rx rw))
                           (>= y ry) (<= y (+ ry rh)))
                  (setq hit gid))))))))
    hit))

(defun egfx-browser--shell-drag-neighbor-center (app axis src-buf nbr-buf)
  "Return visual midpoint along AXIS of NBR-BUF (or its collapsed group tray)."
  (let* ((sgid (or (buffer-local-value 'egfx-browser--group-id src-buf) ""))
         (ngid (or (buffer-local-value 'egfx-browser--group-id nbr-buf) ""))
         (ngrp (and (not (string-empty-p ngid))
                    (not (equal sgid ngid))
                    (egfx-browser--group-get ngid)))
         (use-group (and ngrp (plist-get ngrp :collapsed)))
         (r (if use-group
                (egaf-layout-rect
                 app (intern (format "%s-%s"
                                     (if (eq axis 'x) "shell-tray" "sb-grp-box")
                                     ngid)))
              (let ((tid (or (buffer-local-value 'egfx-browser--tab-id nbr-buf)
                             (buffer-name nbr-buf))))
                (egaf-layout-rect
                 app (intern (format "%s-%s"
                                     (if (eq axis 'x) "shell-tab" "sb-tab")
                                     tid)))))))
    (when r
      (if (eq axis 'x)
          (+ (nth 0 r) (* 0.5 (nth 2 r)))
        (+ (nth 1 r) (* 0.5 (nth 3 r)))))))

(defun egfx-browser--shell-handle-tab-drag (app axis buf item-id ev)
  "Handle 120 FPS cursor-following drag for tab BUF along AXIS (`x' or `y')."
  (let ((phase (plist-get ev :phase))
        (ex (float (or (plist-get ev :x) 0.0)))
        (ey (float (or (plist-get ev :y) 0.0))))
    (pcase phase
      ('start
       (when (and (eq (or (plist-get ev :button) 'left) 'left)
                  (buffer-live-p buf)
                  (not (buffer-local-value 'egfx-browser--pinned buf)))
         (egfx-browser--shell-hide-hover-preview)
         (let* ((r (or (egaf-layout-rect app item-id)
                       (plist-get ev :rect)
                       (list ex ey (if (eq axis 'x) 188.0 240.0)
                             (if (eq axis 'x) 28.0 38.0))))
                (strip-r (and (eq axis 'x) (egaf-layout-rect app 'shell-top-tabs)))
                (strip-min (if strip-r (max 8.0 (- (float (nth 0 strip-r)) 4.0)) 8.0))
                (rx (float (nth 0 r)))
                (ry (float (nth 1 r)))
                (rw (float (nth 2 r)))
                (rh (float (nth 3 r)))
                (grab (if (eq axis 'x) (- ex rx) (- ey ry))))
           (setq egfx-browser--drag-tab-state
                 (list :buf buf :axis axis :grab-offset grab
                       :strip-min strip-min
                       :cur-x ex :cur-y ey
                       :tab-x rx :tab-y ry :tab-w rw :tab-h rh
                       :hover-group nil))
           (when (egaf-live-p app)
             (egaf-update app :rev #'1+)
             (when (egaf-app-dirty app)
               (ignore-errors (egaf-refresh app)))))))
      ('move
       (when (and egfx-browser--drag-tab-state
                  (eq (plist-get egfx-browser--drag-tab-state :buf) buf)
                  (eq (plist-get egfx-browser--drag-tab-state :axis) axis))
         (let* ((st egfx-browser--drag-tab-state)
                (grab (plist-get st :grab-offset))
                (tw (plist-get st :tab-w))
                (th (plist-get st :tab-h))
                (cur-gid (or (buffer-local-value 'egfx-browser--group-id buf) ""))
                (hover-gid (egfx-browser--shell-drag-hit-group app axis ex ey cur-gid))
                (ghost-pos (if (eq axis 'x) (- ex grab) (- ey grab)))
                (ghost-mid (+ ghost-pos (* 0.5 (if (eq axis 'x) tw th))))
                (reordered nil))
           (plist-put st :cur-x ex)
           (plist-put st :cur-y ey)
           (plist-put st :hover-group hover-gid)
           (unless hover-gid
             (let* ((ord (cl-remove-if
                          (lambda (x) (buffer-local-value 'egfx-browser--pinned x))
                          (egfx-browser--ordered-tabs)))
                    (idx (cl-position buf ord))
                    (len (length ord))
                    (cur-members (and (not (string-empty-p cur-gid))
                                      (egfx-browser--group-get cur-gid)
                                      (cl-remove-if-not
                                       (lambda (x)
                                         (equal (buffer-local-value 'egfx-browser--group-id x)
                                                cur-gid))
                                       ord)))
                    (chip-r (and (> (length cur-members) 1)
                                 (eq buf (car cur-members))
                                 (egaf-layout-rect
                                  app (intern (format "%s-%s"
                                                      (if (eq axis 'x) "shell-grp" "sb-grp")
                                                      cur-gid)))))
                    (chip-mid (and chip-r
                                   (if (eq axis 'x)
                                       (+ (nth 0 chip-r) (* 0.5 (nth 2 chip-r)))
                                     (+ (nth 1 chip-r) (* 0.5 (nth 3 chip-r))))))
                    (tray-r (and (> (length cur-members) 1)
                                 (eq buf (car (last cur-members)))
                                 (egaf-layout-rect
                                  app (intern (format "%s-%s"
                                                      (if (eq axis 'x) "shell-tray" "sb-grp-box")
                                                      cur-gid)))))
                    (tray-end (and tray-r
                                   (if (eq axis 'x)
                                       (+ (nth 0 tray-r) (nth 2 tray-r))
                                     (+ (nth 1 tray-r) (nth 3 tray-r)))))
                    (prev-b nil) (prev-mid nil)
                    (next-b nil) (next-mid nil))
               (when idx
                 (let ((i (1- idx)))
                   (while (and (>= i 0) (null prev-mid))
                     (let* ((cand (nth i ord))
                            (mid (egfx-browser--shell-drag-neighbor-center app axis buf cand)))
                       (when mid (setq prev-b cand prev-mid mid)))
                     (setq i (1- i))))
                 (let ((i (1+ idx)))
                   (while (and (< i len) (null next-mid))
                     (let* ((cand (nth i ord))
                            (mid (egfx-browser--shell-drag-neighbor-center app axis buf cand)))
                       (when mid (setq next-b cand next-mid mid)))
                     (setq i (1+ i))))
                 (cond
                  ;; Pop first member cleanly out to the left/top past its group badge
                  ((and chip-mid (< ghost-mid (- chip-mid 2.0)))
                   (with-current-buffer buf
                     (setq egfx-browser--group-id ""))
                   (egfx-browser--butler-prune-empty-groups)
                   (egfx-browser--session-mark-dirty)
                   (setq reordered t))
                  ;; Pop last member cleanly out to the right/bottom when at strip edge
                  ((and tray-end (null next-b) (> ghost-mid (+ tray-end 18.0)))
                   (with-current-buffer buf
                     (setq egfx-browser--group-id ""))
                   (egfx-browser--butler-prune-empty-groups)
                   (egfx-browser--session-mark-dirty)
                   (setq reordered t))
                  ((and prev-mid (< ghost-mid (- prev-mid 4.0)))
                   (setq reordered (egfx-browser--tab-reorder buf prev-b nil t)))
                  ((and next-mid (> ghost-mid (+ next-mid 4.0)))
                   (setq reordered (egfx-browser--tab-reorder buf next-b t t)))))))
           (when (egaf-live-p app)
             (egaf-update app :rev #'1+)
             (when (and reordered (egaf-app-dirty app))
               (ignore-errors (egaf-refresh app)))))))
      ('end
       (when (and egfx-browser--drag-tab-state
                  (eq (plist-get egfx-browser--drag-tab-state :buf) buf))
         (let* ((cur-gid (and (buffer-live-p buf)
                              (or (buffer-local-value 'egfx-browser--group-id buf) "")))
                (drop-gid (or (plist-get egfx-browser--drag-tab-state :hover-group)
                              (egfx-browser--shell-drag-hit-group app axis ex ey cur-gid))))
           (setq egfx-browser--drag-tab-state nil)
           (when (and drop-gid (buffer-live-p buf))
             (egfx-browser--shell-call-in-browser
              (lambda () (egfx-browser-group-add-tab drop-gid buf))))
           (when (egaf-live-p app)
             (egaf-update app :rev #'1+)
             (when (egaf-app-dirty app)
               (ignore-errors (egaf-refresh app))))))))))

;; ---------------------------------------------------------------------------
;; In-Place EGAF Inline URL Bar (`<f6>', Active-Tab Double-Click, Address Pill)
;; ---------------------------------------------------------------------------

(defun egfx-browser--inline-url-close ()
  "Exit in-place inline URL editing inside the EGAF chrome bar."
  (when egfx-browser--inline-url-open-p
    (let ((app egfx-browser--inline-url-target-app))
      (setq egfx-browser--inline-url-open-p nil
            egfx-browser--inline-url-target-app nil
            egfx-browser--inline-url-source-buffer nil
            egfx-browser--inline-url-emulation-alist nil
            emulation-mode-map-alists
            (delq 'egfx-browser--inline-url-emulation-alist emulation-mode-map-alists))
      (when (egaf-live-p app)
        (ignore-errors (egaf-focus app nil))
        (egaf-update app :rev #'1+))
      (egfx-browser--shell-bump)
      t)))

(defun egfx-browser--inline-url-submit (&optional new-tab-p)
  "Navigate active browser tab (or open NEW-TAB-P) to the inline URL input."
  (let* ((app egfx-browser--inline-url-target-app)
         (sbuf egfx-browser--inline-url-source-buffer)
         (val (string-trim
               (or (and (egaf-live-p app)
                        (egaf-untracked (egaf-get app :inline-url "")))
                   ""))))
    (egfx-browser--inline-url-close)
    (when (not (string-empty-p val))
      (egfx-browser--shell-call-in-browser
       (lambda ()
         (if (and (buffer-live-p sbuf) (not new-tab-p))
             (with-current-buffer sbuf
               (egfx-browser-goto val))
           (if new-tab-p
               (egfx-browser-open val)
             (egfx-browser-goto val))))))))

(defun egfx-browser--inline-url-self-insert ()
  "Insert typed ASCII or OS IME character into `shell-inline-url-input'."
  (let ((app egfx-browser--inline-url-target-app))
    (when (and egfx-browser--inline-url-open-p
               (egaf-live-p app)
               (characterp last-command-event)
               (>= last-command-event 32))
      (egaf-focus app 'shell-inline-url-input)
      (egaf-editable-type app 'shell-inline-url-input
                          (char-to-string last-command-event)))))

(defun egfx-browser--inline-url-edit-key (key-str)
  "Forward editing key KEY-STR into `shell-inline-url-input'."
  (let ((app egfx-browser--inline-url-target-app))
    (when (and egfx-browser--inline-url-open-p (egaf-live-p app))
      (egaf-focus app 'shell-inline-url-input)
      (egaf-dispatch-key app key-str))))

(defun egfx-browser--inline-url-yank ()
  "Paste top kill-ring / clipboard string into `shell-inline-url-input'."
  (let ((app egfx-browser--inline-url-target-app)
        (clip (ignore-errors (current-kill 0 t))))
    (when (and egfx-browser--inline-url-open-p
               (egaf-live-p app)
               (stringp clip)
               (not (string-empty-p clip)))
      (let ((clean (replace-regexp-in-string "[\r\n]+" " " clip)))
        (egaf-focus app 'shell-inline-url-input)
        (egaf-editable-type app 'shell-inline-url-input clean)))))

(defun egfx-browser--inline-url-build-keymap ()
  "Build top-priority emulation keymap while inline URL editing is active."
  (let* ((km (make-sparse-keymap))
         (self-cmd (lambda () (interactive) (egfx-browser--inline-url-self-insert))))
    (define-key km [down-mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let* ((pos (and (listp ev) (event-start ev)))
                         (w (and (consp pos) (posn-window pos))))
                    (unless (and (window-live-p w)
                                 (egaf-buffer-editor-p (window-buffer w)))
                      (egfx-browser--inline-url-close)))))
    (cl-loop for ch from 32 to 126 do (define-key km (vector ch) self-cmd))
    (define-key km [remap self-insert-command] self-cmd)
    (dolist (spec '(("DEL" . "DEL") ("<backspace>" . "DEL")
                    ("<delete>" . "<delete>") ("<deletechar>" . "<deletechar>")
                    ("C-d" . "C-d")
                    ("M-DEL" . "M-DEL") ("C-<backspace>" . "C-<backspace>")
                    ("<left>" . "C-b") ("C-b" . "C-b") ("M-b" . "M-b")
                    ("<right>" . "C-f") ("C-f" . "C-f") ("M-f" . "M-f")
                    ("C-a" . "C-a") ("<home>" . "C-a")
                    ("C-e" . "C-e") ("<end>" . "C-e")
                    ("C-k" . "C-k") ("C-u" . "C-u") ("C-w" . "C-w")
                    ("C-/" . "C-/") ("C-_" . "C-_") ("s-z" . "s-z")
                    ("C-c '" . "C-c '")
                    ("s-a" . "s-a") ("C-x h" . "s-a")))
      (let ((k (car spec)) (fwd (cdr spec)))
        (define-key km (kbd k)
                    (lambda () (interactive) (egfx-browser--inline-url-edit-key fwd)))))
    (dolist (yk '("C-y" "s-v" "C-v"))
      (define-key km (kbd yk) (lambda () (interactive) (egfx-browser--inline-url-yank))))
    (dolist (rk '("RET" "<return>"))
      (define-key km (kbd rk) (lambda () (interactive) (egfx-browser--inline-url-submit nil))))
    (dolist (nrk '("M-RET" "M-<return>" "S-RET" "S-<return>"))
      (define-key km (kbd nrk) (lambda () (interactive) (egfx-browser--inline-url-submit t))))
    (dolist (ck '("<escape>" "C-g" "<f6>"))
      (define-key km (kbd ck) (lambda () (interactive) (egfx-browser--inline-url-close))))
    (define-key km [t]
                (lambda ()
                  (interactive)
                  (when (and (characterp last-command-event)
                             (>= last-command-event 32))
                    (egfx-browser--inline-url-self-insert))))
    km))

(defun egfx-browser-inline-edit-url ()
  "Edit the current page's URL in place inside the EGAF top bar or sidebar.
Activated by `<f6>', double-clicking the active tab in `topbar', clicking the
persistent address bar in `classic'/`minimal', or clicking `URL' in `sidebar'.
Falls back to `egfx-browser-edit-url' when the EGAF shell is inactive."
  (interactive)
  (if (not (egfx-browser--shell-active-p))
      (call-interactively #'egfx-browser-edit-url)
    (if egfx-browser--inline-url-open-p
        (egfx-browser--inline-url-close)
      (egfx-browser--shell-hide-hover-preview)
      (egfx-browser--ctx-menu-egaf-close)
      (egfx-browser--find-egaf-close)
      (let* ((active (egfx-browser--active-browser-buffer))
             (raw-url (or (and (buffer-live-p active)
                               (buffer-local-value 'egfx-browser--url active))
                          ""))
             (init (if (egfx-browser--start-page-url-p raw-url) "" raw-url))
             (target-app (if (and (egfx-browser--shell-drawer-visible-p)
                                  (egaf-live-p egfx-browser--drawer-app))
                             egfx-browser--drawer-app
                           (egfx-browser--shell-ensure-app)))
             (km (egfx-browser--inline-url-build-keymap)))
        (when (and (buffer-live-p active)
                   (with-current-buffer active
                     (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)))
          (with-current-buffer active (egfx-browser-focus-emacs)))
        (setq egfx-browser--inline-url-open-p t
              egfx-browser--inline-url-target-app target-app
              egfx-browser--inline-url-source-buffer active
              egfx-browser--inline-url-emulation-map km
              egfx-browser--inline-url-emulation-alist
              (list (cons 'egfx-browser--inline-url-open-p km))
              emulation-mode-map-alists
              (cons 'egfx-browser--inline-url-emulation-alist
                    (delq 'egfx-browser--inline-url-emulation-alist
                          emulation-mode-map-alists)))
        (when (egaf-live-p target-app)
          (egaf-batch
            (egaf-set target-app :inline-url init)
            (egaf-update target-app :rev #'1+)
            (egaf-refresh target-app))
          (egaf-layout-rect target-app 'shell-inline-url-input)
          (egaf-focus target-app 'shell-inline-url-input)
          (unless (string-empty-p init)
            (egaf-dispatch-key target-app "s-a")))
        target-app))))

(defun egfx-browser--render-inline-url-bar (_app st height-dp _base-px)
  "Render the active in-place inline URL `egaf-ui-search-bar' of HEIGHT-DP."
  (let ((fg-sec (egaf-style-get st :text-secondary))
        (surf2 (egaf-style-get st :surface-2))
        (hov-bg (egaf-style-get st :surface-hover))
        (bdr-foc (or (egaf-style-get st :border-focus) (egaf-style-get st :accent))))
    (egaf-hstack :key 'shell-addr-bar :id 'shell-addr-bar
                 :flex 1.0 :height height-dp :gap 4.0 :align 'center
      (egaf-ui-search-bar
       :bind :inline-url :id 'shell-inline-url-box :input-id 'shell-inline-url-input
       :keycap nil :height height-dp :radius 4.0 :flex 1.0
       :placeholder "Enter URL or search query (RET to open, ESC to cancel)…"
       :style (append (list :border bdr-foc) st)
       :on-submit (lambda (_txt) (egfx-browser--inline-url-submit nil)))
      (egaf-box :id 'shell-inline-url-cancel
                :width height-dp :height height-dp :radius 4.0
                :align 'center :justify 'center :flex-shrink 0.0 :cursor 'pointer
                :bg surf2 :hover (list :bg hov-bg)
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (egfx-browser--inline-url-close))
        (egfx-browser--vec-stop fg-sec 11.0)))))

;; ---------------------------------------------------------------------------
;; Declarative EGAF 40px Single-Row & 74px Classic Two-Row Top Bar Renderer
;; ---------------------------------------------------------------------------

(defun egfx-browser--topbar-group-cap-width (gtitle member-count st base-px &optional cap-max)
  "Return exact logical `dp' width of topbar group cap for GTITLE / MEMBER-COUNT."
  (let* ((chip-font (egaf-style-get st :font-sans))
         (cnt-str (format "%d" member-count))
         (title-w (float (or (plist-get (egfx-measure-text
                                         gtitle :size (- base-px 1.5)
                                         :font chip-font :weight 'semibold)
                                        :width)
                             0.0)))
         (cnt-w (float (or (plist-get (egfx-measure-text
                                       cnt-str :size (- base-px 2.5)
                                       :font chip-font :weight 'semibold)
                                      :width)
                           0.0))))
    (min (float (or cap-max 156.0))
         (float (ceiling (+ 16.0 10.0 9.5 title-w cnt-w 2.0))))))

(defun egfx-browser--topbar-compute-layout
    (regular active strip-viewport-w max-tab-px st base-px)
  "Compute Chrome-style shrink-to-fit topbar tab width and density profile in `dp'.
Returns plist with `:tab-w', `:strip-gap', `:show-vsep', `:cap-max',
`:shrinking', `:overflow', and `:vis-reg'.  Invariant across active-tab
clicks on visible tabs (0.0px layout jitter)."
  (let ((vis-reg 0)
        (grp-specs nil)
        (top-items-base 0)
        (ungrouped-adj 0)
        (pk nil)
        (seen (make-hash-table :test #'equal)))
    (dolist (b regular)
      (let* ((gid (or (buffer-local-value 'egfx-browser--group-id b) ""))
             (grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid))))
        (cond
         (grp
          (unless (gethash gid seen)
            (puthash gid t seen)
            (let* ((gtitle (or (plist-get grp :title) "Stack"))
                   (gcol-p (plist-get grp :collapsed))
                   (mems (cl-remove-if-not
                          (lambda (x)
                            (equal (buffer-local-value 'egfx-browser--group-id x) gid))
                          regular))
                   (vmems (if gcol-p
                              (cl-remove-if-not (lambda (x) (eq x active)) mems)
                            mems))
                   (vcnt (length vmems)))
              (push (list gtitle (length mems) vcnt) grp-specs)
              (setq vis-reg (+ vis-reg vcnt)
                    top-items-base (1+ top-items-base)
                    pk 'tray))))
         (t
          (when (eq pk 'ungrouped)
            (setq ungrouped-adj (1+ ungrouped-adj)))
          (setq vis-reg (1+ vis-reg)
                top-items-base (1+ top-items-base)
                pk 'ungrouped)))))
    (let ((cap-w max-tab-px)
          (floor-w 28.0))
      (cl-labels
          ((compute-fit (cap-max sgap show-vsep)
             (let* ((grp-fixed
                     (cl-reduce #'+ grp-specs
                                :initial-value 0.0
                                :key (lambda (gs)
                                       (+ (egfx-browser--topbar-group-cap-width
                                           (nth 0 gs) (nth 1 gs) st base-px cap-max)
                                          (float (max 0 (1- (nth 2 gs))))))))
                    (vsep-cnt (if show-vsep ungrouped-adj 0))
                    (total-items (+ top-items-base vsep-cnt))
                    (gaps (* sgap (float (max 0 (1- total-items)))))
                    (fixed-w (+ grp-fixed (float vsep-cnt)))
                    (avail (max 0.0 (- strip-viewport-w fixed-w gaps 1.0))))
               (if (<= vis-reg 0)
                   (or cap-w 188.0)
                 (float (floor (/ avail (float vis-reg))))))))
        (let* ((fit-normal (compute-fit 156.0 3.0 t))
               (cap-max 156.0)
               (sgap 3.0)
               (show-vsep t)
               (raw-fit fit-normal))
          (when (< fit-normal 68.0)
            (let ((fit-compact (compute-fit 112.0 2.0 nil)))
              (if (>= fit-compact 48.0)
                  (setq cap-max 112.0 sgap 2.0 show-vsep nil raw-fit fit-compact)
                (setq cap-max 88.0 sgap 1.5 show-vsep nil
                      raw-fit (compute-fit 88.0 1.5 nil)))))
          (let* ((target-w (if cap-w (min cap-w raw-fit) raw-fit))
                 (tab-w (max floor-w target-w))
                 (overflow-p (and (> vis-reg 0) (< raw-fit floor-w)))
                 (shrinking-p (and (> vis-reg 0)
                                   (or (null cap-w) (<= raw-fit cap-w)))))
            (list :tab-w tab-w
                  :strip-gap sgap
                  :show-vsep show-vsep
                  :cap-max cap-max
                  :shrinking shrinking-p
                  :overflow overflow-p
                  :vis-reg vis-reg)))))))

(defun egfx-browser--topbar-measure-node-w (node st base-px)
  "Estimate exact rendered `dp' width of a topbar chip/icon NODE."
  (if (not (egaf-node-p node))
      0.0
    (let* ((props (egaf-node-props node))
           (explicit-w (plist-get props :width)))
      (cond
       ((numberp explicit-w) (float explicit-w))
       (t
        (let* ((children (egaf-node-children node))
               (txt-node (cl-find-if (lambda (c) (and (egaf-node-p c) (eq (egaf-node-type c) 'text)))
                                     children))
               (txt (and txt-node (or (plist-get (egaf-node-props txt-node) :text) "")))
               (sz (float (or (and txt-node (plist-get (egaf-node-props txt-node) :size))
                              (- base-px 2.0))))
               (wt (or (and txt-node (plist-get (egaf-node-props txt-node) :weight)) 'bold))
               (tw (if (and (stringp txt) (not (string-empty-p txt)))
                       (float (or (plist-get (egfx-measure-text
                                              txt :size sz :font (egaf-style-get st :font-sans)
                                              :weight wt)
                                             :width)
                                  (* (length txt) (* sz 0.62))))
                     14.0)))
          (+ 12.0 tw)))))))

(defun egfx-browser--render-topbar (app st vw _vh)
  "Render architectural single-row EGAF top bar in logical `dp'."
  (let* ((_rev (egaf-get app :rev 0))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (active (egfx-browser--active-browser-buffer))
         (sec-buf (and active (egfx-browser--split-live-secondary active)))
         (tabs (egfx-browser--ordered-tabs))
         (pinned (cl-remove-if-not
                  (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                  tabs))
         (regular (cl-remove-if
                   (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                   tabs))
         (can-back (and (buffer-live-p active)
                        (buffer-local-value 'egfx-browser--can-back active)))
         (can-fwd (and (buffer-live-p active)
                       (buffer-local-value 'egfx-browser--can-forward active)))
         (loading (and (buffer-live-p active)
                       (buffer-local-value 'egfx-browser--loading active)))
         (progress (and loading (buffer-live-p active)
                        (float (or (buffer-local-value 'egfx-browser--progress active) 0.15))))
         (act-url (or (and (buffer-live-p active)
                           (buffer-local-value 'egfx-browser--url active))
                      ""))
         (start-p (egfx-browser--start-page-url-p act-url))
         (bookmarked (and (not start-p)
                          (not (string-empty-p act-url))
                          (buffer-live-p active)
                          (if (fboundp 'egfx-browser--bookmarked-buffer-p)
                              (egfx-browser--bookmarked-buffer-p active)
                            (and (not (buffer-local-value 'egfx-browser--private active))
                                 (egfx-browser--store-bookmark-p act-url)))))
         (top-h (egfx-browser--shell-topbar-height-dp app))
         (chrome-layout (egfx-browser--effective-chrome-layout))
         (classic-p (eq chrome-layout 'classic))
         (inline-url-p (and egfx-browser--inline-url-open-p
                            (eq app egfx-browser--inline-url-target-app)))
         (legacy-style (with-suppressed-warnings ((obsolete egfx-browser-tab-style))
                         (or egfx-browser-tab-style 'compact)))
         (fixed-style-p (eq legacy-style 'fixed))
         (addr-only-p (eq chrome-layout 'minimal))
         (load-prog-style (if (boundp 'egfx-browser-show-load-progress)
                              egfx-browser-show-load-progress
                            'icon))
         (pin-title-p (and (boundp 'egfx-browser-pinned-tab-style)
                           (eq egfx-browser-pinned-tab-style 'icon-title)))
         (chrome-bg (egaf-style-get st :surface-chrome))
         (bdr-chrome (egaf-style-get st :border-chrome))
         (elev-bg (egaf-style-get st :surface-elevated))
         (hov-bg (egaf-style-get st :surface-hover))
         (dark-p (egaf-style-get st :dark))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (fg-susp (egfx-browser--color-blend chrome-bg fg (if dark-p 0.56 0.52)))
         (accent (egaf-style-get st :accent))
         (warn-col (egaf-style-get st :warning))
         (ok-col (egaf-style-get st :success))
         (err-col (egaf-style-get st :danger))
         (priv-col (or (egaf-style-get st :priv) "#c084fc"))
         (act-badges (when addr-only-p
                       (egfx-browser--shell-active-badges active st base-px t)))
         (right-dyn (if addr-only-p
                        (egfx-browser--shell-right-dynamic-nodes active st vw base-px)
                      (egfx-browser--shell-right-global-nodes active st vw base-px)))
         (page-ctrl (unless addr-only-p
                      (egfx-browser--shell-page-controls-info active)))
         (transient-nodes (unless addr-only-p
                            (egfx-browser--shell-topbar-transient-nodes active st base-px)))
         (hairline (egaf-color-alpha fg (if dark-p 0.13 0.14)))
         (act-gleam (egaf-color-alpha fg (if dark-p 0.14 0.15)))
         (tab-h (min (- top-h 4.0) 28.0))
         ;; Invariant tab-strip viewport geometry in logical `dp' (0.0px shift across ALL tab switches!)
         (l-cnt (if (eq legacy-style 'none) 3 4))
         (left-w (+ (* (float l-cnt) 28.0)
                    (* (float (max 0 (1- l-cnt))) 2.0)))
         (pin-w (if (and pinned (not addr-only-p))
                    (let ((pw 6.0)
                          (pn (length pinned)))
                      (dolist (pb pinned)
                        (let* ((pst (egfx-browser--tabs-buffer-snapshot pb))
                               (phome (or (plist-get pst :pinned-home-url) ""))
                               (purl (or (plist-get pst :url) ""))
                               (drifted (and (not (string-empty-p phome))
                                             (not (equal phome purl))))
                               (paud (or (plist-get pst :playing-audio)
                                         (plist-get pst :muted)))
                               (pttl (and pin-title-p
                                          (egfx-browser--tab-display-title pst)))
                               (tw (+ 16.0 14.0 2.0
                                      (if (and pttl (not (string-empty-p pttl)))
                                          (+ 5.0
                                             (float (or (plist-get
                                                         (egfx-measure-text
                                                          pttl :size (- base-px 1.0)
                                                          :font (egaf-style-get st :font-sans))
                                                         :width)
                                                        48.0)))
                                        0.0)
                                      (if drifted 9.5 0.0)
                                      (if paud 21.0 0.0))))
                          (setq pw (+ pw (if pin-title-p (min 132.0 tw) tw)))))
                      (+ pw (* (float pn) 2.0) 9.0))
                  0.0))
         (right-dyn-w
          (if right-dyn
              (+ (cl-reduce #'+ (mapcar (lambda (n)
                                          (egfx-browser--topbar-measure-node-w n st base-px))
                                        right-dyn)
                            :initial-value 0.0)
                 (* 2.0 (float (max 0 (1- (length right-dyn))))))
            0.0))
         (r-fixed-cnt (+ (if (>= vw 620.0) 1 0)
                         (if (>= vw 560.0) 1 0)
                         1  ; split
                         (if (eq legacy-style 'none) 0 1) ; omni
                         1)) ; menu
         (omni-extra (if (eq legacy-style 'popover) 24.0 0.0))
         (r-items (+ (length right-dyn) r-fixed-cnt))
         (right-w (+ right-dyn-w
                     (* (float r-fixed-cnt) 28.0) omni-extra
                     (* 2.0 (float (max 0 (1- r-items))))))
         (top-children (+ 1 (if pinned 1 0) 1 1 1))
         (outer-gaps (* 4.0 (float (max 0 (1- top-children)))))
         (strip-viewport-w
          (cond
           (addr-only-p
            (max 80.0 (- vw 280.0)))
           (classic-p
            (max 80.0 (- vw 16.0 28.0 pin-w 28.0 right-dyn-w 32.0 20.0)))
           (t
            (max 80.0
                 (- vw 16.0 left-w pin-w 28.0 right-w outer-gaps 2.0)))))
         (max-tab-px (egfx-browser--shell-effective-tab-max-width strip-viewport-w vw))
         ;; Chrome-style Shrink-to-Fit layout: both capped (`auto'/cols/dp) and `nil'/`fill'
         ;; shrink uniformly to keep ALL tabs visible inside `strip-viewport-w' with
         ;; zero horizontal scrolling across 4 progressive density tiers!
         (tb-layout (if addr-only-p
                        (list :tab-w 188.0 :strip-gap 3.0 :show-vsep t
                              :cap-max 156.0 :shrinking nil :overflow nil :vis-reg 0)
                      (egfx-browser--topbar-compute-layout
                       regular active strip-viewport-w max-tab-px st base-px)))
         (uniform-tab-w (plist-get tb-layout :tab-w))
         (strip-gap (plist-get tb-layout :strip-gap))
         (show-vsep-p (plist-get tb-layout :show-vsep))
         (group-cap-max (plist-get tb-layout :cap-max))
         (shrinking-p (plist-get tb-layout :shrinking))
         (overflow-p (plist-get tb-layout :overflow))
         (vis-reg (plist-get tb-layout :vis-reg))
         ;; 4 Progressive Density Tiers (pure 1x dp, identical width -> 0.0px click shift!)
         (icon-only-p (< uniform-tab-w 48.0))
         (micro-title-p (and (not icon-only-p) (< uniform-tab-w 68.0)))
         (compact-p (and (not icon-only-p) (not micro-title-p) (< uniform-tab-w 96.0)))
         ;; Fully opaque blended icon tones -> zero alpha-overlap hotspots at joints!
         (dim-close (egfx-browser--color-blend chrome-bg fg (if dark-p 0.44 0.46)))
         (dis-ico (egfx-browser--color-blend chrome-bg fg (if dark-p 0.34 0.34)))
         (ico-hi (egfx-browser--color-blend chrome-bg fg (if dark-p 0.88 0.86)))
         (drag-st (and egfx-browser--drag-tab-state
                       (eq (plist-get egfx-browser--drag-tab-state :axis) 'x)
                       (buffer-live-p (plist-get egfx-browser--drag-tab-state :buf))
                       egfx-browser--drag-tab-state))
         (drag-buf (and drag-st (plist-get drag-st :buf)))
         (drag-hover-gid (and drag-st (plist-get drag-st :hover-group)))
         (pill-nodes nil)
         (strip-natural-w 0.0)
         (strip-item-cnt 0)
         (prev-kind nil)
         (emitted-groups (make-hash-table :test #'equal)))
    (cl-labels
        ((make-vsep (h visible-p)
           ;; Always occupies exact 1.0dp slot so active-tab switches shift 0.0px!
           (egaf-box :width 1.0 :height h
                     :bg (if visible-p hairline 'transparent)
                     :flex-shrink 0.0))
         (render-top-tab (b in-group-p &optional last-in-group-p)
           (let* ((bst (egfx-browser--tabs-buffer-snapshot b))
                  (tid (or (plist-get bst :tab-id) (buffer-name b)))
                  (is-act (eq b active))
                  (is-sec (eq b sec-buf))
                  (is-dragging (eq b drag-buf))
                  (burl (or (plist-get bst :url) ""))
                  (bpriv (plist-get bst :private))
                  (ttl (egfx-browser--tab-display-title bst))
                  (audio (plist-get bst :playing-audio))
                  (muted (plist-get bst :muted))
                  (susp (plist-get bst :suspended))
                  (nhuman (plist-get bst :need-human))
                  (ka (and (fboundp 'egfx-browser--keep-alive-p)
                           (egfx-browser--keep-alive-p b)))
                  (tab-surf (if is-act elev-bg chrome-bg))
                  (tab-id-sym (intern (format "shell-tab-%s" tid)))
                  (cls-id-sym (intern (format "shell-close-%s" tid)))
                  (mut-id-sym (intern (format "shell-mute-%s" tid)))
                  ;; Unified architectural 28dp datum & crisp 3dp micro-radius;
                  ;; in-group tabs sit 100% flush top/bottom with zero nested border!
                  (tab-r (cond
                          ((not in-group-p) 3.0)
                          (last-in-group-p '(0.0 3.0 3.0 0.0))
                          (t 0.0)))
                  (tab-w uniform-tab-w)
                  (tab-pad (cond (icon-only-p '(0 2))
                                 ((or compact-p micro-title-p) '(0 5))
                                 (t '(0 8))))
                  (tab-gap (cond (icon-only-p 0.0)
                                 (compact-p 3.5)
                                 (micro-title-p 4.0)
                                 (t 6.0)))
                  (show-close-p (cond (icon-only-p nil)
                                      (micro-title-p nil)
                                      (compact-p is-act)
                                      (t t)))
                  (cls-sz (if compact-p 16.0 18.0)))
             (cons
              tab-w
              (egaf-hstack
               :key tab-id-sym :id tab-id-sym
               :width tab-w :height tab-h :padding tab-pad :gap tab-gap :radius tab-r
               :align 'center :justify (when icon-only-p 'center)
               :flex-shrink 0.0 :overflow 'hidden :cursor 'pointer
               ;; Clean transparent gap under dragged tab (native Chrome/Safari feel, zero empty box!)
               :bg (cond (is-dragging 'transparent)
                         (is-act elev-bg)
                         (is-sec (egaf-color-alpha accent 0.11))
                         (t 'transparent))
               ;; Ungrouped tabs keep permanent 1dp border slot (0px jump);
               ;; grouped tabs fill flush inside the outer group frame (zero double border!).
               :border (unless in-group-p
                         (list 1.0
                               (cond
                                (is-dragging 'transparent)
                                (is-act act-gleam)
                                (is-sec (egaf-color-alpha accent 0.28))
                                (t 'transparent))))
               :hover (unless (or is-act is-dragging) (list :bg hov-bg))
               :on-pointer-enter
               (lambda (_e)
                 (unless (or is-act egfx-browser--drag-tab-state)
                   (egfx-browser--shell-arm-hover-preview app tab-id-sym b)))
               :on-pointer-leave
               (lambda (_e)
                 (egfx-browser--shell-disarm-hover-preview))
               :on-pointer-up
               (lambda (ev)
                 (when (eq (plist-get ev :button) 'right)
                   (egaf-stop-propagation ev)
                   (egfx-browser--shell-tab-context-menu
                    b (egfx-browser--shell-event-anchor-px app ev b))))
               :on-drag
               (lambda (ev)
                 (egfx-browser--shell-handle-tab-drag app 'x b tab-id-sym ev))
               :on-double-click
               (lambda (ev)
                 (when (and is-act (not fixed-style-p))
                   (egaf-stop-propagation ev)
                   (egfx-browser-inline-edit-url)))
               :on-click
               (lambda (ev)
                 (cond
                  ((eq (plist-get ev :button) 'middle)
                   (egfx-browser--shell-call-in-browser
                    (lambda () (egfx-browser--close-buffer b))))
                  (is-act
                   (when egfx-browser--inline-url-open-p
                     (egfx-browser--inline-url-close)))
                  (t
                   (when egfx-browser--inline-url-open-p
                     (egfx-browser--inline-url-close))
                   (egfx-browser--shell-activate-tab b))))
               (unless is-dragging
                 (if icon-only-p
                     ;; Tier 4: Centered 16dp favicon with corner audio/attention/keep-alive dot
                     (list
                      (egaf-zstack :width 18.0 :height 18.0
                                   :align 'center :justify 'center
                                   :flex-shrink 0.0
                        (egfx-browser--shell-favicon burl st bpriv b 16.0)
                        (when (or (and nhuman (not is-act)) audio muted ka)
                          (egaf-box :position 'absolute :right 0.0 :bottom 0.0
                                    :width 6.0 :height 6.0 :radius 99.0
                                    :bg (cond ((and nhuman (not is-act)) warn-col)
                                              (muted fg-mut)
                                              (audio ok-col)
                                              (t accent))
                                    :border (list 1.0 tab-surf)))))
                   (let ((fav-dot (cond
                                   ((and micro-title-p muted) fg-mut)
                                   ((and micro-title-p audio) ok-col)
                                   (ka accent)
                                   (t nil))))
                     (list
                      (cond
                       ((and nhuman (not is-act))
                        (egaf-box :width 15.0 :height 15.0
                                  :align 'center :justify 'center
                                  :flex-shrink 0.0
                          (egaf-box :width 7.0 :height 7.0
                                    :radius 99.0 :bg warn-col)))
                       (fav-dot
                        (egaf-zstack :width 17.0 :height 17.0
                                     :align 'center :justify 'center
                                     :flex-shrink 0.0
                          (egfx-browser--shell-favicon burl st bpriv b 15.0)
                          (egaf-box :position 'absolute :right 0.0 :bottom 0.0
                                    :width 6.0 :height 6.0 :radius 99.0
                                    :bg fav-dot
                                    :border (list 1.0 tab-surf))))
                       (t
                        (egfx-browser--shell-favicon burl st bpriv b 15.0)))
                      (egaf-text ttl :size (- base-px 0.5)
                                 :weight (if is-act 'semibold 'normal)
                                 :color (cond (is-act fg) (susp fg-susp) (t fg-sec))
                                 :flex 1.0 :ellipsis t)
                      (when (and (or audio muted) (not micro-title-p))
                        (egaf-box :key mut-id-sym :id mut-id-sym
                                  :width cls-sz :height cls-sz :radius 3.0
                                  :align 'center :justify 'center
                                  :flex-shrink 0.0 :hover (list :bg hov-bg)
                                  :on-click (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (egfx-browser-toggle-mute-buffer b))
                          (egfx-browser--vec-speaker (if muted fg-mut ok-col) muted t)))
                      (when show-close-p
                        (egaf-box :key cls-id-sym :id cls-id-sym
                                  :width cls-sz :height cls-sz :radius 3.0
                                  :align 'center :justify 'center
                                  :flex-shrink 0.0
                                  :hover (list :bg (egaf-color-alpha (egaf-style-get st :danger) 0.20))
                                  :on-click (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (egfx-browser--shell-call-in-browser
                                               (lambda () (egfx-browser--close-buffer b))))
                          (egfx-browser--vec-stop (if is-act fg-sec dim-close)
                                                  (if compact-p 10.0 11.0)))))))))))))
      ;; Scheme A: Architectural flush-fit 3dp micro-radius group blocks (zero inner gutter!)
      (unless addr-only-p
        (dolist (b regular)
          (let* ((gid (or (buffer-local-value 'egfx-browser--group-id b) ""))
                 (grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid))))
            (cond
             (grp
              (unless (gethash gid emitted-groups)
                (puthash gid t emitted-groups)
                (let* ((gcol (or (plist-get grp :color) accent))
                       (gfg (egfx-browser--contrast-fg gcol))
                       (gtitle (or (plist-get grp :title) "Stack"))
                       (gcollapsed (plist-get grp :collapsed))
                       (is-drop-tgt (equal gid drag-hover-gid))
                       (members (cl-remove-if-not
                                 (lambda (x)
                                   (equal (buffer-local-value 'egfx-browser--group-id x) gid))
                                 regular))
                       (vis-members (if gcollapsed
                                        (cl-remove-if-not (lambda (x) (eq x active)) members)
                                      members))
                       (vis-cnt (length vis-members))
                       (chip-font (egaf-style-get st :font-sans))
                       (cnt-str (format "%d" (length members)))
                       ;; Exact flush cap width shared with `egfx-browser--topbar-compute-layout'
                       (chip-w (egfx-browser--topbar-group-cap-width
                                gtitle (length members) st base-px group-cap-max))
                       (chip-id (intern (format "shell-grp-%s" gid)))
                       (tray-id (intern (format "shell-tray-%s" gid)))
                       (inner-nodes nil)
                       (inner-w chip-w)
                       (m-prev-kind 'chip)
                       (m-idx 0))
                  ;; Flush left cap: fills 100% top/bottom/left of the 28dp group frame (0px air gap!)
                  (push
                   (egaf-hstack
                    :key chip-id :id chip-id
                    :width chip-w :height tab-h :padding '(0 8)
                    :gap 5.0
                    :radius (if vis-members '(3.0 0.0 0.0 3.0) 3.0)
                    :align 'center :overflow 'hidden :flex-shrink 0.0 :cursor 'pointer
                    :bg gcol
                    :border (when is-drop-tgt (list 1.5 fg))
                    :hover (list :bg (egfx-browser--color-blend gcol gfg 0.14))
                    :on-pointer-up (lambda (ev)
                                     (when (eq (plist-get ev :button) 'right)
                                       (egaf-stop-propagation ev)
                                       (egfx-browser--shell-group-context-menu
                                        gid (egfx-browser--shell-event-anchor-px app ev))))
                    :on-click (lambda (_e)
                                (egfx-browser--shell-call-in-browser
                                 (lambda () (egfx-browser-group-toggle-collapse gid))))
                    (egaf-icon (if gcollapsed 'chevron-right 'chevron-down)
                               :size 9.5 :color gfg)
                    (egaf-text gtitle :size (- base-px 1.5) :font chip-font
                               :weight 'semibold :color gfg :ellipsis t)
                    (egaf-text cnt-str :size (- base-px 2.5) :font chip-font
                               :weight 'semibold
                               :color (egfx-browser--color-blend gcol gfg 0.72) :ellipsis nil))
                   inner-nodes)
                  (dolist (mb vis-members)
                    (setq m-idx (1+ m-idx))
                    (let* ((m-act (eq mb active))
                           (is-last (= m-idx vis-cnt))
                           (pair (render-top-tab mb t is-last)))
                      (when (memq m-prev-kind '(active inactive))
                        (push (make-vsep 16.0
                                         (or (eq m-prev-kind 'active) m-act
                                             (and (eq m-prev-kind 'inactive) (not m-act))))
                              inner-nodes)
                        (setq inner-w (+ inner-w 1.0)))
                      (push (cdr pair) inner-nodes)
                      (setq inner-w (+ inner-w (car pair))
                            m-prev-kind (if m-act 'active 'inactive))))
                  (setq strip-natural-w (+ strip-natural-w inner-w)
                        strip-item-cnt (1+ strip-item-cnt)
                        prev-kind 'tray)
                  ;; Flush architectural group container (28dp height, 3dp radius, 0 gutter):
                  (push
                   (egaf-zstack
                    :key tray-id :id tray-id
                    :width inner-w :height tab-h :radius 3.0
                    :flex-shrink 0.0 :overflow 'hidden
                    :bg (egaf-color-alpha gcol (if vis-members (if dark-p 0.09 0.055) 0.0))
                    (egaf-hstack :width 'fill :height tab-h :padding 0.0 :gap 0.0
                                 :align 'center :overflow 'hidden
                      (nreverse inner-nodes))
                    (when (or vis-members is-drop-tgt)
                      (egaf-box :position 'absolute :left 0.0 :top 0.0 :right 0.0 :bottom 0.0
                                :radius 3.0 :pointer-events 'none
                                :border (list 1.0
                                              (if is-drop-tgt gcol
                                                (egaf-color-alpha gcol (if dark-p 0.56 0.48)))))))
                   pill-nodes))))
             (t
              (let* ((is-act (eq b active))
                     (pair (render-top-tab b nil)))
                ;; Constant 1dp separator slot between adjacent ungrouped tabs in Normal density
                (when (and show-vsep-p (memq prev-kind '(active inactive)))
                  (push (make-vsep 14.0
                                   (and (eq prev-kind 'inactive) (not is-act)))
                        pill-nodes)
                  (setq strip-natural-w (+ strip-natural-w 1.0)
                        strip-item-cnt (1+ strip-item-cnt)))
                (push (cdr pair) pill-nodes)
                (setq strip-natural-w (+ strip-natural-w (car pair))
                      strip-item-cnt (1+ strip-item-cnt)
                      prev-kind (if is-act 'active 'inactive)))))))))
    (if classic-p
        ;; Classic 2-Row Chrome/Edge Layout: Row 1 Tab Strip + Row 2 Nav & Persistent Inline Address Bar
        (let* ((row1-h 36.0)
               (row2-h (max 30.0 (- top-h row1-h)))
               (ast (and (buffer-live-p active) (egfx-browser--tabs-buffer-snapshot active)))
               (disp-url (if start-p "" act-url))
               (pc-sec (plist-get page-ctrl :security))
               (pc-dot (plist-get page-ctrl :dot-kind))
               (pc-dis (and (plist-get page-ctrl :start-p)
                            (null pc-dot)
                            (not (memq pc-sec '(error insecure)))))
               (pc-err-p (eq pc-sec 'error))
               (pc-warn-p (eq pc-sec 'insecure))
               (pc-ico (cond (pc-err-p (egfx-browser--vec-alert err-col))
                             (pc-warn-p (egfx-browser--vec-alert warn-col))
                             ((eq pc-sec 'secure) (egfx-browser--vec-lock fg-mut))
                             (t (egfx-browser--vec-tune (if pc-dis dis-ico ico-hi)))))
               (pc-dot-col (pcase pc-dot
                             ('warn warn-col)
                             ('priv priv-col)
                             ('accent accent)
                             (_ nil))))
          (egaf-zstack :width 'fill :height 'fill :bg chrome-bg
            (egaf-vstack :width 'fill :height top-h :gap 0.0
              ;; Row 1: Sidebar toggle + Pinned tabs + Shrink-to-Fit Tab Strip + `+` + Global chips + Omni
              (egaf-hstack :width 'fill :height row1-h :padding '(0 8) :gap 4.0 :align 'center
                           :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                (egfx-browser--shell-icon-btn
                 'shell-btn-sidebar
                 (egfx-browser--vec-sidebar (if (egfx-browser--shell-sidebar-open-p) fg ico-hi))
                 :style st :size 28.0 :active (egfx-browser--shell-sidebar-open-p)
                 :on-click (lambda (_e)
                             (egfx-browser--shell-call-in-browser
                              #'egfx-browser-sidebar-toggle)))
                (when pinned
                  (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0 :padding '(0 2 0 4)
                    (mapcar
                     (lambda (pb)
                       (let* ((pst (egfx-browser--tabs-buffer-snapshot pb))
                              (ptid (or (plist-get pst :tab-id) (buffer-name pb)))
                              (is-act (eq pb active))
                              (phome (or (plist-get pst :pinned-home-url) ""))
                              (purl (or (plist-get pst :url) ""))
                              (pttl (egfx-browser--tab-display-title pst))
                              (drifted (and (not (string-empty-p phome)) (not (equal phome purl))))
                              (paudio (plist-get pst :playing-audio))
                              (pmuted (plist-get pst :muted))
                              (pid-sym (intern (format "shell-pin-%s" ptid)))
                              (pmut-sym (intern (format "shell-pin-mute-%s" ptid))))
                         (egaf-hstack
                          :key pid-sym :id pid-sym
                          :height tab-h :padding '(0 7) :gap 5.0 :radius 3.0 :align 'center
                          :max-width (when pin-title-p 132.0)
                          :flex-shrink 0.0 :overflow 'hidden :cursor 'pointer
                          :bg (if is-act elev-bg 'transparent)
                          :border (list 1.0 (if is-act act-gleam 'transparent))
                          :hover (unless is-act (list :bg hov-bg))
                          :on-pointer-up (lambda (ev)
                                           (when (eq (plist-get ev :button) 'right)
                                             (egaf-stop-propagation ev)
                                             (egfx-browser--shell-tab-context-menu
                                              pb (egfx-browser--shell-event-anchor-px app ev pb))))
                          :on-click (lambda (_e)
                                      (if (and is-act drifted)
                                          (egfx-browser--shell-call-in-browser
                                           (lambda () (egfx-browser-pinned-reset pb)))
                                        (egfx-browser--shell-activate-tab pb)))
                          (egfx-browser--shell-favicon purl st (plist-get pst :private) pb 16.0)
                          (when pin-title-p
                            (egaf-text pttl :size (- base-px 1.0)
                                       :weight (if is-act 'semibold 'normal)
                                       :color (if is-act fg fg-sec) :ellipsis t))
                          (when drifted
                            (egaf-box :width 4.5 :height 4.5 :radius 99.0 :bg accent))
                          (when (or paudio pmuted)
                            (egaf-box :key pmut-sym :id pmut-sym
                                      :width 16.0 :height 16.0 :radius 3.0
                                      :align 'center :justify 'center :hover (list :bg hov-bg)
                                      :on-click (lambda (ev)
                                                  (egaf-stop-propagation ev)
                                                  (egfx-browser-toggle-mute-buffer pb))
                              (egfx-browser--vec-speaker (if pmuted fg-mut ok-col) pmuted t))))))
                     pinned)
                    (egaf-box :width 1.0 :height 16.0 :margin '(0 4) :bg hairline :flex-shrink 0.0)))
                (when (> strip-item-cnt 0)
                  (let* ((natural-strip-w (+ strip-natural-w
                                             (* strip-gap (float (max 0 (1- strip-item-cnt))))
                                             1.0))
                         (use-flex-p (or overflow-p
                                         (> natural-strip-w strip-viewport-w)
                                         (and (> vis-reg 0) shrinking-p))))
                    (egaf-scroll :id 'shell-top-tabs :scroll-id 'shell-top-tabs
                                 :width (unless use-flex-p natural-strip-w)
                                 :flex (when use-flex-p 1.0)
                                 :min-width 48.0 :flex-shrink 1.0 :height tab-h
                                 :direction 'row :overflow-x 'auto :show-scrollbar nil
                      (egaf-hstack :height tab-h :gap strip-gap :align 'center :flex-shrink 0.0
                        (nreverse pill-nodes)))))
                (egfx-browser--shell-icon-btn
                 'shell-btn-new (egfx-browser--vec-plus ico-hi 15.0)
                 :style st :size 28.0
                 :on-click (lambda (_e)
                             (egfx-browser--shell-call-in-browser
                              (lambda ()
                                (egfx-browser--open-with-options egfx-browser-home-url)))))
                (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0 :margin-left 'auto
                  right-dyn
                  (egfx-browser--shell-icon-btn
                   'shell-btn-omni (egfx-browser--vec-search ico-hi 14.5)
                   :style st :size 28.0
                   :on-click (lambda (_e)
                               (egfx-browser--shell-call-in-browser
                                #'egfx-browser-omni-switcher)))))
              ;; Row 2: Back / Fwd / Reload + Persistent Full-Width Inline Address Bar + Split / Menu
              (egaf-hstack :width 'fill :height row2-h :padding '(0 8) :gap 6.0 :align 'center
                (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                  (egfx-browser--shell-icon-btn
                   'shell-btn-back (egfx-browser--vec-back (if can-back ico-hi dis-ico))
                   :style st :disabled (not can-back)
                   :on-click (lambda (_e)
                               (egfx-browser--shell-call-in-browser #'egfx-browser-back)))
                  (egfx-browser--shell-icon-btn
                   'shell-btn-fwd (egfx-browser--vec-forward (if can-fwd ico-hi dis-ico))
                   :style st :disabled (not can-fwd)
                   :on-click (lambda (_e)
                               (egfx-browser--shell-call-in-browser #'egfx-browser-forward)))
                  (egfx-browser--shell-icon-btn
                   'shell-btn-reload
                   (cond
                    ((and loading (eq load-prog-style 'percent))
                     (egaf-text (format "%d%%" (min 99 (max 1 (round (* 100.0 (or progress 0.1))))))
                                :size (- base-px 3.0) :weight 'bold :color warn-col :ellipsis nil))
                    ((and loading load-prog-style)
                     (egfx-browser--vec-stop warn-col 14.0))
                    (t (egfx-browser--vec-reload ico-hi)))
                   :style st
                   :on-click (lambda (ev)
                               (let ((hard (memq 'shift (plist-get ev :modifiers))))
                                 (egfx-browser--shell-call-in-browser
                                  (if loading #'egfx-browser-stop
                                    (lambda () (egfx-browser-reload hard))))))))
                (if inline-url-p
                    (egfx-browser--render-inline-url-bar app st 28.0 base-px)
                  (egaf-hstack :id 'shell-addr-bar :flex 1.0 :height 28.0
                               :padding '(0 8) :gap 6.0 :radius 4.0
                               :align 'center :overflow 'hidden :cursor 'pointer
                               :bg (egaf-style-get st :input-bg)
                               :border (list 1.0 (egaf-style-get st :border-subtle))
                               :hover (list :bg hov-bg)
                               :on-click (lambda (_e) (egfx-browser-inline-edit-url))
                    (egaf-zstack :id 'shell-badge-lock :width 22.0 :height 22.0 :radius 3.0
                                 :align 'center :justify 'center :flex-shrink 0.0
                                 :cursor (if pc-dis 'default 'pointer)
                                 :hover (unless pc-dis (list :bg (egaf-style-get st :surface-2)))
                                 :on-click (unless pc-dis
                                             (lambda (ev)
                                               (egaf-stop-propagation ev)
                                               (egfx-browser--shell-call-in-browser
                                                #'egfx-browser-page-info)))
                      pc-ico
                      (when (and pc-dot-col (not pc-err-p))
                        (egaf-box :id 'shell-badge-lock-dot
                                  :position 'absolute :right 1.0 :top 1.0
                                  :width 5.5 :height 5.5 :radius 99.0
                                  :bg pc-dot-col :border (list 1.0 chrome-bg)
                                  :pointer-events 'none)))
                    (unless start-p
                      (egfx-browser--shell-favicon act-url st
                                                   (and ast (plist-get ast :private))
                                                   active 14.0))
                    (egaf-text (if (string-empty-p disp-url)
                                   "Search or enter URL…"
                                 disp-url)
                               :size (- base-px 0.8)
                               :color (if (string-empty-p disp-url) fg-mut fg)
                               :flex 1.0 :ellipsis t)
                    (when transient-nodes
                      (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
                        transient-nodes))
                    (when (not start-p)
                      (egaf-box :key 'shell-btn-bookmark :id 'shell-btn-bookmark
                                :width 22.0 :height 22.0 :radius 3.0
                                :align 'center :justify 'center
                                :flex-shrink 0.0 :cursor 'pointer :hover (list :bg hov-bg)
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (let ((edit-p (memq 'shift (plist-get ev :modifiers))))
                                              (egfx-browser--shell-call-in-browser
                                               (lambda () (egfx-browser-bookmark-toggle edit-p)))))
                        (egfx-browser--vec-star (if bookmarked warn-col fg-mut) bookmarked)))))
                (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                  (egfx-browser--shell-icon-btn
                   'shell-btn-split (egfx-browser--vec-split (if sec-buf fg ico-hi))
                   :style st :size 28.0 :active (and sec-buf t)
                   :on-click (lambda (_e)
                               (egfx-browser--shell-call-in-browser #'egfx-browser-split-toggle)))
                  (egfx-browser--shell-icon-btn
                   'shell-btn-menu (egfx-browser--vec-menu ico-hi)
                   :style st :size 28.0
                   :on-click (lambda (_e)
                               (egfx-browser--shell-call-in-browser #'egfx-browser-menu))))))
            (egaf-box :position 'absolute :left 0.0 :right 0.0 :bottom 0.0
                      :height 1.0 :bg bdr-chrome :pointer-events 'none)
            (when (and progress load-prog-style (> progress 0.0))
              (egaf-box :position 'absolute :left 0.0 :bottom 0.0
                        :width (* vw (min 1.0 (max 0.06 progress)))
                        :height 2.0 :bg accent))
            (when drag-st
              (let* ((dst (egfx-browser--tabs-buffer-snapshot drag-buf))
                     (durl (or (plist-get dst :url) ""))
                     (dttl (egfx-browser--tab-display-title dst))
                     (dw (plist-get drag-st :tab-w))
                     (dh (plist-get drag-st :tab-h))
                     (min-x (float (or (plist-get drag-st :strip-min) 8.0)))
                     (gx (max min-x (min (- vw dw 8.0)
                                         (- (plist-get drag-st :cur-x)
                                            (plist-get drag-st :grab-offset)))))
                     (gy (max 2.0 (- (float (plist-get drag-st :tab-y)) 1.0)))
                     (drop-grp (and drag-hover-gid (egfx-browser--group-get drag-hover-gid)))
                     (ghost-bdr (if drop-grp
                                    (or (plist-get drop-grp :color) accent)
                                  (egaf-color-alpha fg (if dark-p 0.20 0.16)))))
                (egaf-hstack
                 :id 'shell-drag-ghost
                 :position 'absolute :left gx :top gy :width dw :height dh
                 :padding (if (< dw 48.0) '(0 2) (if (< dw 96.0) '(0 5) '(0 8)))
                 :gap (if (< dw 48.0) 0.0 (if (< dw 96.0) 4.0 6.0))
                 :radius 3.0 :align 'center :justify (when (< dw 48.0) 'center)
                 :overflow 'hidden :pointer-events 'none
                 :bg elev-bg :border (list 1.0 ghost-bdr)
                 :shadow (list :blur 14.0 :dy 3.0 :color (if dark-p "#00000080" "#00000028"))
                 (egfx-browser--shell-favicon durl st (plist-get dst :private) drag-buf
                                              (if (< dw 48.0) 16.0 15.0))
                 (when (>= dw 48.0)
                   (egaf-text dttl :size (- base-px 0.5) :weight 'semibold :color fg
                              :flex 1.0 :ellipsis t))
                 (when (>= dw 68.0)
                   (egfx-browser--vec-stop fg-sec 11.0)))))))
    (egaf-zstack :width 'fill :height 'fill :bg chrome-bg
      ;; Absolute 1dp bottom hairline so inner hstack keeps exact `top-h' matching Sidebar nav row!
      (egaf-hstack :width 'fill :height top-h :padding '(0 8)
                   :gap 4.0 :align 'center
        ;; 1. Left uniform borderless ghost navigation controls (exact 0.0px anchor with Sidebar!)
        (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
          (unless (eq legacy-style 'none)
            (egfx-browser--shell-icon-btn
             'shell-btn-sidebar
             (egfx-browser--vec-sidebar (if (egfx-browser--shell-sidebar-open-p) fg ico-hi))
             :style st :active (egfx-browser--shell-sidebar-open-p)
             :on-click (lambda (_e)
                         (egfx-browser--shell-call-in-browser
                          #'egfx-browser-sidebar-toggle))))
          (egfx-browser--shell-icon-btn
           'shell-btn-back
           (egfx-browser--vec-back (if can-back ico-hi dis-ico))
           :style st :disabled (not can-back)
           :on-click (lambda (_e)
                       (egfx-browser--shell-call-in-browser #'egfx-browser-back)))
          (egfx-browser--shell-icon-btn
           'shell-btn-fwd
           (egfx-browser--vec-forward (if can-fwd ico-hi dis-ico))
           :style st :disabled (not can-fwd)
           :on-click (lambda (_e)
                       (egfx-browser--shell-call-in-browser #'egfx-browser-forward)))
          (egfx-browser--shell-icon-btn
           'shell-btn-reload
           (cond
            ((and loading (eq load-prog-style 'percent))
             (egaf-text (format "%d%%" (min 99 (max 1 (round (* 100.0 (or progress 0.1))))))
                        :size (- base-px 3.0) :weight 'bold :color warn-col :ellipsis nil))
            ((and loading load-prog-style)
             (egfx-browser--vec-stop warn-col 14.0))
            (t
             (egfx-browser--vec-reload ico-hi)))
           :style st
           :on-click (lambda (ev)
                       (let ((hard (memq 'shift (plist-get ev :modifiers))))
                         (egfx-browser--shell-call-in-browser
                          (if loading
                              #'egfx-browser-stop
                            (lambda () (egfx-browser-reload hard))))))))
        ;; 2. Flush borderless Pinned Dock icon slots (or icon+title per `pinned-tab-style')
        (when (and pinned (not addr-only-p))
          (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                       :padding '(0 2 0 4)
            (mapcar
             (lambda (pb)
               (let* ((pst (egfx-browser--tabs-buffer-snapshot pb))
                      (ptid (or (plist-get pst :tab-id) (buffer-name pb)))
                      (is-act (eq pb active))
                      (phome (or (plist-get pst :pinned-home-url) ""))
                      (purl (or (plist-get pst :url) ""))
                      (pttl (egfx-browser--tab-display-title pst))
                      (drifted (and (not (string-empty-p phome)) (not (equal phome purl))))
                      (paudio (plist-get pst :playing-audio))
                      (pmuted (plist-get pst :muted))
                      (pid-sym (intern (format "shell-pin-%s" ptid)))
                      (pmut-sym (intern (format "shell-pin-mute-%s" ptid))))
                 (egaf-hstack
                  :key pid-sym :id pid-sym
                  :height tab-h :padding '(0 7) :gap 5.0
                  :radius 3.0 :align 'center
                  :max-width (when pin-title-p 132.0)
                  :flex-shrink 0.0 :overflow 'hidden :cursor 'pointer
                  :bg (if is-act elev-bg 'transparent)
                  :border (list 1.0 (if is-act act-gleam 'transparent))
                  :hover (unless is-act (list :bg hov-bg))
                  :on-pointer-up
                  (lambda (ev)
                    (when (eq (plist-get ev :button) 'right)
                      (egaf-stop-propagation ev)
                      (egfx-browser--shell-tab-context-menu
                       pb (egfx-browser--shell-event-anchor-px app ev pb))))
                  :on-click
                  (lambda (_e)
                    (if (and is-act drifted)
                        (egfx-browser--shell-call-in-browser
                         (lambda () (egfx-browser-pinned-reset pb)))
                      (egfx-browser--shell-activate-tab pb)))
                  (egfx-browser--shell-favicon purl st (plist-get pst :private) pb 16.0)
                  (when pin-title-p
                    (egaf-text pttl :size (- base-px 1.0)
                               :weight (if is-act 'semibold 'normal)
                               :color (if is-act fg fg-sec) :ellipsis t))
                  (when drifted
                    (egaf-box :width 4.5 :height 4.5
                              :radius 99.0 :bg accent))
                  (when (or paudio pmuted)
                    (egaf-box :key pmut-sym :id pmut-sym
                              :width 16.0 :height 16.0 :radius 3.0
                              :align 'center :justify 'center
                              :hover (list :bg hov-bg)
                              :on-click (lambda (ev)
                                          (egaf-stop-propagation ev)
                                          (egfx-browser-toggle-mute-buffer pb))
                      (egfx-browser--vec-speaker (if pmuted fg-mut ok-col) pmuted t))))))
             pinned)
            (egaf-box :width 1.0 :height 16.0
                      :margin '(0 4) :bg hairline :flex-shrink 0.0)))
        ;; 3. Single-row Inline URL Editor, Minimal Address Pill, OR Fluid Shrink-to-Fit Tab Strip
        (cond
         (inline-url-p
          (egfx-browser--render-inline-url-bar app st tab-h base-px))
         (addr-only-p
          (let* ((ast (and (buffer-live-p active) (egfx-browser--tabs-buffer-snapshot active)))
                 (attl (if ast (egfx-browser--tab-display-title ast) "New Tab"))
                 (ahost (or (egfx-browser--short-host act-url) "")))
            (egaf-hstack :id 'shell-addr-bar :flex 1.0 :height tab-h
                         :padding '(0 10) :gap 7.0 :radius 3.0
                         :align 'center :cursor 'pointer
                         :bg elev-bg :border (list 1.0 act-gleam)
                         :on-click (lambda (_e)
                                     (egfx-browser-inline-edit-url))
              (when act-badges
                (egaf-hstack :gap 4.0 :align 'center
                             :flex-shrink 0.0 act-badges))
              (unless start-p
                (egfx-browser--shell-favicon act-url st
                                             (and ast (plist-get ast :private))
                                             active 15.0))
              (egaf-text attl :size (- base-px 0.5) :weight 'semibold :color fg :ellipsis t)
              (when (and (not start-p) (not (string-empty-p ahost)))
                (egaf-text (concat "· " ahost) :size (- base-px 2.0) :color fg-mut :ellipsis t))
              (egaf-spacer)
              (when (not start-p)
                (egaf-box :key 'shell-btn-bookmark :id 'shell-btn-bookmark
                          :width 22.0 :height 22.0 :radius 3.0
                          :align 'center :justify 'center
                          :flex-shrink 0.0 :cursor 'pointer :hover (list :bg hov-bg)
                          :on-click (lambda (ev)
                                      (egaf-stop-propagation ev)
                                      (let ((edit-p (memq 'shift (plist-get ev :modifiers))))
                                        (egfx-browser--shell-call-in-browser
                                         (lambda () (egfx-browser-bookmark-toggle edit-p)))))
                  (egfx-browser--vec-star (if bookmarked warn-col fg-mut) bookmarked))))))
         (t
          (list
           (when (> strip-item-cnt 0)
             (let* ((natural-strip-w (+ strip-natural-w
                                        (* strip-gap (float (max 0 (1- strip-item-cnt))))
                                        1.0))
                    (use-flex-p (or overflow-p
                                    (> natural-strip-w strip-viewport-w)
                                    (and (> vis-reg 0) shrinking-p))))
               (egaf-scroll :id 'shell-top-tabs :scroll-id 'shell-top-tabs
                            :width (unless use-flex-p natural-strip-w)
                            :flex (when use-flex-p 1.0)
                            :min-width 48.0 :flex-shrink 1.0 :height tab-h
                            :direction 'row :overflow-x 'auto :show-scrollbar nil
                 (egaf-hstack :height tab-h :gap strip-gap :align 'center :flex-shrink 0.0
                   (nreverse pill-nodes)))))
           (egfx-browser--shell-icon-btn
            'shell-btn-new
            (egfx-browser--vec-plus ico-hi 15.0)
            :style st :size 28.0
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser
                         (lambda ()
                           (egfx-browser--open-with-options
                            egfx-browser-home-url))))))))
        ;; 4. Right global status pills + fixed-slot Page Controls / Bookmark / Split / Omni / Menu
        ;; Per-page overrides (`Aa', Zoom, `READ', `AD-OFF', `PRIV', `!HTTP'/`!TLS') consolidate into
        ;; the constant 28x28dp Page Controls button (`shell-badge-lock') -> 0.0px shift across ALL tabs!
        (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                     :margin-left (unless addr-only-p 'auto)
          right-dyn
          ;; Fixed-slot Page Controls & Security button (28x28dp ALWAYS, 0.0px shift!)
          (when (and (>= vw 620.0) (not addr-only-p))
            (let* ((pc-sec (plist-get page-ctrl :security))
                   (pc-dot (plist-get page-ctrl :dot-kind))
                   (pc-dis (and (plist-get page-ctrl :start-p)
                                (null pc-dot)
                                (not (memq pc-sec '(error insecure)))))
                   (pc-err-p (eq pc-sec 'error))
                   (pc-warn-p (eq pc-sec 'insecure))
                   (pc-bg (cond (pc-err-p (egaf-color-alpha err-col 0.16))
                                (pc-warn-p (egaf-color-alpha warn-col 0.14))
                                (t 'transparent)))
                   (pc-hov (cond (pc-err-p (egaf-color-alpha err-col 0.24))
                                 (pc-warn-p (egaf-color-alpha warn-col 0.22))
                                 (t hov-bg)))
                   (pc-ico (cond (pc-err-p (egfx-browser--vec-alert err-col))
                                 (pc-warn-p (egfx-browser--vec-alert warn-col))
                                 (t (egfx-browser--vec-tune (if pc-dis dis-ico ico-hi)))))
                   (pc-dot-col (pcase pc-dot
                                 ('warn warn-col)
                                 ('priv priv-col)
                                 ('accent accent)
                                 (_ nil))))
              (egaf-zstack
               :key 'shell-badge-lock :id 'shell-badge-lock
               :width 28.0 :height 28.0 :radius 4.0
               :align 'center :justify 'center :flex-shrink 0.0
               :cursor (if pc-dis 'default 'pointer)
               :bg pc-bg
               :hover (unless pc-dis (list :bg pc-hov))
               :on-click (unless pc-dis
                           (lambda (_e)
                             (egfx-browser--shell-call-in-browser
                              #'egfx-browser-page-info)))
               pc-ico
               (when (and pc-dot-col (not pc-err-p))
                 (egaf-box :key 'shell-badge-lock-dot :id 'shell-badge-lock-dot
                           :position 'absolute :right 3.0 :top 3.0
                           :width 6.0 :height 6.0 :radius 99.0
                           :bg pc-dot-col
                           :border (list 1.0 chrome-bg)
                           :pointer-events 'none)))))
          ;; Fixed-slot Bookmark Star button (0.0px shift across start/web/pinned tabs!)
          (when (and (>= vw 560.0) (not addr-only-p))
            (egfx-browser--shell-icon-btn
             'shell-btn-bookmark
             (egfx-browser--vec-star (cond (start-p dis-ico)
                                           (bookmarked warn-col)
                                           (t ico-hi))
                                     bookmarked)
             :style st :size 28.0 :disabled start-p
             :on-click (lambda (ev)
                         (let ((edit-p (memq 'shift (plist-get ev :modifiers))))
                           (egfx-browser--shell-call-in-browser
                            (lambda () (egfx-browser-bookmark-toggle edit-p)))))))
          (egfx-browser--shell-icon-btn
           'shell-btn-split
           (egfx-browser--vec-split (if sec-buf fg ico-hi))
           :style st :size 28.0 :active (and sec-buf t)
           :on-click (lambda (_e)
                       (egfx-browser--shell-call-in-browser
                        #'egfx-browser-split-toggle)))
          (cond
           ((or (eq legacy-style 'popover) overflow-p)
            (egaf-hstack :id 'shell-btn-omni :height 26.0
                         :padding '(0 7) :gap 4.0 :radius 3.0
                         :align 'center :cursor 'pointer
                         :bg (egaf-style-get st :surface-2) :hover (list :bg hov-bg)
                         :on-click (lambda (_e)
                                     (egfx-browser--shell-call-in-browser
                                      #'egfx-browser-omni-switcher))
              (egfx-browser--vec-search ico-hi 13.0)
              (egaf-text (format "%d" (length tabs))
                         :size (- base-px 1.5) :weight 'semibold :color fg)))
           ((not (eq legacy-style 'none))
            (egfx-browser--shell-icon-btn
             'shell-btn-omni
             (egfx-browser--vec-search ico-hi 14.5)
             :style st :size 28.0
             :on-click (lambda (_e)
                         (egfx-browser--shell-call-in-browser
                          #'egfx-browser-omni-switcher)))))
          (egfx-browser--shell-icon-btn
           'shell-btn-menu
           (egfx-browser--vec-menu ico-hi)
           :style st :size 28.0
           :on-click (lambda (_e)
                       (egfx-browser--shell-call-in-browser #'egfx-browser-menu)))))
      (egaf-box :position 'absolute :left 0.0 :right 0.0 :bottom 0.0
                :height 1.0 :bg bdr-chrome :pointer-events 'none)
      ;; Smooth bottom loading progress bar (honors `egfx-browser-show-load-progress')
      (when (and progress load-prog-style (> progress 0.0))
        (egaf-box :position 'absolute :left 0.0 :bottom 0.0
                  :width (* vw (min 1.0 (max 0.06 progress)))
                  :height 2.0 :bg accent))
      ;; Zero-jitter non-reflowing transient HUD for live modes (`INPUT'/`PASS'/`CARET'/`/find')
      (when (and (not addr-only-p) (not inline-url-p) transient-nodes)
        (let* ((actual-omni-extra (if (or (eq legacy-style 'popover) overflow-p) 26.0 0.0))
               (actual-right-w (+ (- right-w omni-extra) actual-omni-extra))
               (hud-right (+ 8.0 actual-right-w 8.0))
               (natural-strip-w (if (> strip-item-cnt 0)
                                    (+ strip-natural-w
                                       (* strip-gap (float (max 0 (1- strip-item-cnt))))
                                       1.0)
                                  0.0))
               (strip-end-x (+ 8.0 left-w 4.0
                               (if pinned (+ pin-w 4.0) 0.0)
                               (if (> strip-item-cnt 0)
                                   (+ (min strip-viewport-w natural-strip-w) 4.0)
                                 0.0)
                               28.0))
               (hud-est-w (+ (cl-reduce #'+ (mapcar (lambda (n)
                                                      (egfx-browser--topbar-measure-node-w
                                                       n st base-px))
                                                    transient-nodes)
                                        :initial-value 0.0)
                             (* 4.0 (float (max 0 (1- (length transient-nodes)))))
                             8.0))
               (hud-elevated-p (> (+ strip-end-x 6.0) (- vw hud-right hud-est-w)))
               (hud-h tab-h)
               (hud-top (* 0.5 (max 0.0 (- top-h hud-h)))))
          (egaf-hstack
           :key 'shell-transient-hud :id 'shell-transient-hud
           :position 'absolute :right hud-right :top hud-top
           :height hud-h :padding (if hud-elevated-p '(0 5) '(0 0))
           :gap 4.0 :radius 4.0 :align 'center :flex-shrink 0.0
           :bg (if hud-elevated-p chrome-bg 'transparent)
           :border (when hud-elevated-p
                     (list 1.0 (egaf-color-alpha fg (if dark-p 0.18 0.16))))
           :shadow (when hud-elevated-p
                     (list :blur 12.0 :dy 2.0
                           :color (if dark-p "#00000078" "#00000028")))
           transient-nodes)))
      ;; 120 FPS lifted floating tab pill with native GPU drop shadow & clean border
      (when drag-st
        (let* ((dst (egfx-browser--tabs-buffer-snapshot drag-buf))
               (durl (or (plist-get dst :url) ""))
               (dttl (egfx-browser--tab-display-title dst))
               (dw (plist-get drag-st :tab-w))
               (dh (plist-get drag-st :tab-h))
               (min-x (float (or (plist-get drag-st :strip-min) 8.0)))
               (gx (max min-x (min (- vw dw 8.0)
                                   (- (plist-get drag-st :cur-x)
                                      (plist-get drag-st :grab-offset)))))
               (gy (max 2.0 (- (float (plist-get drag-st :tab-y)) 1.0)))
               (drop-grp (and drag-hover-gid (egfx-browser--group-get drag-hover-gid)))
               (ghost-bdr (if drop-grp
                              (or (plist-get drop-grp :color) accent)
                            (egaf-color-alpha fg (if dark-p 0.20 0.16)))))
          (egaf-hstack
           :id 'shell-drag-ghost
           :position 'absolute :left gx :top gy
           :width dw :height dh
           :padding (if (< dw 48.0) '(0 2) (if (< dw 96.0) '(0 5) '(0 8)))
           :gap (if (< dw 48.0) 0.0 (if (< dw 96.0) 4.0 6.0))
           :radius 3.0
           :align 'center :justify (when (< dw 48.0) 'center)
           :overflow 'hidden :pointer-events 'none
           :bg elev-bg
           :border (list 1.0 ghost-bdr)
           :shadow (list :blur 14.0 :dy 3.0
                         :color (if dark-p "#00000080" "#00000028"))
           (egfx-browser--shell-favicon durl st (plist-get dst :private) drag-buf
                                        (if (< dw 48.0) 16.0 15.0))
           (when (>= dw 48.0)
             (egaf-text dttl :size (- base-px 0.5) :weight 'semibold :color fg
                        :flex 1.0 :ellipsis t))
           (when (>= dw 68.0)
             (egfx-browser--vec-stop fg-sec 11.0)))))))))

;; ---------------------------------------------------------------------------
;; Declarative EGAF 260px Full-Height Sidebar & Floating Drawer Renderer
;; ---------------------------------------------------------------------------

(egaf-defcomponent egfx-browser--sb-tab-row
    (&key key app buf in-drawer is-act is-sec is-dragging
          tid burl bstart-p bpriv ttl host audio muted susp nhuman
          base-px st elev-bg hov-bg accent warn-col ok-col fg fg-sec fg-mut)
  "Sidebar tab row with local hover-isolated close button (0px jitter)."
  (let* ((hov-sig (egaf-use-signal :hov nil))
         (hovered (egaf-sig-get hov-sig))
         (row-id (intern (format "sb-tab-%s" tid)))
         (cls-id (intern (format "sb-close-%s" tid)))
         (mut-id (intern (format "sb-mute-%s" tid)))
         (close-op (cond (hovered 1.0)
                         (is-act 0.55)
                         (t 0.0))))
    (egaf-hstack
     :key (or key row-id) :id row-id
     :width 'fill :height 36.0 :padding '(0 6 0 8)
     :gap 8.0 :radius 4.0 :align 'center :overflow 'hidden :cursor 'pointer
     :bg (cond (is-dragging 'transparent)
               (is-act elev-bg)
               (is-sec (egaf-color-alpha accent 0.10))
               (t 'transparent))
     :border (list 1.0
                   (cond
                    (is-dragging 'transparent)
                    (is-act (egaf-style-get st :border))
                    (is-sec (egaf-color-alpha accent 0.28))
                    (t 'transparent)))
     :hover (unless (or is-act is-dragging) (list :bg hov-bg))
     :on-hover (lambda (ev)
                 (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter)))
     :on-pointer-up
     (lambda (ev)
       (when (eq (plist-get ev :button) 'right)
         (egaf-stop-propagation ev)
         (egfx-browser--shell-tab-context-menu
          buf (egfx-browser--shell-event-anchor-px app ev buf))))
     :on-drag
     (lambda (ev)
       (egfx-browser--shell-handle-tab-drag app 'y buf row-id ev))
     :on-click
     (lambda (ev)
       (if (eq (plist-get ev :button) 'middle)
           (egfx-browser--shell-call-in-browser
            (lambda () (egfx-browser--close-buffer buf)))
         (egfx-browser--shell-activate-tab buf in-drawer)))
     (unless is-dragging
       (list
        (if nhuman
            (egaf-box :width 8.0 :height 8.0 :radius 2.0 :bg warn-col :flex-shrink 0.0)
          (egfx-browser--shell-favicon burl st bpriv buf 16.0))
        (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
          (egaf-text ttl :size (- base-px 0.5)
                     :weight (if is-act 'semibold 'normal)
                     :color (cond (is-act fg) (susp fg-mut) (t fg-sec))
                     :ellipsis t)
          (egaf-text (cond (is-sec (concat "Split · " (if bstart-p "Start Page" host)))
                           (bstart-p "Start Page")
                           (susp (if (string-empty-p host) "Suspended · 0 MB" (concat host " · Suspended")))
                           (t host))
                     :size (- base-px 2.5) :color fg-mut :ellipsis t))
        (when (or audio muted)
          (egaf-box :key mut-id :id mut-id
                    :width 24.0 :height 24.0 :radius 3.0 :align 'center :justify 'center
                    :flex-shrink 0.0 :hover (list :bg hov-bg)
                    :on-click (lambda (ev)
                                (egaf-stop-propagation ev)
                                (egfx-browser-toggle-mute-buffer buf))
            (egfx-browser--vec-speaker (if muted fg-mut ok-col) muted t)))
        (egaf-box :key cls-id :id cls-id
                  :width 20.0 :height 20.0 :radius 3.0 :align 'center :justify 'center
                  :flex-shrink 0.0 :opacity close-op
                  :hover (list :bg (egaf-color-alpha (egaf-style-get st :danger) 0.22))
                  :on-click (lambda (ev)
                              (egaf-stop-propagation ev)
                              (egfx-browser--shell-call-in-browser
                               (lambda () (egfx-browser--close-buffer buf))))
          (egfx-browser--vec-stop (if hovered fg fg-sec) 11.5)))))))

(egaf-defcomponent egfx-browser--sb-group-header
    (&key key gid gtitle gtone gfill count collapsed dark-p
          base-px surf2 hov-bg fg fg-sec fg-mut)
  "Quiet folder-tree group header row with hover-revealed `+` / `⋯` actions."
  (let* ((app (egaf-use-app))
         (hov-sig (egaf-use-signal :hov nil))
         (hovered (egaf-sig-get hov-sig))
         (ghdr-id (intern (format "sb-grp-%s" gid)))
         (gnew-id (intern (format "sb-grp-new-%s" gid)))
         (gmenu-id (intern (format "sb-grp-menu-%s" gid))))
    (egaf-hstack
     :key (or key ghdr-id) :id ghdr-id
     :width 'fill :height 30.0 :padding '(0 5 0 6) :gap 6.0
     :radius 4.0 :align 'center :cursor 'pointer
     :bg 'transparent
     :hover (list :bg hov-bg)
     :on-hover (lambda (ev)
                 (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter)))
     :on-pointer-up (lambda (ev)
                      (when (eq (plist-get ev :button) 'right)
                        (egaf-stop-propagation ev)
                        (egfx-browser--shell-group-context-menu
                         gid (egfx-browser--shell-event-anchor-px app ev))))
     :on-click (lambda (_e)
                 (egfx-browser--shell-call-in-browser
                  (lambda () (egfx-browser-group-toggle-collapse gid))))
     ;; Fixed 12px chevron cell -> center sits at x=12px, aligned with tree guide below
     (egaf-box :width 12.0 :height 16.0 :align 'center :justify 'center :flex-shrink 0.0
       (egaf-icon (if collapsed 'chevron-right 'chevron-down)
                  :size 9.0 :color (if hovered fg-sec fg-mut)))
     ;; Crisp color-coded vector folder icon (open vs closed, zero neon brick!)
     (egfx-browser--vec-folder gtone gfill (not collapsed) 15.0)
     ;; Calm legible group name
     (egaf-text gtitle :size (- base-px 1.0)
                :weight (if collapsed 'medium 'semibold)
                :color (if (or hovered (not collapsed)) fg fg-sec)
                :flex 1.0 :ellipsis t)
     ;; Zero-jitter right action slot: quiet count at rest <-> `+` / `⋯` on hover
     (egaf-zstack :width 42.0 :height 22.0 :flex-shrink 0.0
       (egaf-hstack :width 'fill :height 'fill :align 'center :justify 'end
                    :padding '(0 3 0 0) :pointer-events 'none
                    :opacity (if hovered 0.0 1.0)
         (if collapsed
             (egaf-box :height 17.0 :min-width 18.0 :padding '(0 5) :radius 3.0
                       :align 'center :justify 'center
                       :bg (egaf-color-alpha gtone (if dark-p 0.14 0.10))
               (egaf-text (format "%d" count)
                          :size (- base-px 2.5) :weight 'medium :color gtone :ellipsis nil))
           (egaf-text (format "%d" count)
                      :size (- base-px 2.5) :color fg-mut :ellipsis nil)))
       (egaf-hstack :width 'fill :height 'fill :gap 2.0 :align 'center :justify 'end
                    :opacity (if hovered 1.0 0.0)
         (egaf-box :key gnew-id :id gnew-id
                   :width 20.0 :height 20.0 :radius 3.0
                   :align 'center :justify 'center :flex-shrink 0.0
                   :bg 'transparent :hover (list :bg surf2)
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egfx-browser--shell-call-in-browser
                                (lambda () (egfx-browser-group-new-tab gid))))
           (egfx-browser--vec-plus fg-sec 11.5))
         (egaf-box :key gmenu-id :id gmenu-id
                   :width 20.0 :height 20.0 :radius 3.0
                   :align 'center :justify 'center :flex-shrink 0.0
                   :bg 'transparent :hover (list :bg surf2)
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egfx-browser--shell-group-context-menu
                                gid (egfx-browser--shell-event-anchor-px app ev)))
           (egfx-browser--vec-more fg-sec 12.5)))))))

(defun egfx-browser--render-sidebar (app st _vw _vh &optional in-drawer)
  "Render 260px full-height EGAF sidebar (0px top bar!) or floating IN-DRAWER."
  (let* ((_rev (egaf-get app :rev 0))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (active (egfx-browser--active-browser-buffer))
         (sec-buf (and active (egfx-browser--split-live-secondary active)))
         (act-st (and (buffer-live-p active) (egfx-browser--tabs-buffer-snapshot active)))
         (act-url (or (plist-get act-st :url) ""))
         (act-hover (and (buffer-live-p active)
                         (buffer-local-value 'egfx-browser--hover-url active)))
         (start-p (egfx-browser--start-page-url-p act-url))
         (act-host (cond
                    ((and (stringp act-hover) (not (string-empty-p act-hover)))
                     (concat "↗ " act-hover))
                    (start-p "Search or enter URL…")
                    ((not (string-empty-p (or (egfx-browser--short-host act-url) "")))
                     (egfx-browser--short-host act-url))
                    ((not (string-empty-p act-url)) act-url)
                    (t "Search or enter URL…")))
         (sec-state (and (buffer-live-p active) (not start-p)
                         (with-current-buffer active (egfx-browser--security-state))))
         (can-back (and (buffer-live-p active)
                        (buffer-local-value 'egfx-browser--can-back active)))
         (can-fwd (and (buffer-live-p active)
                       (buffer-local-value 'egfx-browser--can-forward active)))
         (loading (plist-get act-st :loading))
         (bookmarked (and (not (string-empty-p act-url))
                          (not start-p)
                          (if (and (buffer-live-p active)
                                   (fboundp 'egfx-browser--bookmarked-buffer-p))
                              (egfx-browser--bookmarked-buffer-p active)
                            (and (not (plist-get act-st :private))
                                 (egfx-browser--store-bookmark-p act-url)))))
         (act-badges (egfx-browser--shell-active-badges active st base-px t))
         (tabs (egfx-browser--ordered-tabs))
         (pinned (cl-remove-if-not
                  (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                  tabs))
         (regular (cl-remove-if
                   (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                   tabs))
         (earlier (egfx-browser--earlier-tabs))
         (spaces (egfx-browser-space-list))
         (top-h (egfx-browser--shell-topbar-height-dp app))
         (sb-bg (egaf-style-get st :surface-chrome))
         (bdr-chrome (egaf-style-get st :border-chrome))
         (elev-bg (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (hov-bg (egaf-style-get st :surface-hover))
         (dark-p (egaf-style-get st :dark))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (ico-hi (egfx-browser--color-blend sb-bg fg (if dark-p 0.88 0.86)))
         (dis-ico (egfx-browser--color-blend sb-bg fg (if dark-p 0.34 0.34)))
         (accent (egaf-style-get st :accent))
         (warn-col (egaf-style-get st :warning))
         (ok-col (egaf-style-get st :success))
         (drag-st (and egfx-browser--drag-tab-state
                       (eq (plist-get egfx-browser--drag-tab-state :axis) 'y)
                       (buffer-live-p (plist-get egfx-browser--drag-tab-state :buf))
                       egfx-browser--drag-tab-state))
         (drag-buf (and drag-st (plist-get drag-st :buf)))
         (drag-hover-gid (and drag-st (plist-get drag-st :hover-group)))
         (emitted-groups (make-hash-table :test #'equal))
         (tree-nodes nil))
    (cl-labels
        ((render-tab-row (b)
           (let* ((bst (egfx-browser--tabs-buffer-snapshot b))
                  (tid (or (plist-get bst :tab-id) (buffer-name b)))
                  (burl (or (plist-get bst :url) "")))
             (egfx-browser--sb-tab-row
              :key (intern (format "sb-tab-cmp-%s" tid))
              :app app :buf b :in-drawer in-drawer
              :is-act (eq b active) :is-sec (eq b sec-buf)
              :is-dragging (eq b drag-buf)
              :tid tid :burl burl
              :bstart-p (egfx-browser--start-page-url-p burl)
              :bpriv (plist-get bst :private)
              :ttl (egfx-browser--tab-display-title bst)
              :host (or (egfx-browser--short-host burl) "")
              :audio (plist-get bst :playing-audio)
              :muted (plist-get bst :muted)
              :susp (plist-get bst :suspended)
              :nhuman (plist-get bst :need-human)
              :base-px base-px :st st
              :elev-bg elev-bg :hov-bg hov-bg
              :accent accent :warn-col warn-col :ok-col ok-col
              :fg fg :fg-sec fg-sec :fg-mut fg-mut))))
      (dolist (b regular)
        (let* ((gid (or (buffer-local-value 'egfx-browser--group-id b) ""))
               (grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid))))
          (if (null grp)
              (push (render-tab-row b) tree-nodes)
            (unless (gethash gid emitted-groups)
              (puthash gid t emitted-groups)
              (let* ((gcol (or (plist-get grp :color) accent))
                     (gtone (egfx-browser--group-tone gcol dark-p))
                     (gfill (egaf-color-alpha gtone (if dark-p 0.22 0.16)))
                     (gguide (egaf-color-alpha gtone (if dark-p 0.36 0.34)))
                     (gtitle (or (plist-get grp :title) "Stack"))
                     (gcollapsed (plist-get grp :collapsed))
                     (is-drop-tgt (equal gid drag-hover-gid))
                     (members (cl-remove-if-not
                               (lambda (x)
                                 (equal (buffer-local-value 'egfx-browser--group-id x) gid))
                               regular))
                     (gbox-id (intern (format "sb-grp-box-%s" gid))))
                ;; Clean Arc/Linear-style folder tree: colored vector folder header +
                ;; 18px indented member list with a single 1.5px translucent tree guide.
                ;; Zero neon brick header, zero 4-sided card box, zero static action noise.
                (push
                 (egaf-vstack
                  :key gbox-id :id gbox-id
                  :width 'fill :radius 5.0 :overflow 'hidden :gap 0.0
                  :bg (if is-drop-tgt
                          (egaf-color-alpha gtone (if dark-p 0.12 0.09))
                        'transparent)
                  :border (list 1.0 (if is-drop-tgt gtone 'transparent))
                  (egfx-browser--sb-group-header
                   :key (intern (format "sb-grp-hdr-cmp-%s" gid))
                   :gid gid :gtitle gtitle :gtone gtone :gfill gfill
                   :count (length members) :collapsed gcollapsed :dark-p dark-p
                   :base-px base-px :surf2 surf2 :hov-bg hov-bg
                   :fg fg :fg-sec fg-sec :fg-mut fg-mut)
                  (unless gcollapsed
                    ;; Native 1.5px hairline tree guide at x=11.5px (aligned directly under chevron)
                    (egaf-box :width 'fill :padding '(2 0 4 11)
                      (egaf-vstack :width 'fill :padding '(1 0 1 7) :gap 2.0 :overflow 'hidden
                                   :border-left (list 1.5 gguide)
                        (mapcar #'render-tab-row members)))))
                 tree-nodes)))))))
    (let ((right-side-p (and (boundp 'egfx-browser-sidebar-side)
                             (eq egfx-browser-sidebar-side 'right))))
      (egaf-zstack
       :width 'fill :height 'fill :bg sb-bg
       :border-left (when right-side-p (list 1.0 bdr-chrome))
       :border-right (unless right-side-p (list 1.0 bdr-chrome))
       (egaf-vstack :width 'fill :height 'fill
     ;; 1. Embedded Navigation (0.0px locked anchor with Topbar!) & Fixed-Height Address Box
     (egaf-vstack :width 'fill :gap 0.0
                  :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
       ;; Exact `top-h' row with `padding (0 8)' -> `[|] ← → ↻` stay at identical (x, y) on toggle!
       (egaf-hstack :width 'fill :height top-h :padding '(0 8) :justify 'between :align 'center
         (egaf-hstack :gap 2.0 :align 'center
           (egfx-browser--shell-icon-btn
            'sb-btn-collapse (egfx-browser--vec-sidebar fg)
            :style st :size 28.0 :active t
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser
                         #'egfx-browser-sidebar-toggle)))
           (egfx-browser--shell-icon-btn
            'sb-btn-back (egfx-browser--vec-back (if can-back ico-hi dis-ico))
            :style st :size 28.0 :disabled (not can-back)
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser #'egfx-browser-back)))
           (egfx-browser--shell-icon-btn
            'sb-btn-fwd (egfx-browser--vec-forward (if can-fwd ico-hi dis-ico))
            :style st :size 28.0 :disabled (not can-fwd)
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser #'egfx-browser-forward)))
           (egfx-browser--shell-icon-btn
            'sb-btn-reload
            (if loading
                (egfx-browser--vec-stop warn-col 14.0)
              (egfx-browser--vec-reload ico-hi))
            :style st :size 28.0
            :on-click (lambda (ev)
                        (let ((hard (memq 'shift (plist-get ev :modifiers))))
                          (egfx-browser--shell-call-in-browser
                           (if loading
                               #'egfx-browser-stop
                             (lambda () (egfx-browser-reload hard))))))))
         (egaf-hstack :gap 2.0 :align 'center
           (egfx-browser--shell-icon-btn
            'sb-btn-split (egfx-browser--vec-split (if sec-buf fg ico-hi))
            :style st :size 28.0 :active (and sec-buf t)
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser
                         #'egfx-browser-split-toggle)))
           (egfx-browser--shell-icon-btn
            'sb-btn-bookmark
            (egfx-browser--vec-star (cond (start-p dis-ico)
                                          (bookmarked warn-col)
                                          (t ico-hi))
                                    bookmarked)
            :style st :size 28.0 :disabled start-p
            :on-click (lambda (ev)
                        (let ((edit-p (memq 'shift (plist-get ev :modifiers))))
                          (egfx-browser--shell-call-in-browser
                           (lambda () (egfx-browser-bookmark-toggle edit-p))))))
           (egfx-browser--shell-icon-btn
            'sb-btn-menu (egfx-browser--vec-menu ico-hi)
            :style st :size 28.0
            :on-click (lambda (_e)
                        (egfx-browser--shell-call-in-browser #'egfx-browser-menu)))))
       ;; Fixed-height 32px Address / Hub Box with inline security padlock + inline status
       ;; badges (`Aa`, `PRIV`, `READ`, etc.) -> 0.0px vertical jitter across ALL tab switches!
       (egaf-box :width 'fill :padding '(0 8 8 8)
         (if (and egfx-browser--inline-url-open-p
                  (eq app egfx-browser--inline-url-target-app))
             (egfx-browser--render-inline-url-bar app st 32.0 base-px)
           (egaf-hstack :id 'sb-addr-pill :width 'fill :height 32.0 :padding '(0 7)
                        :gap 5.0 :radius 4.0 :align 'center :overflow 'hidden :cursor 'pointer
                        :bg (egaf-style-get st :input-bg)
                        :border (list 1.0 (egaf-style-get st :border-subtle))
                        :hover (list :bg hov-bg)
                        :on-double-click (lambda (ev)
                                           (egaf-stop-propagation ev)
                                           (egfx-browser-inline-edit-url))
                        :on-click (lambda (_e)
                                    (egfx-browser--shell-call-in-browser
                                     #'egfx-browser-omni-switcher))
             (if (eq sec-state 'secure)
                 (egaf-box :id 'sb-addr-lock :width 18.0 :height 18.0 :radius 3.0
                           :align 'center :justify 'center :flex-shrink 0.0
                           :hover (list :bg surf2)
                           :on-click (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (egfx-browser--shell-call-in-browser
                                        #'egfx-browser-page-info))
                   (egfx-browser--vec-lock fg-mut))
               (egfx-browser--vec-search fg-mut 13.5))
             (egaf-text act-host :size (- base-px 1.0)
                        :color (if act-hover accent fg-sec)
                        :flex 1.0 :min-width 42.0 :ellipsis t)
             (when act-badges
               (egaf-hstack :id 'sb-addr-badges :gap 3.0 :align 'center
                            :flex-shrink 0.0 :overflow 'hidden
                 act-badges))
             (egaf-box :id 'sb-addr-edit :height 20.0 :padding '(0 5) :radius 3.0
                       :align 'center :justify 'center :flex-shrink 0.0
                       :bg surf2 :hover (list :bg elev-bg)
                       :on-click (lambda (ev)
                                   (egaf-stop-propagation ev)
                                   (egfx-browser-inline-edit-url))
               (egaf-text "URL" :size (- base-px 2.5) :weight 'semibold :color fg-sec))))))
     ;; 2. 4-Column Pinned Dock Grid with Real 16x16 Favicons
     (when pinned
       (egaf-box :width 'fill :padding '(8 10 4 10)
         (egaf-grid :id 'sb-pinned-grid :width 'fill
                    :cols '((:fr 1) (:fr 1) (:fr 1) (:fr 1)) :gap 6.0
           (mapcar
            (lambda (pb)
              (let* ((pst (egfx-browser--tabs-buffer-snapshot pb))
                     (ptid (or (plist-get pst :tab-id) (buffer-name pb)))
                     (is-act (eq pb active))
                     (phome (or (plist-get pst :pinned-home-url) ""))
                     (purl (or (plist-get pst :url) ""))
                     (drifted (and (not (string-empty-p phome)) (not (equal phome purl))))
                     (paudio (plist-get pst :playing-audio))
                     (pmuted (plist-get pst :muted))
                     (pid-sym (intern (format "sb-pin-%s" ptid)))
                     (pmut-sym (intern (format "sb-pin-mute-%s" ptid))))
                (egaf-zstack
                 :key pid-sym :id pid-sym
                 :height 36.0 :radius 4.0 :cursor 'pointer
                 :bg (if is-act elev-bg surf2)
                 :border (list 1.0 (if is-act (egaf-style-get st :border) 'transparent))
                 :hover (list :bg hov-bg)
                 :on-pointer-up
                 (lambda (ev)
                   (when (eq (plist-get ev :button) 'right)
                     (egaf-stop-propagation ev)
                     (egfx-browser--shell-tab-context-menu
                      pb (egfx-browser--shell-event-anchor-px app ev pb))))
                 :on-click
                 (lambda (_e)
                   (if (and is-act drifted)
                       (egfx-browser--shell-call-in-browser
                        (lambda () (egfx-browser-pinned-reset pb)))
                     (egfx-browser--shell-activate-tab pb in-drawer)))
                 (egaf-hstack :width 'fill :height 'fill :align 'center :justify 'center :gap 4.0
                   (egfx-browser--shell-favicon purl st (plist-get pst :private) pb 18.0)
                   (when drifted
                     (egaf-box :width 5.0 :height 5.0 :radius 99.0 :bg accent)))
                 (when (or paudio pmuted)
                   (egaf-box :key pmut-sym :id pmut-sym
                             :position 'absolute :right 2.0 :top 2.0
                             :width 17.0 :height 17.0 :radius 3.0
                             :align 'center :justify 'center :bg elev-bg
                             :on-click (lambda (ev)
                                         (egaf-stop-propagation ev)
                                         (egfx-browser-toggle-mute-buffer pb))
                     (egfx-browser--vec-speaker (if pmuted fg-mut ok-col) pmuted t))))))
            pinned))))
     ;; 3. Scrollable Main Tab Tree + `+ New Tab` / `+ Group` + `Earlier` Drawer
     (egaf-scroll :scroll-id 'sb-tabs-scroll :flex 1.0 :width 'fill :padding '(6 8)
       (egaf-vstack :width 'fill :gap 3.0
         (nreverse tree-nodes)
         (egaf-hstack :width 'fill :gap 5.0 :align 'center
           (egaf-hstack :id 'sb-btn-new :flex 1.0 :height 30.0 :padding '(0 10)
                        :gap 8.0 :radius 3.0 :align 'center :cursor 'pointer
                        :hover (list :bg hov-bg)
                        :on-click (lambda (_e)
                                    (egfx-browser--shell-call-in-browser
                                     (lambda ()
                                       (when in-drawer
                                         (setq egfx-browser--shell-sidebar-expanded nil)
                                         (egfx-browser--shell-hide-drawer))
                                       (egfx-browser--open-with-options
                                        egfx-browser-home-url))))
             (egfx-browser--vec-plus fg-sec 14.0)
             (egaf-text "New Tab" :size (- base-px 0.5) :color fg-sec))
           (egaf-hstack :id 'sb-btn-new-group :height 26.0 :padding '(0 8)
                        :gap 4.0 :radius 3.0 :align 'center :flex-shrink 0.0
                        :cursor 'pointer :bg 'transparent :hover (list :bg hov-bg)
                        :on-click (lambda (_e)
                                    (egfx-browser--shell-call-in-browser
                                     #'egfx-browser-group-menu))
             (egfx-browser--vec-plus fg-mut 11.5)
             (egaf-text "Group" :size (- base-px 1.5) :color fg-mut :ellipsis nil)))
         ;; Quiet `Earlier` (archived) collapsible drawer
         (when earlier
           (egaf-vstack :width 'fill :margin '(8 0 0 0) :padding '(6 0 0 0) :gap 3.0
                        :border-top (list 1.0 (egaf-style-get st :border-subtle))
             (egaf-hstack :id 'sb-earlier-toggle :width 'fill :height 28.0
                          :padding '(0 8) :gap 6.0 :radius 4.0 :align 'center :cursor 'pointer
                          :hover (list :bg hov-bg)
                          :on-click (lambda (_e)
                                      (setq egfx-browser--shell-earlier-expanded
                                            (not egfx-browser--shell-earlier-expanded))
                                      (egfx-browser--shell-bump))
               (egaf-icon (if egfx-browser--shell-earlier-expanded
                              'chevron-down 'chevron-right)
                          :size 11.0 :color fg-mut)
               (egaf-text (format "Earlier (%d)" (length earlier))
                          :size (- base-px 1.5) :weight 'semibold :color fg-sec
                          :flex 1.0 :ellipsis t)
               (egaf-box :id 'sb-earlier-clear :height 20.0 :padding '(0 7) :radius 3.0
                         :align 'center :justify 'center :hover (list :bg surf2)
                         :on-click (lambda (ev)
                                     (egaf-stop-propagation ev)
                                     (egfx-browser--shell-call-in-browser
                                      #'egfx-browser-earlier-clear))
                 (egaf-text "Clear" :size (- base-px 2.5) :color fg-mut)))
             (when egfx-browser--shell-earlier-expanded
               (egaf-vstack :width 'fill :gap 2.0
                 (mapcar
                  (lambda (eb)
                    (let* ((est (egfx-browser--tabs-buffer-snapshot eb))
                           (etid (or (plist-get est :tab-id) (buffer-name eb)))
                           (ettl (egfx-browser--tab-display-title est))
                           (eid (intern (format "sb-earlier-%s" etid))))
                      (egaf-hstack :key eid :id eid
                                   :width 'fill :height 30.0 :padding '(0 10) :gap 7.0
                                   :radius 4.0 :align 'center :cursor 'pointer
                                   :hover (list :bg hov-bg)
                                   :on-click (lambda (_e)
                                               (egfx-browser--shell-activate-tab eb in-drawer))
                        (egfx-browser--shell-favicon (plist-get est :url) st
                                                     (plist-get est :private) eb 14.0)
                        (egaf-text ettl :size (- base-px 1.0) :color fg-sec
                                   :flex 1.0 :ellipsis t))))
                  earlier)))))))
     ;; 4. Bottom Flat Auto-Wrapping Space Grid (all Spaces visible at a glance)
     (egaf-vstack :width 'fill :padding '(7 9 9 9) :gap 6.0
                  :border-top (list 1.0 (egaf-style-get st :border-subtle))
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-text "SPACES" :size (- base-px 3.0) :weight 'semibold :color fg-mut)
         (egfx-browser--shell-icon-btn
          'sb-space-add (egfx-browser--vec-plus fg-sec 12.5)
          :style st :size 22.0
          :on-click (lambda (_e)
                      (egfx-browser--shell-call-in-browser
                       #'egfx-browser-space-create))))
       (egaf-hstack :id 'sb-spaces-grid :width 'fill :wrap t :gap 5.0 :align 'center
         (mapcar
          (lambda (sp)
            (let* ((sid (plist-get sp :session-id))
                   (lbl (plist-get sp :display-label))
                   (col (or (plist-get sp :display-color) accent))
                   (is-act (plist-get sp :active))
                   (prof (or (plist-get sp :profile) ""))
                   (sp-id (intern (format "sb-space-%s" sid))))
              (egaf-hstack
               :key sp-id :id sp-id
               :height 26.0 :padding '(0 8) :gap 5.0 :radius 3.0
               :max-width 232.0 :overflow 'hidden
               :align 'center :flex-shrink 0.0 :cursor 'pointer
               :bg (if is-act elev-bg surf2)
               :border (list 1.0 (if is-act (egaf-style-get st :border) 'transparent))
               :hover (unless is-act (list :bg hov-bg))
               :on-pointer-up (lambda (ev)
                                (when (eq (plist-get ev :button) 'right)
                                  (egaf-stop-propagation ev)
                                  (egfx-browser--shell-space-context-menu
                                   sid (egfx-browser--shell-event-anchor-px app ev))))
               :on-click (lambda (_e)
                           (unless is-act
                             (egfx-browser--shell-call-in-browser
                              (lambda () (egfx-browser-space-switch sid)))))
               (egaf-box :width 6.0 :height 6.0 :radius 99.0 :bg col :flex-shrink 0.0)
               (egaf-text (if (and is-act (not (string-empty-p prof))
                                   (not (string= prof "default")))
                              (format "%s · %s" lbl prof)
                            lbl)
                          :size (- base-px 1.5)
                          :weight (if is-act 'semibold 'normal)
                          :color (if is-act fg fg-sec) :ellipsis t))))
          spaces))))
       ;; 120 FPS lifted floating sidebar tab row glued directly to the user's cursor!
       (when drag-st
         (let* ((dst (egfx-browser--tabs-buffer-snapshot drag-buf))
                (durl (or (plist-get dst :url) ""))
                (dttl (egfx-browser--tab-display-title dst))
                (dhost (or (egfx-browser--short-host durl) ""))
                (dw (plist-get drag-st :tab-w))
                (dh (plist-get drag-st :tab-h))
                (gx (plist-get drag-st :tab-x))
                (gy (max 48.0 (min (- (float (or (egaf-app-height app) 700.0)) dh 48.0)
                                   (- (plist-get drag-st :cur-y)
                                      (plist-get drag-st :grab-offset)))))
                (drop-grp (and drag-hover-gid (egfx-browser--group-get drag-hover-gid)))
                (ghost-bdr (if drop-grp
                               (or (plist-get drop-grp :color) accent)
                             (egaf-color-alpha fg (if dark-p 0.20 0.16)))))
           (egaf-hstack
            :id 'sb-drag-ghost
            :position 'absolute :left gx :top gy
            :width dw :height dh :padding '(0 9) :gap 8.0 :radius 7.0
            :align 'center :overflow 'hidden :pointer-events 'none
            :bg elev-bg
            :border (list 1.0 ghost-bdr)
            :shadow (list :blur 14.0 :dy 4.0 :color (if dark-p "#00000078" "#00000024"))
            (egfx-browser--shell-favicon durl st (plist-get dst :private) drag-buf 16.0)
            (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
              (egaf-text dttl :size (- base-px 0.5) :weight 'semibold :color fg :ellipsis t)
              (egaf-text (if (egfx-browser--start-page-url-p durl) "Start Page" dhost)
                         :size (- base-px 2.5) :color fg-mut :ellipsis t)))))))))

(defun egfx-browser--render-shell (app st vw vh)
  "Root EGAF chrome dispatcher switching smoothly between top bar and sidebar."
  (if (and (>= vh 120.0) (<= vw 420.0))
      (egfx-browser--render-sidebar app st vw vh nil)
    (egfx-browser--render-topbar app st vw vh)))

;; ---------------------------------------------------------------------------
;; Persistent EGAF Shell & Narrow `< 900px' Floating Drawer Lifecycle
;; ---------------------------------------------------------------------------

(defun egfx-browser--modal-scrim-supported-p (&optional parent)
  "Return non-nil when PARENT supports a translucent GPU backdrop scrim."
  (or egfx-browser--force-egaf-shell
      (let ((f (or (and (framep parent) (frame-live-p parent) parent)
                   (selected-frame))))
        (and (not noninteractive)
             (framep f)
             (frame-live-p f)
             (display-graphic-p f)
             (egfx-available-p 'native-gpu f)
             (plist-get (egfx-capabilities f) :transparent)))))

(defun egfx-browser--shell-ensure-app ()
  "Ensure the persistent EGAF browser chrome app is mounted and return it."
  (if (and (egaf-live-p egfx-browser--shell-app)
           (buffer-live-p egfx-browser--shell-buffer))
      (progn
        (egfx-browser--shell-sync-app-styles)
        egfx-browser--shell-app)
    (let ((buf (get-buffer-create " *egfx-browser-chrome*"))
          (toks (egfx-browser--shell-theme-tokens)))
      (with-current-buffer buf
        (setq-local mode-line-format nil
                    header-line-format nil
                    cursor-type nil))
      (setq egfx-browser--shell-last-style-sig toks
            egfx-browser--shell-buffer buf
            egfx-browser--shell-app
            (egaf-mount
             :name 'egfx-browser-chrome
             :buffer buf
             :in (if egfx-browser--force-egaf-shell
                     'detached
                   (list :buffer buf
                         :rect-fn #'egfx-browser--shell-chrome-rect))
             :backend (when egfx-browser--force-egaf-shell 'mock)
             :palette 'emacs
             :style-overrides toks
             :scale (egfx-browser--shell-ui-scale-override)
             :width 1200 :height (egfx-browser--shell-effective-topbar-height)
             :state '(:rev 0)
             :render #'egfx-browser--render-shell))
      (when (and (not egfx-browser--force-egaf-shell)
                 (not noninteractive)
                 (display-graphic-p)
                 (egfx-available-p 'native-gpu))
        (when (egfx-browser--modal-scrim-supported-p)
          (ignore-errors (egfx-browser--modal-scrim-ensure)))
        (when (eq system-type 'windows-nt)
          (run-with-idle-timer
           0.45 nil
           (lambda ()
             (when (and (egaf-live-p egfx-browser--shell-app)
                        (not egfx-browser--omni-open-p)
                        (not (and (framep egfx-browser--omni-frame)
                                  (frame-live-p egfx-browser--omni-frame))))
               (when-let* ((w (egfx-browser--primary-browser-window))
                           (pf (window-frame w)))
                 (when (and (frame-live-p pf) (display-graphic-p pf))
                   (ignore-errors (egfx-browser--omni-ensure-app pf)))))))))
      egfx-browser--shell-app)))

(defun egfx-browser--shell-drawer-visible-p ()
  "Return non-nil when the narrow split-window floating drawer is visible."
  (and (framep egfx-browser--drawer-frame)
       (frame-live-p egfx-browser--drawer-frame)
       (frame-visible-p egfx-browser--drawer-frame)))

(defun egfx-browser--shell-dismiss-drawer ()
  "Dismiss the narrow split-window floating drawer cleanly (e.g. on `ESC')."
  (setq egfx-browser--shell-sidebar-expanded nil)
  (egfx-browser--shell-hide-drawer)
  (egfx-browser--shell-sync))

(defun egfx-browser--shell-hide-drawer ()
  "Hide the narrow split-window floating drawer child-frame without deleting it."
  (when (egfx-browser--shell-drawer-visible-p)
    (make-frame-invisible egfx-browser--drawer-frame t)
    (when (fboundp 'egfx-refresh)
      (egfx-refresh))))

(defun egfx-browser--shell-sync-drawer (win geom)
  "Show, position, or hide the floating `< 900px' overlay drawer for WIN / GEOM."
  (let ((drect (and geom (plist-get geom :drawer-rect))))
    (if (or (null drect) noninteractive (not (display-graphic-p)))
        (egfx-browser--shell-hide-drawer)
      (let* ((parent (window-frame win))
             (toks (egfx-browser--shell-theme-tokens parent))
             (dx (nth 0 drect))
             (dy (nth 1 drect))
             (dw (nth 2 drect))
             (dh (nth 3 drect)))
        (unless (and (framep egfx-browser--drawer-frame)
                     (frame-live-p egfx-browser--drawer-frame)
                     (eq (frame-parent egfx-browser--drawer-frame) parent))
          (when (egaf-live-p egfx-browser--drawer-app)
            (ignore-errors (egaf-unmount egfx-browser--drawer-app)))
          (setq egfx-browser--drawer-app nil)
          (let ((frame-resize-pixelwise t)
                (dbuf (get-buffer-create " *egfx-browser-drawer*")))
            (setq egfx-browser--drawer-frame
                  (egfx-browser--popup-make-frame
                   parent :width 34 :height 24 :fringe 0
                   :bg (plist-get toks :surface-chrome)
                   :fg (plist-get toks :text)
                   :border-color (plist-get toks :border)
                   :extra-params `((width . (text-pixels . ,dw))
                                   (height . (text-pixels . ,dh))
                                   (internal-border-width . 0)
                                   (child-frame-border-width . 1))))
            (with-current-buffer dbuf
              (setq-local mode-line-format nil
                          header-line-format nil
                          cursor-type nil))
            (set-window-buffer (frame-root-window egfx-browser--drawer-frame) dbuf)
            (setq egfx-browser--drawer-app
                  (egaf-mount
                   :name 'egfx-browser-drawer
                   :buffer dbuf
                   :in egfx-browser--drawer-frame
                   :palette 'emacs
                   :style-overrides toks
                   :scale (egfx-browser--shell-ui-scale-override)
                   :width dw :height dh
                   :state '(:rev 0)
                   :render (lambda (a s w h)
                             (egfx-browser--render-sidebar a s w h t))))))
        (let ((frame-resize-pixelwise t)
              (ibw (max 0 (or (ignore-errors (frame-internal-border-width parent)) 0))))
          (set-frame-size egfx-browser--drawer-frame dw dh t)
          (when-let* ((cv (and (egaf-live-p egfx-browser--drawer-app)
                               (egaf-canvas-of egfx-browser--drawer-app))))
            (egfx-configure cv :width dw :height dh))
          (set-frame-position egfx-browser--drawer-frame
                              (max 0 (- dx ibw))
                              (max 0 (- dy ibw))))
        (when (egaf-live-p egfx-browser--drawer-app)
          (egaf-update egfx-browser--drawer-app :rev #'1+))
        (unless (frame-visible-p egfx-browser--drawer-frame)
          (make-frame-visible egfx-browser--drawer-frame))
        (when (eq (selected-frame) egfx-browser--drawer-frame)
          (select-frame parent))))))

(defun egfx-browser--shell-internal-frame-p (frame)
  "Return non-nil when FRAME is an internal EGAF popup or PiP child-frame."
  (or (eq frame (and (boundp 'egfx-browser--pip-frame) egfx-browser--pip-frame))
      (memq frame (list egfx-browser--drawer-frame
                        egfx-browser--preview-frame
                        egfx-browser--omni-frame
                        egfx-browser--info-egaf-frame
                        egfx-browser--toast-egaf-frame
                        egfx-browser--cmd-egaf-frame
                        egfx-browser--find-egaf-frame
                        egfx-browser--ctx-menu-frame))))

(defun egfx-browser--shell-sync-window-mode-lines ()
  "Hide or restore window-level `mode-line-format' on active EGAF browser windows.
Leaves buffer-local `mode-line-format' intact and immediately restores normal
Emacs `mode-line' whenever a window switches to any non-browser buffer."
  (let ((any-changed nil))
    (dolist (fr (frame-list))
      (when (and (frame-live-p fr)
                 (not (egfx-browser--shell-internal-frame-p fr)))
        (let ((fs-active (plist-get (frame-parameter fr 'egfx-browser-fullscreen-state)
                                    :active)))
          (dolist (w (window-list fr 'no-minibuf))
            (when (window-live-p w)
              (let* ((has-browser (and (egfx-browser--all-buffers t)
                                       (with-current-buffer (window-buffer w)
                                         (derived-mode-p 'egfx-browser-mode))))
                     (want-hide (and has-browser
                                     (or fs-active
                                         (and (not egfx-browser-show-mode-line)
                                              (egfx-browser--shell-active-p w))))))
                (cond
                 (want-hide
                  (when (or (null (window-parameter w 'mode-line-format))
                            (window-parameter w 'egfx-browser-hid-mode-line))
                    (unless (eq (window-parameter w 'mode-line-format) 'none)
                      (set-window-parameter w 'egfx-browser-hid-mode-line t)
                      (set-window-parameter w 'mode-line-format 'none)
                      (force-window-update w)
                      (setq any-changed t))))
                 ((window-parameter w 'egfx-browser-hid-mode-line)
                  (set-window-parameter w 'egfx-browser-hid-mode-line nil)
                  (when (eq (window-parameter w 'mode-line-format) 'none)
                    (set-window-parameter w 'mode-line-format nil))
                  (force-window-update w)
                  (setq any-changed t)))))))))
    any-changed))

(defun egfx-browser--shell-bump ()
  "Increment reactive `:rev' on live EGAF shell/drawer/omni/find apps."
  (when (egaf-live-p egfx-browser--shell-app)
    (egaf-update egfx-browser--shell-app :rev #'1+))
  (when (egaf-live-p egfx-browser--drawer-app)
    (egaf-update egfx-browser--drawer-app :rev #'1+))
  (when (and egfx-browser--omni-open-p (egaf-live-p egfx-browser--omni-app))
    (egaf-update egfx-browser--omni-app :rev #'1+))
  (when (and egfx-browser--find-egaf-open-p (egaf-live-p egfx-browser--find-egaf-app))
    (egaf-update egfx-browser--find-egaf-app :rev #'1+)))

(defun egfx-browser--shell-sync-now ()
  "Synchronize `header-line-format', EGAF chrome surface, drawer, and Split View."
  (egfx-browser--shell-sync-window-mode-lines)
  (let* ((win (egfx-browser--primary-browser-window))
         (active-p (and (window-live-p win)
                        (egfx-browser--shell-active-p win))))
    (dolist (b (egfx-browser--all-buffers t))
      (when (buffer-live-p b)
        (with-current-buffer b
          (unless (and (boundp 'egfx-browser--pip-buffer)
                       (eq b egfx-browser--pip-buffer))
            (let ((want-hl (and egfx-browser--show-header-line (not active-p))))
              (if want-hl
                  (unless header-line-format
                    (setq-local header-line-format '(:eval (egfx-browser--header-line))))
                (when header-line-format
                  (setq-local header-line-format nil))))))))
    (if (not active-p)
        (progn
          (egfx-browser--shell-hide-hover-preview)
          (egfx-browser--shell-hide-drawer)
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))
      (egfx-browser--shell-ensure-app)
      (when (window-live-p win)
        (egfx-browser--shell-sync-app-styles (window-frame win))
        (let ((geom (egfx-browser--window-shell-geometry win)))
          (egfx-browser--shell-sync-drawer win geom)))
      (egfx-browser--shell-ensure-split-mounted)
      ;; Single atomic CATransaction pass: `egfx-refresh' fires `:on-resize'
      ;; (rendering the new sidebar/topbar layout BEFORE native configure) and
      ;; commits Chrome + WebView geometry on the exact same VSync frame!
      (let* ((app egfx-browser--shell-app)
             (pre-w (and (egaf-live-p app) (float (egaf-app-width app))))
             (pre-h (and (egaf-live-p app) (float (egaf-app-height app)))))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh))
        (when (egaf-live-p app)
          (let* ((crect (egfx-browser--shell-chrome-rect))
                 (sc (max 0.5 (egaf-app-effective-scale app)))
                 (cw (and crect (plist-get crect :w)))
                 (ch (and crect (plist-get crect :h)))
                 (lw (and (numberp cw) (> cw 0) (/ (float cw) sc)))
                 (lh (and (numberp ch) (> ch 0) (/ (float ch) sc)))
                 (did-resize (and pre-w pre-h
                                  (or (> (abs (- pre-w (float (egaf-app-width app)))) 0.05)
                                      (> (abs (- pre-h (float (egaf-app-height app)))) 0.05)))))
            (when (and lw lh
                       (or (> (abs (- lw (float (egaf-app-width app)))) 0.05)
                           (> (abs (- lh (float (egaf-app-height app)))) 0.05)))
              (setf (egaf-app-width app) lw
                    (egaf-app-height app) lh)
              (setq did-resize nil))
            (if did-resize
                ;; Chrome already refreshed synchronously inside `egfx-refresh';
                ;; only bump auxiliary drawer/omni apps if open.
                (progn
                  (when (egaf-live-p egfx-browser--drawer-app)
                    (egaf-update egfx-browser--drawer-app :rev #'1+))
                  (when (and egfx-browser--omni-open-p (egaf-live-p egfx-browser--omni-app))
                    (egaf-update egfx-browser--omni-app :rev #'1+)))
              ;; `egfx-browser--shell-bump' already flushes `app' once via
              ;; `egaf-update'; do not call `egaf-refresh' a second time!
              (egfx-browser--shell-bump))))))))

(defun egfx-browser--shell-sync (&optional immediate)
  "Coalesce or immediately execute EGAF shell & WebView synchronization."
  (if (or immediate egfx-browser--force-egaf-shell)
      (progn
        (when (timerp egfx-browser--shell-sync-timer)
          (cancel-timer egfx-browser--shell-sync-timer)
          (setq egfx-browser--shell-sync-timer nil))
        (egfx-browser--shell-sync-now))
    (unless (timerp egfx-browser--shell-sync-timer)
      (setq egfx-browser--shell-sync-timer
            (run-at-time 0 nil
                         (lambda ()
                           (setq egfx-browser--shell-sync-timer nil)
                           (egfx-browser--shell-sync-now)))))))

(defun egfx-browser--shell-sidebar-toggle (&optional _focus)
  "Toggle the EGAF full-height sidebar (wide) or floating overlay drawer (narrow)."
  (egfx-browser--shell-hide-hover-preview)
  (if (eq (egfx-browser--effective-chrome-layout) 'sidebar)
      (progn
        (setq egfx-browser-chrome-layout 'topbar
              egfx-browser--shell-sidebar-expanded nil)
        (with-suppressed-warnings ((obsolete egfx-browser-tab-style))
          (setq egfx-browser-tab-style 'compact)))
    (setq egfx-browser--shell-sidebar-expanded
          (not egfx-browser--shell-sidebar-expanded)))
  (egfx-browser--shell-sync t)
  egfx-browser--shell-sidebar-expanded)

(defun egfx-browser--shell-detach-for-idle-teardown ()
  "Hide and detach persistent EGAF shell for atomic last-tab close batching.
Returns `(SHELL-APP . SHELL-BUFFER)' for post-batch disposal."
  (when (timerp egfx-browser--shell-sync-timer)
    (cancel-timer egfx-browser--shell-sync-timer)
    (setq egfx-browser--shell-sync-timer nil))
  (setq egfx-browser--split-secondary-buffer nil
        egfx-browser--split-focused-pane 'primary
        egfx-browser--drag-tab-state nil
        egfx-browser--shell-sidebar-expanded nil)
  (when (fboundp 'egfx-browser--transition-cover-clear)
    (egfx-browser--transition-cover-clear nil))
  (egfx-browser--shell-hide-hover-preview)
  (egfx-browser--shell-hide-drawer)
  (egfx-browser--inline-url-close)
  (egfx-browser--ctx-menu-egaf-close)
  (egfx-browser--find-egaf-close)
  (egfx-browser--omni-close)
  (egfx-browser--info-egaf-close)
  (egfx-browser--cmd-egaf-close)
  (egfx-browser--toast-egaf-close t)
  (egfx-browser--modal-scrim-teardown)
  (dolist (fr (frame-list))
    (when (and (frame-live-p fr)
               (not (egfx-browser--shell-internal-frame-p fr)))
      (dolist (w (window-list fr 'no-minibuf))
        (when (and (window-live-p w)
                   (window-parameter w 'egfx-browser-hid-mode-line))
          (set-window-parameter w 'egfx-browser-hid-mode-line nil)
          (when (eq (window-parameter w 'mode-line-format) 'none)
            (set-window-parameter w 'mode-line-format nil))
          (force-window-update w)))))
  (let ((app egfx-browser--shell-app)
        (sbuf egfx-browser--shell-buffer))
    (setq egfx-browser--shell-app nil
          egfx-browser--shell-buffer nil)
    (when-let* ((scv (and (egaf-live-p app) (egaf-canvas-of app))))
      (when (egfx-live-p scv)
        (ignore-errors
          (egfx-configure scv :in (list :rect-fn #'ignore) :visible nil))))
    (cons app sbuf)))

(defun egfx-browser--shell-finish-idle-teardown (pair)
  "Finish unmounting `(SHELL-APP . SHELL-BUFFER)' PAIR after batch commit."
  (when (consp pair)
    (let ((app (car pair))
          (sbuf (cdr pair)))
      (when (egaf-live-p app)
        (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p sbuf)
        (ignore-errors (kill-buffer sbuf))))))

(defun egfx-browser--shell-teardown-if-idle ()
  "Dispose persistent EGAF shell surfaces when all browser tabs have closed."
  (unless (egfx-browser--all-buffers t)
    (when (fboundp 'egfx-browser--spare-discard)
      (egfx-browser--spare-discard))
    (let ((pair (egfx-browser--shell-detach-for-idle-teardown)))
      (egfx-browser--shell-finish-idle-teardown pair))))

(defun egfx-browser--on-window-size-change (_frame)
  "Keep browser shell chrome and modal backdrop scrim synced across resizes."
  (when (and (fboundp 'egfx-browser--all-buffers)
             (egfx-browser--all-buffers))
    (egfx-browser--shell-sync)
    (when (and egfx-browser--find-egaf-open-p
               (fboundp 'egfx-browser--find-egaf-sync-geometry))
      (egfx-browser--find-egaf-sync-geometry))
    (when (fboundp 'egfx-browser--modal-scrim-sync)
      (egfx-browser--modal-scrim-sync))))

(add-hook 'window-size-change-functions #'egfx-browser--on-window-size-change)

;; ---------------------------------------------------------------------------
;; Unified GPU Modal Backdrop Scrim & Soft Elevation Shadow
;; ---------------------------------------------------------------------------

(defun egfx-browser--modal-scrim-active-target ()
  "Return active centered modal plist `(:parent :modal-frame :radius)', or nil."
  (cond
   (egfx-browser--cmd-egaf-open-p
    (list :kind 'cmd
          :parent egfx-browser--cmd-egaf-parent
          :modal-frame egfx-browser--cmd-egaf-frame
          :radius 6.0))
   (egfx-browser--omni-open-p
    (list :kind 'omni
          :parent egfx-browser--omni-parent-frame
          :modal-frame egfx-browser--omni-frame
          :radius 6.0))
   (egfx-browser--info-egaf-open-p
    (list :kind 'info
          :parent egfx-browser--info-egaf-parent
          :modal-frame egfx-browser--info-egaf-frame
          :radius 6.0))
   (t nil)))

(defun egfx-browser--modal-scrim-dismiss ()
  "Dismiss whichever centered EGAF modal is currently open."
  (cond
   (egfx-browser--cmd-egaf-open-p (egfx-browser--cmd-egaf-close))
   (egfx-browser--omni-open-p (egfx-browser--omni-close))
   (egfx-browser--info-egaf-open-p (egfx-browser--info-egaf-close))))

(defun egfx-browser--modal-scrim-rect ()
  "Reactive `:rect-fn' covering the parent frame while a centered modal is open.
Requires the modal child frame itself to be visible so the scrim never appears
before `egfx--detect-child-frame-occlusion' can punch its hole."
  (when-let* ((tgt (egfx-browser--modal-scrim-active-target))
              (parent (plist-get tgt :parent))
              (cf (plist-get tgt :modal-frame)))
    (when (and (framep parent)
               (frame-live-p parent)
               (display-graphic-p parent)
               (egfx-browser--modal-scrim-supported-p parent)
               (framep cf)
               (frame-live-p cf)
               (eq (frame-visible-p cf) t))
      (list :frame parent
            :x 0
            :y 0
            :w (max 1 (frame-pixel-width parent))
            :h (max 1 (frame-pixel-height parent))
            :visible t))))

(defun egfx-browser--modal-scrim-paint (cv &optional target)
  "Render translucent backdrop veil and soft GPU elevation shadow on CV."
  (when (egfx-live-p cv)
    (let* ((tgt (or target (egfx-browser--modal-scrim-active-target)))
           (parent (plist-get tgt :parent))
           (cf (plist-get tgt :modal-frame))
           (rad (float (or (plist-get tgt :radius) 6.0)))
           (toks (egfx-browser--shell-theme-tokens parent))
           (dark-p (plist-get toks :dark))
           (scrim-col (if dark-p
                          (egaf-color-alpha "#05070c" egfx-browser--modal-scrim-dark-alpha)
                        (egaf-color-alpha "#0f172a" egfx-browser--modal-scrim-light-alpha)))
           (sh1-col (if dark-p "#00000084" "#0f172a36"))
           (sh2-col (if dark-p "#00000058" "#0f172a1e"))
           (mx nil) (my nil) (mw 0.0) (mh 0.0)
           (ops nil))
      (when (and (framep cf) (frame-live-p cf) (not egfx-browser--force-egaf-shell))
        (let ((pos (ignore-errors (frame-position cf))))
          (setq mx (and (consp pos) (float (car pos)))
                my (and (consp pos) (float (cdr pos)))
                mw (float (max 0 (frame-pixel-width cf)))
                mh (float (max 0 (frame-pixel-height cf))))))
      (if (and (eq system-type 'windows-nt)
               (framep parent) (frame-live-p parent)
               mx my (> mw 16.0) (> mh 16.0))
          ;; On Windows owned WS_POPUP + DirectComposition scrims, keep the modal
          ;; hole pixels strictly transparent (alpha 0) by partitioning the veil
          ;; and clipped shadows into 4 non-overlapping strips around the card.
          (let* ((pw (float (max 1 (frame-pixel-width parent))))
                 (ph (float (max 1 (frame-pixel-height parent))))
                 (strips (cl-remove-if-not
                          (lambda (r) (and (> (nth 2 r) 0.5) (> (nth 3 r) 0.5)))
                          (list (list 0.0 0.0 pw my)
                                (list 0.0 (+ my mh) pw (- ph (+ my mh)))
                                (list 0.0 my mx mh)
                                (list (+ mx mw) my (- pw (+ mx mw)) mh))))
                 (bid 10)
                 (sid 20))
            (setq ops (list '(:clear) '(:bg "#00000000")))
            (dolist (s strips)
              (let ((sx (nth 0 s)) (sy (nth 1 s))
                    (sw (nth 2 s)) (sh (nth 3 s)))
                (setq ops
                      (append
                       ops
                       (list
                        (list :box bid :z 0 :order bid
                              :x sx :y sy :w sw :h sh :fill scrim-col)
                        (list :shadow sid :z 1 :order sid
                              :x mx :y (+ my 10.0) :w mw :h mh
                              :radius rad :blur 28.0 :spread 2.0
                              :color sh1-col :clip s)
                        (list :shadow (1+ sid) :z 1 :order (1+ sid)
                              :x mx :y (+ my 2.0) :w mw :h mh
                              :radius rad :blur 8.0 :spread 0.0
                              :color sh2-col :clip s))))
                (setq bid (1+ bid)
                      sid (+ sid 2)))))
        (setq ops (list '(:clear) (list :bg scrim-col)))
        (when (and mx my (> mw 16.0) (> mh 16.0))
          (setq ops
                (append ops
                        (list
                         ;; Deep soft ambient elevation shadow radiating behind modal card
                         (list :shadow 2 :z 1 :order 1
                               :x mx :y (+ my 10.0) :w mw :h mh
                               :radius rad :blur 28.0 :spread 2.0
                               :color sh1-col)
                         ;; Tight contact rim shadow grounding card against scrim
                         (list :shadow 3 :z 1 :order 2
                               :x mx :y (+ my 2.0) :w mw :h mh
                               :radius rad :blur 8.0 :spread 0.0
                               :color sh2-col))))))
      (ignore-errors (egfx-scene-apply cv ops)))))

(defun egfx-browser--modal-scrim-ensure ()
  "Ensure the reusable GPU modal backdrop scrim canvas exists and return it.
Enforces a strict singleton by killing any lingering scrim helper buffer
(and therefore any orphan GPU surfaces attached to it via
`egfx--hook-kill-buffer') before allocating a replacement canvas."
  (if (egfx-live-p egfx-browser--modal-scrim-canvas)
      egfx-browser--modal-scrim-canvas
    (egfx-browser--modal-scrim-teardown)
    (let ((sbuf (get-buffer-create egfx-browser--modal-scrim-buffer-name)))
      (with-current-buffer sbuf
        (setq-local mode-line-format nil
                    header-line-format nil
                    cursor-type nil))
      (setq egfx-browser--modal-scrim-buffer sbuf
            egfx-browser--modal-scrim-canvas
            (egfx-canvas
             :in (if egfx-browser--force-egaf-shell
                     'detached
                   (list :buffer sbuf :rect-fn #'egfx-browser--modal-scrim-rect))
             :backend (when egfx-browser--force-egaf-shell 'mock)
             :transparent t
             :background "#00000000"
             :z-index egfx-browser--modal-scrim-z-index
             :occlusion 'mask
             :width 1200 :height 800
             :on-pointer-down (lambda (_e) (egfx-browser--modal-scrim-dismiss))
             :on-click #'ignore
             :on-resize (lambda (cv _w _h) (egfx-browser--modal-scrim-paint cv)))))))

(defun egfx-browser--modal-enforce-closed-frames ()
  "Ensure any pooled modal child frame whose open flag is nil stays invisible.
Guards against Win32 Emacs `w32_msg_pump' queued `WM_WINDOWPOSCHANGED'
messages re-marking a just-closed sibling child frame visible when another
modal child frame calls `make-frame-visible' in the same synchronous turn."
  (dolist (pair (list (cons egfx-browser--omni-open-p egfx-browser--omni-frame)
                      (cons egfx-browser--info-egaf-open-p egfx-browser--info-egaf-frame)
                      (cons egfx-browser--cmd-egaf-open-p egfx-browser--cmd-egaf-frame)))
    (let ((open-p (car pair))
          (fr (cdr pair)))
      (when (and (not open-p)
                 (framep fr)
                 (frame-live-p fr)
                 (frame-visible-p fr))
        (make-frame-invisible fr t)))))

(defun egfx-browser--modal-scrim-sync ()
  "Show, repaint, or hide the translucent GPU modal backdrop scrim."
  (egfx-browser--modal-enforce-closed-frames)
  (let ((tgt (egfx-browser--modal-scrim-active-target)))
    (if (and tgt (egfx-browser--modal-scrim-supported-p (plist-get tgt :parent)))
        (let ((cv (egfx-browser--modal-scrim-ensure)))
          (egfx-browser--modal-scrim-paint cv tgt)
          (when (and (not egfx-browser--force-egaf-shell)
                     (fboundp 'egfx-refresh))
            (egfx-refresh)))
      (when (egfx-live-p egfx-browser--modal-scrim-canvas)
        ;; On real GUI frames, hide the scrim HWND directly via `egfx-refresh'
        ;; without submitting an intermediate empty scene while still visible
        ;; (prevents any 1-frame cutout-hole flash on Windows DirectComposition).
        (if egfx-browser--force-egaf-shell
            (ignore-errors
              (egfx-scene-apply egfx-browser--modal-scrim-canvas '((:clear))))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))))))

(defun egfx-browser--modal-scrim-teardown ()
  "Close the reusable modal backdrop scrim canvas and helper buffer."
  (when (egfx-live-p egfx-browser--modal-scrim-canvas)
    (ignore-errors (egfx-close egfx-browser--modal-scrim-canvas)))
  (setq egfx-browser--modal-scrim-canvas nil)
  (when (buffer-live-p egfx-browser--modal-scrim-buffer)
    (ignore-errors (kill-buffer egfx-browser--modal-scrim-buffer)))
  (when-let* ((orphan (get-buffer egfx-browser--modal-scrim-buffer-name)))
    (when (buffer-live-p orphan)
      (ignore-errors (kill-buffer orphan))))
  (setq egfx-browser--modal-scrim-buffer nil))

;; ---------------------------------------------------------------------------
;; Built-in Dual-WebView Split View
;; ---------------------------------------------------------------------------

(defun egfx-browser--shell-ensure-split-mounted ()
  "Mount Split-View secondary buffer's native WebView inside the active window."
  (when-let* ((win (egfx-browser--primary-browser-window))
              (pri (window-buffer win))
              (sec (egfx-browser--split-live-secondary pri)))
    (unless (egfx-browser--canvas-of sec)
      (egfx-browser--mount-in-window sec win))))

(defun egfx-browser--split-on-buffer-closed (buf)
  "Cleanly exit or promote Split View when BUF closes."
  (when (and egfx-browser--drag-tab-state
             (eq buf (plist-get egfx-browser--drag-tab-state :buf)))
    (setq egfx-browser--drag-tab-state nil))
  (cond
   ((eq buf egfx-browser--split-secondary-buffer)
    (setq egfx-browser--split-secondary-buffer nil
          egfx-browser--split-focused-pane 'primary))
   ((and (buffer-live-p egfx-browser--split-secondary-buffer)
         (let ((win (egfx-browser--primary-browser-window)))
           (and (window-live-p win) (eq (window-buffer win) buf))))
    (let ((sec egfx-browser--split-secondary-buffer))
      (setq egfx-browser--split-secondary-buffer nil
            egfx-browser--split-focused-pane 'primary)
      (dolist (w (get-buffer-window-list buf nil t))
        (when (window-live-p w)
          (set-window-buffer w sec)))))))

(defun egfx-browser-split-view (&optional secondary)
  "Display SECONDARY (tab buffer or URL) side-by-side in Split View."
  (interactive
   (let* ((cur (egfx-browser--active-browser-buffer))
          (others (delq cur (copy-sequence (egfx-browser--ordered-tabs t)))))
     (if others
        (let* ((pairs (mapcar (lambda (b)
                                 (let ((st (egfx-browser--tabs-buffer-snapshot b)))
                                   (cons (format "%s  (%s)"
                                                 (egfx-browser--tab-display-title st)
                                                 (plist-get st :url))
                                         b)))
                               others))
                (pick (completing-read "Split View right tab (or type URL): "
                                       (mapcar #'car pairs) nil nil)))
           (list (or (cdr (assoc pick pairs)) pick)))
       (list (read-string "Open URL in right Split View pane: "
                          nil nil egfx-browser-home-url)))))
  (let* ((pri (or (egfx-browser--active-browser-buffer)
                  (egfx-browser--open-with-options egfx-browser-home-url)))
         (sec-buf
          (cond
           ((and (bufferp secondary) (buffer-live-p secondary)) secondary)
           ((and (stringp secondary) (not (string-empty-p (string-trim secondary))))
            (egfx-browser--open-with-options secondary :background t
                                             :parent-buffer pri))
           (t
            (or (cl-find-if (lambda (b) (not (eq b pri)))
                            (egfx-browser--ordered-tabs))
                (egfx-browser--open-with-options egfx-browser-home-url
                                                 :background t))))))
    (when (eq sec-buf pri)
      (user-error "Cannot pair a tab with itself in Split View"))
    (egfx-with-sync-inhibited
      (with-current-buffer sec-buf
        (when egfx-browser--archived-earlier
          (setq egfx-browser--archived-earlier nil)))
      (setq egfx-browser--split-secondary-buffer sec-buf
            egfx-browser--split-focused-pane 'primary)
      (egfx-browser--shell-ensure-split-mounted)
      (egfx-browser--shell-sync t))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Split View active: %s | %s" (buffer-name pri) (buffer-name sec-buf)))
    sec-buf))

(defun egfx-browser-split-close ()
  "Exit Dual-WebView Split View, keeping both tabs open in the tab list."
  (interactive)
  (when egfx-browser--split-secondary-buffer
    (egfx-with-sync-inhibited
      (setq egfx-browser--split-secondary-buffer nil
            egfx-browser--split-focused-pane 'primary)
      (egfx-browser--shell-sync t))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Closed Split View"))
    t))

(defun egfx-browser-split-swap ()
  "Swap left and right WebView panes in Split View."
  (interactive)
  (let* ((win (egfx-browser--primary-browser-window))
         (pri (and (window-live-p win) (window-buffer win)))
         (sec (and pri (egfx-browser--split-live-secondary pri))))
    (unless (and (buffer-live-p pri) (buffer-live-p sec))
      (user-error "Split View is not currently active"))
    (egfx-with-sync-inhibited
      (setq egfx-browser--split-secondary-buffer pri)
      (set-window-buffer win sec)
      (with-current-buffer sec
        (setq egfx-browser--host-window win))
      (egfx-browser--shell-sync t))
    sec))

(defun egfx-browser-split-toggle ()
  "Toggle built-in Dual-WebView Split View inside the active browser window."
  (interactive)
  (let* ((pri (egfx-browser--active-browser-buffer))
         (sec (and pri (egfx-browser--split-live-secondary pri))))
    (if sec
        (progn (egfx-browser-split-close) nil)
      (egfx-browser-split-view))))

;; ---------------------------------------------------------------------------
;; Unified In-Card 6-Section EGAF Browser Hub (`v` / `s-k` / `B` / `H` / `D`)
;; Single EGAF Modal for All · Tabs · Bookmarks · History · Downloads · Memory
;; ---------------------------------------------------------------------------

(defconst egfx-browser--hub-egaf-sections
  '((all . "All")
    (tabs . "Tabs")
    (bookmarks . "Bookmarks")
    (history . "History")
    (downloads . "Downloads")
    (memory . "Memory"))
  "Ordered `(SECTION . LABEL)' tabs in the unified EGAF Browser Hub.")

(defvar egfx-browser--omni-bm-snapshot nil
  "Per-open-session cached `(FOLDER-COUNTS . BOOKMARKS)' snapshot, or nil.")

(defvar egfx-browser--omni-hist-snapshot nil
  "Per-open-session cached empty-query history list snapshot, or nil.")

(defvar egfx-browser--omni-cands-memo nil
  "Per-session hash-table mapping `(REV SCOPE Q ACTIVE TABS)' to candidates.")

(defun egfx-browser--omni-invalidate-caches ()
  "Clear per-session Browser Hub store snapshots and candidate memoization."
  (setq egfx-browser--omni-bm-snapshot nil
        egfx-browser--omni-hist-snapshot nil)
  (when (hash-table-p egfx-browser--omni-cands-memo)
    (clrhash egfx-browser--omni-cands-memo)))

(defun egfx-browser--omni-bookmarks-data ()
  "Return `(FOLDER-COUNTS-ALIST . BOOKMARKS)' from a single SQLite read."
  (if (and egfx-browser--omni-open-p egfx-browser--omni-bm-snapshot)
      egfx-browser--omni-bm-snapshot
    (let ((bms (egfx-browser--store-bookmark-list nil))
          (counts (make-hash-table :test #'equal))
          (folders nil))
      (dolist (b bms)
        (let* ((fld (egfx-browser--store-normalize-folder (plist-get b :folder)))
               (segs (and (not (string-empty-p fld)) (split-string fld "/" t)))
               (acc nil))
          (dolist (seg segs)
            (setq acc (if acc (concat acc "/" seg) seg))
            (let ((prev (gethash acc counts)))
              (unless prev
                (push acc folders))
              (puthash acc (1+ (or prev 0)) counts)))))
      (let* ((sorted-flds (sort folders #'string<))
             (fld-alist (mapcar (lambda (f) (cons f (gethash f counts 0)))
                                sorted-flds))
             (snap (cons fld-alist bms)))
        (when egfx-browser--omni-open-p
          (setq egfx-browser--omni-bm-snapshot snap))
        snap))))

(defun egfx-browser--omni-collect-candidates (query scope)
  "Collect fuzzy-ranked Browser Hub items for QUERY and SCOPE.
SCOPE is `all', `tabs', `bookmarks', `history', `downloads', or `memory'."
  (let* ((q (string-trim (or query "")))
         (rev (and egfx-browser--omni-open-p
                   (egaf-live-p egfx-browser--omni-app)
                   (egaf-untracked (egaf-get egfx-browser--omni-app :rev 0))))
         (active (egfx-browser--active-browser-buffer))
         (tabs (and (memq scope '(all tabs)) (egfx-browser--ordered-tabs t)))
         (memo-key (and egfx-browser--omni-open-p
                        (list rev scope q active tabs)))
         (memo-hit (if (and memo-key (hash-table-p egfx-browser--omni-cands-memo))
                       (gethash memo-key egfx-browser--omni-cands-memo 'egfx--miss)
                     'egfx--miss)))
    (if (not (eq memo-hit 'egfx--miss))
        memo-hit
      (let ((items nil)
            (seen-urls (make-hash-table :test #'equal))
            (cap (if (eq scope 'all) 150 500)))
        ;; 1. Open active tabs + `Earlier' auto-archived tabs
        (when (memq scope '(all tabs))
          (dolist (b tabs)
            (let* ((st (egfx-browser--tabs-buffer-snapshot b))
                   (tid (plist-get st :tab-id))
                   (ttl (egfx-browser--tab-display-title st))
                   (url (or (plist-get st :url) ""))
                   (gid (or (plist-get st :group-id) ""))
                   (grp (and (not (string-empty-p gid)) (egfx-browser--group-get gid)))
                   (earlier-p (plist-get st :archived-earlier))
                   (hay (concat ttl " " url " " (or (plist-get grp :title) "")))
                   (sc (egfx-browser--popover-fuzzy-score q hay)))
              (when sc
                (puthash url t seen-urls)
                (push (list :kind (if earlier-p 'earlier 'tab)
                            :score (+ sc (if earlier-p 10 40) (if (eq b active) 8 0))
                            :buffer b
                            :private (plist-get st :private)
                            :tab-id tid
                            :title ttl
                            :subtitle (or (egfx-browser--short-host url) url)
                            :url url
                            :badge (cond
                                    (earlier-p "Earlier")
                                    ((plist-get st :pinned) "Pinned")
                                    (grp (plist-get grp :title))
                                    ((plist-get st :suspended) "0 MB")
                                    (t "Open"))
                            :badge-color (and grp (plist-get grp :color))
                            :thumb (unless (plist-get st :private)
                                     (egfx-browser--shell-existing-thumb tid)))
                      items))))
          ;; 1b. Synced Peer Device Open Tabs (`Other Devices' via E2EE Sync)
          (when (fboundp 'egfx-browser--sync-peer-tabs-fast)
            (dolist (pt (ignore-errors (egfx-browser--sync-peer-tabs-fast)))
              (let* ((u (or (plist-get pt :url) ""))
                     (ttl (or (plist-get pt :title) u))
                     (dname (or (plist-get pt :device-name) "Device"))
                     (hay (concat ttl " " u " " dname))
                     (sc (egfx-browser--popover-fuzzy-score q hay)))
                (when (and sc (not (gethash u seen-urls)))
                  (puthash u t seen-urls)
                  (push (list :kind 'peer-tab
                              :score (+ sc 22)
                              :title ttl
                              :subtitle (format "%s · %s" dname (or (egfx-browser--short-host u) u))
                              :url u
                              :badge (format "Device · %s" dname))
                        items))))))
        ;; 2. Hierarchical Bookmark Folders & Individual Bookmarks (single SQLite pass!)
        (when (memq scope '(all bookmarks))
          (pcase-let ((`(,fld-alist . ,bms) (egfx-browser--omni-bookmarks-data)))
            (dolist (pair fld-alist)
              (let* ((fld (car pair))
                     (cnt (cdr pair))
                     (sc (egfx-browser--popover-fuzzy-score q fld)))
                (when sc
                  (push (list :kind 'folder
                              :score (+ sc 25)
                              :folder fld
                              :title (format "Folder · %s" fld)
                              :subtitle (format "%d %s · RET to open as group"
                                                cnt (if (= cnt 1) "bookmark" "bookmarks"))
                              :url ""
                              :badge "Folder")
                        items))))
            (dolist (bm bms)
              (let* ((u (or (plist-get bm :url) ""))
                     (ttl (or (plist-get bm :title) u))
                     (fld (or (plist-get bm :folder) ""))
                     (hay (concat ttl " " u " " fld " " (or (plist-get bm :tags) "")))
                     (sc (egfx-browser--popover-fuzzy-score q hay)))
                (when (and sc (not (and (eq scope 'all) (gethash u seen-urls))))
                  (puthash u t seen-urls)
                  (push (list :kind 'bookmark
                              :score (+ sc 18)
                              :title (if (string-empty-p ttl) u ttl)
                              :subtitle (if (string-empty-p fld)
                                            (or (egfx-browser--short-host u) u)
                                          (format "%s · %s" fld (or (egfx-browser--short-host u) u)))
                              :folder fld
                              :url u
                              :badge "Bookmark")
                        items))))))
        ;; 3. Browsing History
        (when (memq scope '(all history))
          (let ((hist-rows
                 (if (and (string-empty-p q) egfx-browser--omni-open-p)
                     (or egfx-browser--omni-hist-snapshot
                         (setq egfx-browser--omni-hist-snapshot
                               (egfx-browser--store-history-list nil 300)))
                   (egfx-browser--store-history-list
                    (unless (string-empty-p q) q)
                    (if (eq scope 'history) 300 60)))))
            (dolist (h hist-rows)
              (let* ((u (or (plist-get h :url) ""))
                     (ttl (or (plist-get h :title) u))
                     (host (or (egfx-browser--short-host u) u))
                     (age (if (fboundp 'egfx-browser--omnibar-relative-time)
                              (egfx-browser--omnibar-relative-time (plist-get h :last-visited))
                            ""))
                     (sub (if (and (stringp age) (not (string-empty-p age)))
                              (format "%s · %s" host age)
                            host))
                     (sc (if (string-empty-p q)
                             10
                           (egfx-browser--popover-fuzzy-score q (concat ttl " " u)))))
                (when (and sc (not (and (eq scope 'all) (gethash u seen-urls))))
                  (puthash u t seen-urls)
                  (push (list :kind 'history
                              :score sc
                              :title (if (string-empty-p ttl) u ttl)
                              :subtitle sub
                              :url u
                              :badge "History")
                        items))))))
        ;; 4. Downloads (preserve newest-first order when pushing onto `items')
        (when (or (eq scope 'downloads)
                  (and (eq scope 'all) (not (string-empty-p q))))
          (dolist (dl (nreverse (and (fboundp 'egfx-browser-download-list)
                                     (ignore-errors (egfx-browser-download-list)))))
            (let* ((fname (or (plist-get dl :filename)
                              (and (stringp (plist-get dl :path))
                                   (file-name-nondirectory (plist-get dl :path)))
                              (plist-get dl :url)
                              "Download"))
                   (u (or (plist-get dl :url) ""))
                   (dpath (or (and (fboundp 'egfx-browser--downloads-tramp-or-local-path)
                                   (egfx-browser--downloads-tramp-or-local-path dl))
                              (plist-get dl :path)
                              ""))
                   (state (or (plist-get dl :state) 'started))
                   (prog (if (fboundp 'egfx-browser--downloads-progress-text)
                             (egfx-browser--downloads-progress-text dl)
                           (symbol-name state)))
                   (hay (concat fname " " u " " dpath " " (symbol-name state)))
                   (sc (egfx-browser--popover-fuzzy-score q hay)))
              (when sc
                (push (list :kind 'download
                            :score (+ sc (if (and (fboundp 'egfx-browser--download-in-progress-p)
                                                  (egfx-browser--download-in-progress-p dl))
                                             30
                                           12))
                            :download dl
                            :download-id (plist-get dl :id)
                            :path dpath
                            :title fname
                            :subtitle (if (string-empty-p dpath) u (abbreviate-file-name dpath))
                            :url u
                            :badge (or prog (capitalize (symbol-name state))))
                      items)))))
        ;; 5. FTS5 Full-Text Page Memory
        (when (memq scope '(all memory))
          (when (and (>= (string-bytes q) 3)
                     (fboundp 'egfx-browser--client-memory-search-fast))
            (dolist (m (ignore-errors (egfx-browser--client-memory-search-fast q 30)))
              (let ((u (or (alist-get 'url m) "")))
                (when (and (not (string-empty-p u))
                           (not (and (eq scope 'all) (gethash u seen-urls))))
                  (puthash u t seen-urls)
                  (let ((ttl (or (alist-get 'title m) u))
                        (snip (replace-regexp-in-string
                               "[ \t\r\n]+" " "
                               (string-trim (or (alist-get 'snippet m) "")))))
                    (push (list :kind 'memory
                                :score 65
                                :title ttl
                                :subtitle (or (egfx-browser--short-host u) u)
                                :snippet snip
                                :url u
                                :badge "Memory")
                          items)))))))
        (let* ((sorted (sort items (lambda (a b) (> (plist-get a :score) (plist-get b :score)))))
               (res (if (> (length sorted) cap)
                        (cl-subseq sorted 0 cap)
                      sorted)))
          (when memo-key
            (unless (hash-table-p egfx-browser--omni-cands-memo)
              (setq egfx-browser--omni-cands-memo (make-hash-table :test #'equal)))
            (when (> (hash-table-count egfx-browser--omni-cands-memo) 32)
              (clrhash egfx-browser--omni-cands-memo))
            (puthash memo-key res egfx-browser--omni-cands-memo))
          res)))))

(defun egfx-browser--omni-selected-item ()
  "Return currently selected item plist in the live EGAF Browser Hub, or nil."
  (when (egaf-live-p egfx-browser--omni-app)
    (let* ((app egfx-browser--omni-app)
           (q (string-trim (or (egaf-untracked (egaf-get app :query "")) "")))
           (sc (or (egaf-untracked (egaf-get app :scope 'all)) 'all))
           (cands (egfx-browser--omni-collect-candidates q sc))
           (idx (or (egaf-untracked (egaf-get app :selected-idx 0)) 0)))
      (and cands (>= idx 0) (nth (min (1- (length cands)) idx) cands)))))

(defun egfx-browser--omni-activate-item (item &optional in-split in-emacs)
  "Execute primary action (or Split View / Reveal when IN-SPLIT) for Hub ITEM.
When IN-EMACS is non-nil on a download item, opens directly in Emacs."
  (when item
    (let* ((kind (plist-get item :kind))
           (buf (plist-get item :buffer))
           (url (plist-get item :url))
           (fld (plist-get item :folder))
           (dpath (plist-get item :path))
           (dl (or (plist-get item :download)
                   (and (eq kind 'download)
                        (list :path dpath :url url :filename (plist-get item :title)
                              :state 'completed))))
           (in-cur (and (egaf-live-p egfx-browser--omni-app)
                        (egaf-untracked
                         (egaf-get egfx-browser--omni-app :in-current-tab)))))
      (if (and (eq kind 'download)
               (not in-split)
               (fboundp 'egfx-browser--download-in-progress-p)
               (egfx-browser--download-in-progress-p dl))
          (egfx-browser--notify "Download is still in progress: %s"
                                (or (plist-get item :title) "download"))
        (egfx-browser--omni-close)
        (egfx-browser--shell-call-in-browser
         (lambda ()
           (cond
            ((eq kind 'download)
             (cond
              (in-split
               (egfx-browser--download-reveal-record dl))
              (in-emacs
               (egfx-browser--download-open-record dl 'emacs))
              ((and (stringp dpath) (not (string-empty-p dpath)))
               (egfx-browser--download-open-record dl))
              ((and (stringp url) (not (string-empty-p url)))
               (if in-cur (egfx-browser-goto url) (egfx-browser-open url)))))
            (in-split
             (cond
              ((and (bufferp buf) (buffer-live-p buf))
               (egfx-browser-split-view buf))
              ((and (stringp url) (not (string-empty-p url)))
               (egfx-browser-split-view url))))
            ((and (memq kind '(tab earlier)) (buffer-live-p buf))
             (egfx-browser--switch-browser-window-to buf))
            ((eq kind 'folder)
             (egfx-browser-bookmark-open-folder-as-group fld))
            ((and (stringp url) (not (string-empty-p url)))
             (if in-cur
                 (egfx-browser-goto url)
               (egfx-browser-open url))))))))))

(defun egfx-browser--omni-copy-item (item)
  "Copy URL or file path of Browser Hub ITEM to the kill ring."
  (when item
    (let ((val (if (eq (plist-get item :kind) 'download)
                   (or (let ((p (plist-get item :path)))
                         (and (stringp p) (not (string-empty-p p)) p))
                       (plist-get item :url))
                 (plist-get item :url))))
      (when (and (stringp val) (not (string-empty-p val)))
        (kill-new val)
        (egfx-browser--notify "Copied: %s" val)))))

(defun egfx-browser--omni-delete-item (item)
  "Close or delete Browser Hub ITEM in place and refresh the Hub list."
  (when item
    (let ((kind (plist-get item :kind))
          (buf (plist-get item :buffer))
          (url (plist-get item :url))
          (dl-id (plist-get item :download-id)))
      (pcase kind
        ((or 'tab 'earlier)
         (when (buffer-live-p buf)
           (egfx-browser--close-buffer buf)))
        ('bookmark
         (when (and (stringp url) (not (string-empty-p url)))
           (egfx-browser--store-bookmark-delete url)))
        ('history
         (when (and (stringp url) (not (string-empty-p url)))
           (egfx-browser--store-history-delete url)))
        ('download
         (when (and dl-id (fboundp 'egfx-browser-download-cancel))
           (ignore-errors (egfx-browser-download-cancel dl-id)))))
      (egfx-browser--omni-invalidate-caches)
      (when (egaf-live-p egfx-browser--omni-app)
        (egaf-update egfx-browser--omni-app :rev #'1+)))))

(defun egfx-browser--omni-expand-full-buffer ()
  "Close the Browser Hub and open the full Emacs manager buffer for its section."
  (let ((sc (and (egaf-live-p egfx-browser--omni-app)
                 (egaf-untracked (egaf-get egfx-browser--omni-app :scope 'all)))))
    (egfx-browser--omni-close)
    (egfx-browser--shell-call-in-browser
     (lambda ()
       (pcase sc
         ('bookmarks (egfx-browser-bookmarks t))
         ('history (egfx-browser-history t))
         ('downloads (egfx-browser-downloads t))
         (_ (egfx-browser-sidebar-toggle t)))))))

(defun egfx-browser--omni-start-memory-daemon (&optional app)
  "Connect or spawn `egfx-meshd' for Page Memory and refresh Browser Hub APP."
  (when (and (boundp 'egfx-browser-server-policy)
             (eq egfx-browser-server-policy 'disabled))
    (setq egfx-browser-server-policy 'on-demand))
  (condition-case err
      (progn
        (when (fboundp 'egfx-browser-server-connect)
          (egfx-browser-server-connect))
        (when (fboundp 'egfx-browser--client-invalidate-memory-caches)
          (egfx-browser--client-invalidate-memory-caches))
        (egfx-browser--omni-invalidate-caches)
        (let ((live-app (or app egfx-browser--omni-app)))
          (when (egaf-live-p live-app)
            (egaf-update live-app :rev #'1+))))
    (error
     (egfx-browser--notify "Failed to start Page Memory daemon: %s"
                           (error-message-string err)))))

(defun egfx-browser--omni-submit-current (&optional in-split)
  "Activate currently selected Browser Hub item (or search query directly)."
  (when (egaf-live-p egfx-browser--omni-app)
    (let* ((app egfx-browser--omni-app)
           (q (string-trim (or (egaf-untracked (egaf-get app :query "")) "")))
           (sc (or (egaf-untracked (egaf-get app :scope 'all)) 'all))
           (in-cur (egaf-untracked (egaf-get app :in-current-tab)))
           (picked (egfx-browser--omni-selected-item))
           (mem-st (and (eq sc 'memory)
                        (fboundp 'egfx-browser--client-memory-status-fast)
                        (egfx-browser--client-memory-status-fast))))
      (cond
       (picked
        (egfx-browser--omni-activate-item picked in-split))
       ((and (eq sc 'memory)
             (memq (plist-get mem-st :state) '(offline disabled)))
        (egfx-browser--omni-start-memory-daemon app))
       ((not (string-empty-p q))
        (egfx-browser--omni-close)
        (egfx-browser--shell-call-in-browser
         (lambda ()
           (cond
            (in-split (egfx-browser-split-view q))
            (in-cur (egfx-browser-goto q))
            (t (egfx-browser-open q))))))))))

(defun egfx-browser--omni-render (app st vw vh)
  "Render unified 6-section two-pane EGAF Browser Hub with direct in-card input."
  (let* ((_rev (egaf-get app :rev 0))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (query (or (egaf-get app :query) ""))
         (scope (or (egaf-get app :scope) 'all))
         (cands (egfx-browser--omni-collect-candidates query scope))
         (n (length cands))
         (raw-idx (or (egaf-get app :selected-idx) 0))
         (sel-idx (cond
                   ((<= n 0) -1)
                   ((< raw-idx 0) -1)
                   (t (min (1- n) raw-idx))))
         (sel-item (and (>= sel-idx 0) (nth sel-idx cands)))
         (surf (egaf-style-get st :surface-chrome))
         (elev (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (in-bg (egaf-style-get st :input-bg))
         (hov-bg (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (accent (egaf-style-get st :accent))
         (danger (egaf-style-get st :danger))
         (cta-bg (egaf-style-get st :cta-bg))
         (cta-hov (egaf-style-get st :cta-hover))
         (cta-fg (egaf-style-get st :cta-text))
         (edit-url-p (egaf-get app :edit-url))
         (ph (cond
              (edit-url-p "Enter URL or search query…")
              ((eq scope 'tabs) "Filter open tabs, groups, or Earlier…")
              ((eq scope 'bookmarks) "Filter bookmarks and folders…")
              ((eq scope 'history) "Filter browsing history…")
              ((eq scope 'downloads) "Filter downloads…")
              ((eq scope 'memory) "Search full-text page memory (3+ chars)…")
              (t "Search tabs, bookmarks, history, downloads, or memory…"))))
    (egaf-vstack :width 'fill :height 'fill :bg surf
                 :border (list 1.0 (or (egaf-style-get st :border-modal) bdr)) :radius 6.0
                 :override-keymap (egfx-browser--omni-keymap app)
      ;; Row 1: Unified Section Tabs + Contextual Action
      (egaf-hstack :width 'fill :height 40.0 :padding '(0 12) :gap 4.0 :align 'center
                   :border-bottom (list 1.0 bdr-sub)
        (mapcar
         (lambda (pair)
           (let* ((sc-sym (car pair))
                  (sc-lbl (cdr pair))
                  (is-cur (eq scope sc-sym))
                  (sc-id (intern (format "hub-sec-%s" sc-sym))))
             (egaf-box :key sc-id :id sc-id
                       :height 26.0 :padding '(0 10) :radius 6.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg (if is-cur elev 'transparent)
                       :border (when is-cur (list 1.0 bdr-sub))
                       :hover (unless is-cur (list :bg hov-bg))
                       :on-click (lambda (_e)
                                   (unless is-cur
                                     (egaf-batch
                                       (ignore-errors (egaf-scroll-to app 'omni-list-scroll 0.0))
                                       (egaf-set app :edit-url nil)
                                       (egaf-set app :scope sc-sym)
                                       (egaf-set app :selected-idx 0))))
               (egaf-text sc-lbl :size (- base-px 1.0)
                          :weight (if is-cur 'semibold 'normal)
                          :color (if is-cur fg fg-sec) :ellipsis nil))))
         egfx-browser--hub-egaf-sections)
        (egaf-spacer)
        (when (memq scope '(bookmarks history downloads))
          (egaf-box :id 'hub-btn-expand :height 24.0 :padding '(0 9) :radius 6.0
                    :align 'center :justify 'center :cursor 'pointer
                    :bg surf2 :hover (list :bg hov-bg)
                    :on-click (lambda (_e)
                                (egfx-browser--omni-expand-full-buffer))
            (egaf-text "Full Buffer ↗" :size (- base-px 2.0) :weight 'semibold :color fg-sec)))
        (when (eq scope 'downloads)
          (egaf-box :id 'hub-btn-dl-clear :height 24.0 :padding '(0 9) :radius 6.0
                    :align 'center :justify 'center :cursor 'pointer
                    :bg surf2 :hover (list :bg hov-bg)
                    :on-click (lambda (_e)
                                (when (fboundp 'egfx-browser-download-clear)
                                  (egfx-browser-download-clear)
                                  (egaf-update app :rev #'1+)))
            (egaf-text "Clear Finished" :size (- base-px 2.0) :color fg-mut))))
      ;; Row 2: Full-width in-card direct-typing search bar
      (egaf-hstack :width 'fill :height 46.0 :padding '(0 12) :gap 8.0 :align 'center
                   :border-bottom (list 1.0 bdr-sub)
        (egaf-ui-search-bar
         :bind :query :id 'omni-search :input-id 'omni-search-input
         :placeholder ph
         :flex 1.0
         :on-change (lambda (_txt)
                      (egaf-batch
                        (ignore-errors (egaf-scroll-to app 'omni-list-scroll 0.0))
                        (egaf-set app :selected-idx
                                  (if (egaf-untracked (egaf-get app :edit-url)) -1 0))))
         :on-submit (lambda (_txt)
                      (egfx-browser--omni-submit-current nil))))
      ;; Row 3: Two-pane body: Left virtualized candidate list + Right live preview & actions
      (egaf-hstack :width 'fill :flex 1.0 :overflow 'hidden
        (egaf-scroll :scroll-id 'omni-list-scroll :flex 1.0 :height 'fill :padding 8.0
                     :virtual-items cands
                     :item-height 44.0
                     :overscan 4
                     :empty-node
                     (if (eq scope 'memory)
                         (let* ((mst (and (fboundp 'egfx-browser--client-memory-status-fast)
                                          (egfx-browser--client-memory-status-fast)))
                                (state (or (plist-get mst :state) 'offline))
                                (docs (or (plist-get mst :doc-count) 0))
                                (sdir (plist-get mst :store-dir))
                                (smatch (plist-get mst :store-matches-profile))
                                (mismatch-note
                                 (when (and (stringp sdir)
                                            (not (string-empty-p sdir))
                                            (not smatch))
                                   (list
                                    (egaf-text
                                     (format "Note: daemon store differs from active profile (%s)"
                                             (if (fboundp 'egfx-browser--active-profile-name)
                                                 (egfx-browser--active-profile-name)
                                               "custom"))
                                     :size (- base-px 2.0) :color fg-mut))))
                                (qbytes (string-bytes (string-trim query))))
                           (egaf-vstack :width 'fill :height 270.0 :align 'center :justify 'center :gap 8.0
                             (pcase state
                               ((or 'offline 'disabled)
                                (list
                                 (egaf-text "Page Memory daemon offline"
                                            :size base-px :weight 'semibold :color fg-sec)
                                 (egaf-text "Press RET or click Start Daemon to connect egfx-meshd"
                                            :size (- base-px 1.5) :color fg-mut)
                                 (egaf-box :id 'omni-btn-memory-start
                                           :height 30.0 :padding '(0 14) :radius 7.0
                                           :align 'center :justify 'center :cursor 'pointer
                                           :bg cta-bg :border (list 1.0 bdr)
                                           :hover (list :bg cta-hov)
                                           :on-click (lambda (_e)
                                                       (egfx-browser--omni-start-memory-daemon app))
                                   (egaf-text "Start Daemon"
                                              :size (- base-px 1.0) :weight 'semibold
                                              :color cta-fg :ellipsis nil))))
                               ('unsupported
                                (list
                                 (egaf-text "Page Memory requires the native egfx-meshd kernel"
                                            :size base-px :weight 'semibold :color fg-sec)
                                 (egaf-text "Run M-x egfx-install-native RET egfx-mesh to enable full-text indexing"
                                            :size (- base-px 1.5) :color fg-mut)))
                               (_
                                (append
                                 (cond
                                  ((<= docs 0)
                                   (list
                                    (egaf-text "0 pages indexed yet"
                                               :size base-px :weight 'semibold :color fg-sec)
                                    (egaf-text "Browse http(s) pages for 3.5s or run M + (egfx-browser-memory-index-page)"
                                               :size (- base-px 1.5) :color fg-mut)))
                                  ((< qbytes 3)
                                   (list
                                    (egaf-text (format "Type 3+ characters to search full-text page memory (%d indexed)"
                                                       docs)
                                               :size base-px :weight 'semibold :color fg-sec)
                                    (egaf-text "Trigram FTS5 matches any 3+ ASCII letters or 1+ CJK character"
                                               :size (- base-px 1.5) :color fg-mut)))
                                  (t
                                   (list
                                    (egaf-text "No indexed pages matched your query"
                                               :size base-px :weight 'semibold :color fg-sec)
                                    (egaf-text "Press RET to search the web or open your query directly"
                                               :size (- base-px 1.5) :color fg-mut))))
                                 mismatch-note)))))
                       (egaf-vstack :width 'fill :height 270.0 :align 'center :justify 'center :gap 6.0
                         (egaf-text "No matching items" :size base-px :weight 'semibold :color fg-sec)
                         (egaf-text "Press RET to search or open your query directly"
                                    :size (- base-px 1.5) :color fg-mut)))
                     :render-item
                     (lambda (it i)
                       (let* ((is-sel (= i sel-idx))
                              (row-id (intern (format "omni-row-%d" i)))
                              (bcol (or (plist-get it :badge-color) accent))
                              (iurl (or (plist-get it :url) ""))
                              (ikind (plist-get it :kind)))
                         (egaf-box :key row-id :width 'fill :height 44.0 :padding '(1 0)
                           (egaf-hstack
                            :id row-id
                            :width 'fill :height 42.0 :padding '(0 10) :gap 9.0 :radius 7.0
                            :align 'center :cursor 'pointer
                            :bg (if is-sel elev 'transparent)
                            :border (when is-sel (list 1.0 bdr-sub))
                            :hover (unless is-sel (list :bg hov-bg))
                            :on-pointer-enter (lambda (_e)
                                                (unless (= i sel-idx)
                                                  (egaf-set app :selected-idx i)))
                            :on-click (lambda (_e) (egfx-browser--omni-activate-item it))
                            (if (memq ikind '(folder download))
                                (egfx-browser--vec-doc accent 16.0)
                              (egfx-browser--shell-favicon iurl st (plist-get it :private)
                                                           (plist-get it :buffer) 16.0))
                            (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                              (egaf-text (or (plist-get it :title) "") :size (- base-px 0.5)
                                         :weight (if is-sel 'semibold 'normal)
                                         :color fg :ellipsis t)
                              (egaf-text (or (plist-get it :snippet) (plist-get it :subtitle) "")
                                         :size (- base-px 2.0) :color fg-mut :ellipsis t))
                            (egaf-hstack :height 20.0 :padding '(0 7) :gap 4.0 :radius 5.0
                                         :align 'center :justify 'center :flex-shrink 0.0
                                         :bg (if (plist-get it :badge-color)
                                                 (egaf-color-alpha bcol 0.14)
                                               surf2)
                              (when (plist-get it :badge-color)
                                (egaf-box :width 5.5 :height 5.5 :radius 99.0 :bg bcol :flex-shrink 0.0))
                              (egaf-text (or (plist-get it :badge) "")
                                         :size (- base-px 2.5) :weight 'semibold :color fg-sec)))))))
        ;; Right live snapshot & quick-actions preview pane (collapsed below 500 dp)
        (when (>= (float (or vw 780.0)) 500.0)
          (let* ((wide-pane-p (>= (float (or vw 780.0)) 640.0))
                 (pane-w (if wide-pane-p 268.0 204.0))
                 (img-w (- pane-w 24.0)))
            (egaf-vstack :width pane-w :height 'fill :padding 12.0 :gap 10.0
                         :bg in-bg :border-left (list 1.0 bdr-sub) :flex-shrink 0.0
              (if (null sel-item)
                  (egaf-spacer)
                (let ((thumb (plist-get sel-item :thumb))
                      (preview-h (max 72.0 (min 140.0 (- (float (or vh 496.0)) 280.0))))
                      (ttl (or (plist-get sel-item :title) ""))
                      (sub (or (plist-get sel-item :subtitle) ""))
                      (iurl (or (plist-get sel-item :url) ""))
                      (ikind (plist-get sel-item :kind))
                      (snip (plist-get sel-item :snippet)))
                  (list
                   (if (and (stringp thumb) (file-readable-p thumb))
                       (egaf-box :width 'fill :height preview-h :radius 6.0 :overflow 'hidden
                                 :bg surf2 :border (list 1.0 bdr-sub)
                         (egaf-image thumb :width img-w :height preview-h :radius 6.0))
                     (egaf-vstack :width 'fill :height preview-h :radius 6.0
                                  :align 'center :justify 'center :gap 8.0
                                  :bg surf2 :border (list 1.0 bdr-sub)
                       (if (memq ikind '(folder download))
                           (egfx-browser--vec-doc accent 26.0)
                         (egfx-browser--shell-favicon iurl st (plist-get sel-item :private)
                                                      (plist-get sel-item :buffer) 26.0))
                       (egaf-text (or (plist-get sel-item :badge) "Preview")
                                  :size (- base-px 1.5) :color fg-sec)))
                   (egaf-vstack :width 'fill :gap 4.0
                     (egaf-text ttl :size base-px :weight 'bold :color fg
                                :max-lines 2 :ellipsis t)
                     (egaf-text sub :size (- base-px 2.0) :color fg-mut :ellipsis t)
                     (when (and (stringp snip) (not (string-empty-p snip)))
                       (egaf-box :width 'fill :padding 8.0 :radius 5.0 :bg surf2
                         (egaf-text snip :size (- base-px 2.0) :color fg-sec
                                    :max-lines 3 :ellipsis t))))
                   (egaf-spacer)
                   (egaf-vstack :width 'fill :gap 6.0 :flex-shrink 0.0
                     (egaf-hstack :width 'fill :gap 8.0
                       (egaf-box :id 'omni-btn-open :height 32.0 :flex 1.0 :radius 7.0
                                 :align 'center :justify 'center :cursor 'pointer
                                 :bg cta-bg :border (list 1.0 bdr)
                                 :hover (list :bg cta-hov)
                                 :on-click (lambda (_e)
                                             (egfx-browser--omni-activate-item sel-item))
                         (egaf-text (if (eq ikind 'folder) "Open Group" "Open")
                                    :size (- base-px 1.0) :weight 'semibold
                                    :color cta-fg :ellipsis nil))
                       (unless (eq ikind 'folder)
                         (egaf-box :id (if (eq ikind 'download) 'omni-btn-reveal 'omni-btn-split)
                                   :height 32.0 :flex 1.0 :radius 7.0
                                   :align 'center :justify 'center :cursor 'pointer
                                   :bg surf2 :border (list 1.0 bdr-sub)
                                   :hover (list :bg hov-bg)
                                   :on-click (lambda (_e)
                                               (egfx-browser--omni-activate-item sel-item t))
                           (egaf-text (if (eq ikind 'download)
                                          (if (fboundp 'egfx-browser--download-reveal-label)
                                              (egfx-browser--download-reveal-label
                                               (plist-get sel-item :download))
                                            "Show in Folder")
                                        "Split View")
                                      :size (- base-px 1.0) :weight 'semibold
                                      :color fg-sec :ellipsis t))))
                     (unless (eq ikind 'folder)
                       (egaf-hstack :width 'fill :gap 8.0
                         (egaf-box :id 'omni-btn-copy :height 26.0 :flex 1.0 :radius 6.0
                                   :align 'center :justify 'center :cursor 'pointer
                                   :bg surf2 :hover (list :bg hov-bg)
                                   :on-click (lambda (_e)
                                               (egfx-browser--omni-copy-item sel-item))
                           (egaf-text "Copy (M-w)" :size (- base-px 2.0) :color fg-sec))
                         (when (memq ikind '(tab earlier bookmark history download))
                           (egaf-box :id 'omni-btn-delete :height 26.0 :flex 1.0 :radius 6.0
                                     :align 'center :justify 'center :cursor 'pointer
                                     :bg surf2 :hover (list :bg (egaf-color-alpha danger 0.18))
                                     :on-click (lambda (_e)
                                                 (egfx-browser--omni-delete-item sel-item))
                             (egaf-text (if (memq ikind '(tab earlier)) "Close (M-d)" "Delete (M-d)")
                                        :size (- base-px 2.0) :color fg-sec)))))))))))))
      ;; Compact bottom quick-actions bar when narrow (< 500 dp, e.g. HiDPI narrow frame)
      (when (and (< (float (or vw 780.0)) 500.0) sel-item)
        (let ((ikind (plist-get sel-item :kind)))
          (egaf-hstack :width 'fill :height 36.0 :padding '(0 10) :gap 6.0
                       :align 'center :bg in-bg :border-top (list 1.0 bdr-sub)
                       :flex-shrink 0.0
            (egaf-box :id 'omni-btn-open :height 26.0 :flex 1.0 :radius 6.0
                      :align 'center :justify 'center :cursor 'pointer
                      :bg cta-bg :border (list 1.0 bdr)
                      :hover (list :bg cta-hov)
                      :on-click (lambda (_e)
                                  (egfx-browser--omni-activate-item sel-item))
              (egaf-text (if (eq ikind 'folder) "Open Group" "Open")
                         :size (- base-px 1.5) :weight 'semibold :color cta-fg))
            (unless (eq ikind 'folder)
              (egaf-box :id (if (eq ikind 'download) 'omni-btn-reveal 'omni-btn-split)
                        :height 26.0 :flex 1.0 :radius 6.0
                        :align 'center :justify 'center :cursor 'pointer
                        :bg surf2 :border (list 1.0 bdr-sub)
                        :hover (list :bg hov-bg)
                        :on-click (lambda (_e)
                                    (egfx-browser--omni-activate-item sel-item t))
                (egaf-text (if (eq ikind 'download)
                               (if (fboundp 'egfx-browser--download-reveal-label)
                                   (egfx-browser--download-reveal-label
                                    (plist-get sel-item :download))
                                 "Show in Folder")
                             "Split View")
                           :size (- base-px 1.5) :weight 'semibold
                           :color fg-sec :ellipsis t)))
            (unless (eq ikind 'folder)
              (egaf-box :id 'omni-btn-copy :height 26.0 :padding '(0 8) :radius 6.0
                        :align 'center :justify 'center :cursor 'pointer
                        :bg surf2 :hover (list :bg hov-bg) :flex-shrink 0.0
                        :on-click (lambda (_e)
                                    (egfx-browser--omni-copy-item sel-item))
                (egaf-text "Copy" :size (- base-px 2.0) :color fg-sec)))
            (when (memq ikind '(tab earlier bookmark history download))
              (egaf-box :id 'omni-btn-delete :height 26.0 :padding '(0 8) :radius 6.0
                        :align 'center :justify 'center :cursor 'pointer
                        :bg surf2 :hover (list :bg (egaf-color-alpha danger 0.18))
                        :flex-shrink 0.0
                        :on-click (lambda (_e)
                                    (egfx-browser--omni-delete-item sel-item))
                (egaf-text (if (memq ikind '(tab earlier)) "Close" "Delete")
                           :size (- base-px 2.0) :color fg-sec))))))
      ;; Row 4: Bottom shortcut hint bar
      (egaf-hstack :width 'fill :height 28.0 :padding '(0 12) :gap 10.0 :align 'center
                   :border-top (list 1.0 bdr-sub)
        (egaf-vstack :flex 1.0 :overflow 'hidden
          (egaf-text (if (or (eq scope 'downloads)
                             (eq (plist-get sel-item :kind) 'download))
                         (format "Type to filter · ↑/↓ PgUp/PgDn · TAB Section · RET Open · C-j %s · M-e Buffer · M-w Copy · ESC Close"
                                 (if (fboundp 'egfx-browser--download-reveal-short-noun)
                                     (egfx-browser--download-reveal-short-noun)
                                   "Folder"))
                       "Type to filter · ↑/↓ PgUp/PgDn · TAB Section · RET Open · C-j Split · M-w Copy · M-d Remove · ESC Close")
                     :size (- base-px 2.5) :color fg-mut :ellipsis t))
        (egaf-text (format "%d %s" n (if (= n 1) "item" "items"))
                   :size (- base-px 2.0) :color fg-sec :flex-shrink 0.0 :ellipsis nil)))))

(defvar egfx-browser--omni-emulation-map nil
  "Top-priority keymap active while the EGAF Browser Hub is open.")

(defvar egfx-browser--omni-emulation-alist nil
  "Emulation alist `(egfx-browser--omni-open-p . MAP)' at top priority.")

(defun egfx-browser--omni-move-selection (delta &optional absolute-p)
  "Move Browser Hub selection by DELTA (or to ABSOLUTE-P index when non-nil)."
  (let ((app egfx-browser--omni-app))
    (when (egaf-live-p app)
      (let* ((q (egaf-untracked (egaf-get app :query "")))
             (sc (egaf-untracked (egaf-get app :scope 'all)))
             (n (length (egfx-browser--omni-collect-candidates q sc)))
             (cur-i (egaf-untracked (egaf-get app :selected-idx 0))))
        (when (> n 0)
          (let ((next-i
                 (cond
                  (absolute-p (max 0 (min (1- n) delta)))
                  ((< cur-i 0) (if (>= delta 0) 0 (1- n)))
                  ((> (abs delta) 1) (max 0 (min (1- n) (+ cur-i delta))))
                  (t (mod (+ cur-i delta) n)))))
            (egaf-set app :selected-idx next-i)
            (ignore-errors
              (egaf-scroll-into-view
               app 'omni-list-scroll next-i 44.0))))))))

(defun egfx-browser--omni-cycle-scope (delta)
  "Cycle Browser Hub section by DELTA."
  (let ((app egfx-browser--omni-app)
        (scopes (mapcar #'car egfx-browser--hub-egaf-sections)))
    (when (egaf-live-p app)
      (let* ((cur-s (egaf-untracked (egaf-get app :scope 'all)))
             (pos (or (cl-position cur-s scopes) 0))
             (next-s (nth (mod (+ pos delta) (length scopes)) scopes)))
        (egaf-batch
          (ignore-errors (egaf-scroll-to app 'omni-list-scroll 0.0))
          (egaf-set app :edit-url nil)
          (egaf-set app :scope next-s)
          (egaf-set app :selected-idx 0))))))

(defun egfx-browser--omni-self-insert ()
  "Insert typed ASCII or OS IME Unicode/CJK character into `omni-search-input'."
  (when (and egfx-browser--omni-open-p
             (egaf-live-p egfx-browser--omni-app)
             (characterp last-command-event)
             (>= last-command-event 32))
    (egaf-focus egfx-browser--omni-app 'omni-search-input)
    (egaf-editable-type egfx-browser--omni-app 'omni-search-input
                        (char-to-string last-command-event))))

(defun egfx-browser--omni-edit-key (key-str)
  "Forward editing key KEY-STR into `omni-search-input' on the live Hub app."
  (when (and egfx-browser--omni-open-p (egaf-live-p egfx-browser--omni-app))
    (egaf-focus egfx-browser--omni-app 'omni-search-input)
    (egaf-dispatch-key egfx-browser--omni-app key-str)))

(defun egfx-browser--omni-keymap (_app)
  "Build shared Browser Hub keymap supporting direct typing, arrows & paging."
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "<down>") (lambda () (interactive) (egfx-browser--omni-move-selection 1)))
    (define-key km (kbd "C-n") (lambda () (interactive) (egfx-browser--omni-move-selection 1)))
    (define-key km (kbd "M-n") (lambda () (interactive) (egfx-browser--omni-move-selection 1)))
    (define-key km (kbd "<up>") (lambda () (interactive) (egfx-browser--omni-move-selection -1)))
    (define-key km (kbd "C-p") (lambda () (interactive) (egfx-browser--omni-move-selection -1)))
    (define-key km (kbd "M-p") (lambda () (interactive) (egfx-browser--omni-move-selection -1)))
    (define-key km (kbd "<next>") (lambda () (interactive) (egfx-browser--omni-move-selection 6)))
    (define-key km (kbd "C-v") (lambda () (interactive) (egfx-browser--omni-move-selection 6)))
    (define-key km (kbd "<prior>") (lambda () (interactive) (egfx-browser--omni-move-selection -6)))
    (define-key km (kbd "M-v") (lambda () (interactive) (egfx-browser--omni-move-selection -6)))
    (define-key km (kbd "M-<") (lambda () (interactive) (egfx-browser--omni-move-selection 0 t)))
    (define-key km (kbd "<home>") (lambda () (interactive) (egfx-browser--omni-move-selection 0 t)))
    (define-key km (kbd "M->") (lambda () (interactive) (egfx-browser--omni-move-selection 999999 t)))
    (define-key km (kbd "<end>") (lambda () (interactive) (egfx-browser--omni-move-selection 999999 t)))
    (define-key km (kbd "TAB") (lambda () (interactive) (egfx-browser--omni-cycle-scope 1)))
    (define-key km (kbd "<tab>") (lambda () (interactive) (egfx-browser--omni-cycle-scope 1)))
    (define-key km (kbd "M-<right>") (lambda () (interactive) (egfx-browser--omni-cycle-scope 1)))
    (define-key km (kbd "C-<tab>") (lambda () (interactive) (egfx-browser--omni-cycle-scope 1)))
    (define-key km (kbd "<backtab>") (lambda () (interactive) (egfx-browser--omni-cycle-scope -1)))
    (define-key km (kbd "S-TAB") (lambda () (interactive) (egfx-browser--omni-cycle-scope -1)))
    (define-key km (kbd "M-<left>") (lambda () (interactive) (egfx-browser--omni-cycle-scope -1)))
    (define-key km (kbd "C-S-<tab>") (lambda () (interactive) (egfx-browser--omni-cycle-scope -1)))
    (define-key km (kbd "RET") (lambda () (interactive) (egfx-browser--omni-submit-current nil)))
    (define-key km (kbd "<return>") (lambda () (interactive) (egfx-browser--omni-submit-current nil)))
    (define-key km (kbd "C-<return>")
                (lambda ()
                  (interactive)
                  (let ((it (egfx-browser--omni-selected-item)))
                    (if (eq (plist-get it :kind) 'download)
                        (egfx-browser--omni-activate-item it nil t)
                      (egfx-browser--omni-submit-current t)))))
    (define-key km (kbd "M-<return>")
                (lambda ()
                  (interactive)
                  (let ((it (egfx-browser--omni-selected-item)))
                    (if (eq (plist-get it :kind) 'download)
                        (egfx-browser--omni-activate-item it nil t)
                      (egfx-browser--omni-submit-current t)))))
    (define-key km (kbd "C-j") (lambda () (interactive) (egfx-browser--omni-submit-current t)))
    (define-key km (kbd "M-o") (lambda () (interactive) (egfx-browser--omni-submit-current t)))
    (define-key km (kbd "M-w") (lambda () (interactive)
                                 (egfx-browser--omni-copy-item (egfx-browser--omni-selected-item))))
    (define-key km (kbd "M-d") (lambda () (interactive)
                                 (egfx-browser--omni-delete-item (egfx-browser--omni-selected-item))))
    (define-key km (kbd "C-S-k") (lambda () (interactive)
                                   (egfx-browser--omni-delete-item (egfx-browser--omni-selected-item))))
    (define-key km (kbd "M-e") (lambda () (interactive) (egfx-browser--omni-expand-full-buffer)))
    (define-key km (kbd "s-k") (lambda () (interactive) (egfx-browser--omni-close)))
    (define-key km (kbd "<escape>") (lambda () (interactive) (egfx-browser--omni-close)))
    (define-key km (kbd "C-g") (lambda () (interactive) (egfx-browser--omni-close)))
    km))

(defun egfx-browser--omni-build-emulation-map ()
  "Build top-priority global emulation keymap while the EGAF Browser Hub is open.
Routes arrows, PageUp/PageDown, TAB, RET, C-j, M-w/M-d/M-e, ESC, editing keys,
ASCII, and OS IME Unicode/CJK characters directly into `omni-search-input'
while the parent Emacs frame keeps rock-solid OS keyboard & IME focus."
  (let ((km (copy-keymap (egfx-browser--omni-keymap egfx-browser--omni-app)))
        (self-cmd (lambda () (interactive) (egfx-browser--omni-self-insert))))
    ;; Printable ASCII overrides major-mode single-key maps & modal modes
    (cl-loop for ch from 32 to 126 do
             (define-key km (vector ch) self-cmd))
    (define-key km [remap self-insert-command] self-cmd)
    ;; Editing keys forwarded straight into `omni-search-input'
    (dolist (spec '(("DEL" . "DEL")
                    ("<backspace>" . "DEL")
                    ("<delete>" . "<delete>")
                    ("<deletechar>" . "<deletechar>")
                    ("C-d" . "C-d")
                    ("M-DEL" . "M-DEL")
                    ("C-<backspace>" . "C-<backspace>")
                    ("<left>" . "<left>")
                    ("C-b" . "C-b")
                    ("M-b" . "M-b")
                    ("<right>" . "<right>")
                    ("C-f" . "C-f")
                    ("M-f" . "M-f")
                    ("C-a" . "C-a")
                    ("C-e" . "C-e")
                    ("C-k" . "C-k")
                    ("C-u" . "C-u")
                    ("C-/" . "C-/")
                    ("C-_" . "C-_")
                    ("s-z" . "s-z")
                    ("C-c '" . "C-c '")
                    ("C-w" . "C-w")
                    ("C-y" . "C-y")
                    ("s-v" . "s-v")
                    ("s-a" . "s-a")))
      (let ((k (car spec))
            (fwd (cdr spec)))
        (define-key km (kbd k)
                    (lambda () (interactive) (egfx-browser--omni-edit-key fwd)))))
    ;; Clicking outside the floating card on the parent Emacs buffer closes cleanly
    (define-key km [down-mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let* ((pos (and (listp ev) (event-start ev)))
                         (w (and (consp pos) (posn-window pos))))
                    (unless (or (and (window-live-p w)
                                     (eq (window-frame w) egfx-browser--omni-frame))
                                (and (window-live-p w)
                                     (egaf-buffer-editor-p (window-buffer w))))
                      (egfx-browser--omni-close)))))
    ;; Fallback for non-ASCII / CJK IME committed characters (`>= 128')
    (define-key km [t]
                (lambda ()
                  (interactive)
                  (when (and (characterp last-command-event)
                             (>= last-command-event 32))
                    (egfx-browser--omni-self-insert))))
    km))

(defun egfx-browser--omni-ensure-app (&optional parent-frame)
  "Create or reuse the non-focus-stealing in-card EGAF Browser Hub app."
  (let* ((msz (egfx-browser--shell-modal-size 780 496 parent-frame))
         (card-w (car msz))
         (card-h (cdr msz))
         (toks (egfx-browser--shell-theme-tokens parent-frame)))
    (cond
     (egfx-browser--force-egaf-shell
      (unless (egaf-live-p egfx-browser--omni-app)
        (let ((obuf (get-buffer-create " *egfx-browser-omni*")))
          (setq egfx-browser--omni-app
                (egaf-mount :name 'egfx-browser-omni
                            :buffer obuf :in 'detached :backend 'mock
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :query "" :scope all :selected-idx 0)
                            :render #'egfx-browser--omni-render))))
      egfx-browser--omni-app)
     (t
      (let ((parent (or parent-frame (selected-frame))))
        (unless (and (framep egfx-browser--omni-frame)
                     (frame-live-p egfx-browser--omni-frame)
                     (eq (frame-parent egfx-browser--omni-frame) parent)
                     (egaf-live-p egfx-browser--omni-app))
          (when (egaf-live-p egfx-browser--omni-app)
            (ignore-errors (egaf-unmount egfx-browser--omni-app)))
          (let ((frame-resize-pixelwise t)
                (obuf (get-buffer-create " *egfx-browser-omni*")))
            (setq egfx-browser--omni-frame
                  (egfx-browser--popup-make-frame
                   parent :width 94 :height 28 :fringe 0
                   :bg (plist-get toks :surface-chrome)
                   :fg (plist-get toks :text)
                   :border-color (plist-get toks :border)
                   :extra-params `((no-accept-focus . t)
                                   (width . (text-pixels . ,card-w))
                                   (height . (text-pixels . ,card-h))
                                   (internal-border-width . 0)
                                   (child-frame-border-width . 0))))
            (with-current-buffer obuf
              (setq-local mode-line-format nil
                          header-line-format nil
                          cursor-type nil))
            (set-window-buffer (frame-root-window egfx-browser--omni-frame) obuf)
            (setq egfx-browser--omni-app
                  (egaf-mount :name 'egfx-browser-omni
                              :buffer obuf :in egfx-browser--omni-frame
                              :palette 'emacs :style-overrides toks
                              :scale (egfx-browser--shell-ui-scale-override)
                              :width card-w :height card-h
                              :state '(:rev 0 :query "" :scope all :selected-idx 0)
                              :render #'egfx-browser--omni-render))))
        egfx-browser--omni-app)))
    (when (egaf-live-p egfx-browser--omni-app)
      (when-let* ((cv (egaf-canvas-of egfx-browser--omni-app)))
        (egfx-configure cv :width card-w :height card-h))
      (egaf-set-scale egfx-browser--omni-app
                         (egfx-browser--shell-ui-scale-override)))
    egfx-browser--omni-app))

(defun egfx-browser--omni-close (&optional keep-scrim)
  "Hide the floating EGAF Browser Hub card and restore parent bindings."
  (let ((was-open egfx-browser--omni-open-p)
        (parent egfx-browser--omni-parent-frame)
        (sw egfx-browser--omni-source-window))
    (setq egfx-browser--omni-open-p nil
          egfx-browser--omni-emulation-alist nil
          emulation-mode-map-alists
          (delq 'egfx-browser--omni-emulation-alist emulation-mode-map-alists))
    (egfx-browser--omni-invalidate-caches)
    (egfx-with-sync-inhibited
      (when (and (framep egfx-browser--omni-frame)
                 (frame-live-p egfx-browser--omni-frame)
                 (frame-visible-p egfx-browser--omni-frame))
        (make-frame-invisible egfx-browser--omni-frame t))
      (when (and was-open (not keep-scrim))
        (when (and (framep parent) (frame-live-p parent))
          (select-frame parent)
          (when (window-live-p sw)
            (select-window sw)))))
    (unless keep-scrim
      (egfx-browser--modal-scrim-sync))))

(cl-defun egfx-browser--hub-egaf-open (&optional section &key initial-query in-current-tab edit-url)
  "Open, switch, or toggle the unified EGAF Browser Hub on SECTION.
SECTION is one of `all', `tabs', `bookmarks', `history', `downloads', `memory'."
  (let* ((valid (mapcar #'car egfx-browser--hub-egaf-sections))
         (target (if (memq section valid) section 'all))
         (init-q (if (stringp initial-query) initial-query ""))
         (init-sel (if edit-url -1 0)))
    (cond
     ((and egfx-browser--omni-open-p
           (egaf-live-p egfx-browser--omni-app)
           (null initial-query)
           (not edit-url)
           (eq (egaf-untracked (egaf-get egfx-browser--omni-app :scope 'all)) target))
      (egfx-browser--omni-close)
      nil)
     ((and egfx-browser--omni-open-p (egaf-live-p egfx-browser--omni-app))
      (egaf-batch
        (ignore-errors (egaf-scroll-to egfx-browser--omni-app 'omni-list-scroll 0.0))
        (when initial-query
          (egaf-set egfx-browser--omni-app :query init-q))
        (egaf-set egfx-browser--omni-app :in-current-tab (and in-current-tab t))
        (egaf-set egfx-browser--omni-app :edit-url (and edit-url t))
        (egaf-set egfx-browser--omni-app :scope target)
        (egaf-set egfx-browser--omni-app :selected-idx init-sel)
        (egaf-update egfx-browser--omni-app :rev #'1+)
        (egaf-refresh egfx-browser--omni-app))
      (egaf-focus egfx-browser--omni-app 'omni-search-input)
      (when (and edit-url (not (string-empty-p init-q)))
        (egaf-dispatch-key egfx-browser--omni-app "s-a"))
      (setq emulation-mode-map-alists
            (cons 'egfx-browser--omni-emulation-alist
                  (delq 'egfx-browser--omni-emulation-alist emulation-mode-map-alists)))
      egfx-browser--omni-app)
     (t
      (egfx-browser--shell-hide-hover-preview)
      (egfx-browser--inline-url-close)
      (egfx-browser--ctx-menu-egaf-close)
      (egfx-browser--find-egaf-close)
      (egfx-browser--info-egaf-close t)
      (egfx-browser--cmd-egaf-close t)
      (egfx-browser--toast-egaf-close)
      (when (fboundp 'egfx-browser--info-card-close)
        (egfx-browser--info-card-close))
      (when-let* ((cur (egfx-browser--active-browser-buffer)))
        (when (with-current-buffer cur
                (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused))
          (with-current-buffer cur (egfx-browser-focus-emacs)))
        (egfx-browser--shell-capture-thumb cur))
      (egfx-browser--omni-invalidate-caches)
      (let* ((win (or (egfx-browser--primary-browser-window) (selected-window)))
             (parent (window-frame win))
             (app (egfx-browser--omni-ensure-app parent)))
        (setq egfx-browser--omni-parent-frame parent
              egfx-browser--omni-source-window win
              egfx-browser--omni-open-p t
              egfx-browser--omni-emulation-map (egfx-browser--omni-build-emulation-map)
              egfx-browser--omni-emulation-alist
              (list (cons 'egfx-browser--omni-open-p egfx-browser--omni-emulation-map)))
        (egfx-browser--shell-sync-app-styles parent)
        (if (or egfx-browser--force-egaf-shell
                (not (and (framep egfx-browser--omni-frame)
                          (frame-live-p egfx-browser--omni-frame))))
            (progn
              (egaf-batch
                (ignore-errors (egaf-scroll-to app 'omni-list-scroll 0.0))
                (egaf-set app :query init-q)
                (egaf-set app :in-current-tab (and in-current-tab t))
                (egaf-set app :edit-url (and edit-url t))
                (egaf-set app :scope target)
                (egaf-set app :selected-idx init-sel)
                (egaf-update app :rev #'1+)
                (egaf-refresh app))
              (egaf-focus app 'omni-search-input)
              (when (and edit-url (not (string-empty-p init-q)))
                (egaf-dispatch-key app "s-a"))
              (egfx-browser--modal-scrim-sync))
          (egfx-with-sync-inhibited
            (let ((msz (egfx-browser--shell-modal-size 780 496 parent)))
              (egfx-browser--shell-sync-child-canvas-size
               egfx-browser--omni-frame app (car msz) (cdr msz))
              (egfx-browser--popup-center-frame egfx-browser--omni-frame win))
            (egaf-batch
              (ignore-errors (egaf-scroll-to app 'omni-list-scroll 0.0))
              (egaf-set app :query init-q)
              (egaf-set app :in-current-tab (and in-current-tab t))
              (egaf-set app :edit-url (and edit-url t))
              (egaf-set app :scope target)
              (egaf-set app :selected-idx init-sel)
              (egaf-update app :rev #'1+)
              (egaf-refresh app))
            (egaf-focus app 'omni-search-input)
            (when (and edit-url (not (string-empty-p init-q)))
              (egaf-dispatch-key app "s-a"))
            (make-frame-visible egfx-browser--omni-frame)
            (when (egfx-browser--modal-scrim-supported-p parent)
              (egfx-browser--modal-scrim-paint
               (egfx-browser--modal-scrim-ensure)
               (egfx-browser--modal-scrim-active-target)))
            (egfx-browser--modal-enforce-closed-frames)
            (select-frame parent)
            (when (window-live-p win)
              (select-window win)))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))
        ;; Install strictly FIRST (after `egaf-refresh' so `'egaf--emulation-maps' stays behind it)
        (setq emulation-mode-map-alists
              (cons 'egfx-browser--omni-emulation-alist
                    (delq 'egfx-browser--omni-emulation-alist emulation-mode-map-alists)))
        app)))))

(defun egfx-browser-omni-switcher ()
  "Toggle unified in-card EGAF Browser Hub (All/Tabs/Bookmarks/History/DL/Mem).
Keeps OS keyboard & IME focus rock-solid on the parent frame while routing all
typing, arrows, PageUp/PageDown, TAB, RET, C-j, M-w/M-d/M-e, and ESC directly."
  (interactive)
  (if (not (egfx-browser--shell-active-p))
      (call-interactively #'egfx-browser-tabs-popover)
    (egfx-browser--hub-egaf-open 'all)))

;; ---------------------------------------------------------------------------
;; Unified EGAF Page Info / Inspector Card (`I' / `egfx-browser-page-info')
;; ---------------------------------------------------------------------------

(defun egfx-browser--info-egaf-live-p ()
  "Return non-nil when the EGAF Page Info floating card is visible."
  (and egfx-browser--info-egaf-open-p
       (egaf-live-p egfx-browser--info-egaf-app)))

(defun egfx-browser--info-egaf-close (&optional keep-scrim)
  "Hide the EGAF Page Info floating card and restore parent bindings."
  (let ((was-open egfx-browser--info-egaf-open-p)
        (parent egfx-browser--info-egaf-parent)
        (sw egfx-browser--info-egaf-source-window))
    (setq egfx-browser--info-egaf-open-p nil
          egfx-browser--info-egaf-emulation-alist nil
          emulation-mode-map-alists
          (delq 'egfx-browser--info-egaf-emulation-alist emulation-mode-map-alists))
    (egfx-with-sync-inhibited
      (when (and (framep egfx-browser--info-egaf-frame)
                 (frame-live-p egfx-browser--info-egaf-frame)
                 (frame-visible-p egfx-browser--info-egaf-frame))
        (make-frame-invisible egfx-browser--info-egaf-frame t))
      (when (and was-open (not keep-scrim))
        (when (and (framep parent) (frame-live-p parent))
          (select-frame parent)
          (when (window-live-p sw)
            (select-window sw)))))
    (unless keep-scrim
      (egfx-browser--modal-scrim-sync))))

(defun egfx-browser--info-egaf-scroll (delta &optional absolute-y)
  "Scroll the EGAF Page Info body by DELTA pixels (or to ABSOLUTE-Y)."
  (when (egaf-live-p egfx-browser--info-egaf-app)
    (let* ((app egfx-browser--info-egaf-app)
           (off (ignore-errors (egaf-scroll-offset app 'info-card-scroll)))
           (cur (cond ((consp off) (float (or (cdr off) 0.0)))
                      ((numberp off) (float off))
                      (t 0.0)))
           (next (if absolute-y (float absolute-y) (max 0.0 (+ cur (float delta))))))
      (ignore-errors (egaf-scroll-to app 'info-card-scroll next)))))

(defun egfx-browser--info-egaf-render (app st _vw _vh)
  "Render unified EGAF Page Info floating card using host theme tokens."
  (let* ((_rev (egaf-get app :rev 0))
         (title (or (egaf-get app :title) "Page Info"))
         (subtitle (or (egaf-get app :subtitle) ""))
         (sections (egaf-get app :sections))
         (actions (egaf-get app :actions))
         (buffer-fn (egaf-get app :buffer-fn))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (surf (egaf-style-get st :surface-chrome))
         (elev (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (acc (egaf-style-get st :accent))
         (ok (egaf-style-get st :success))
         (warn (egaf-style-get st :warning))
         (err (egaf-style-get st :danger))
         (all-acts (append actions
                           (when (functionp buffer-fn)
                             (list (list "E" "Full Buffer"
                                         (lambda ()
                                           (let ((sw egfx-browser--info-egaf-source-window))
                                             (egfx-browser--info-egaf-close)
                                             (when (window-live-p sw) (select-window sw))
                                             (funcall buffer-fn)))))))))
    (egaf-vstack :width 'fill :height 'fill :bg surf
                 :border (list 1.0 (or (egaf-style-get st :border-modal) bdr)) :radius 6.0
      ;; Header
      (egaf-hstack :width 'fill :padding '(12 14 10 14) :gap 10.0 :align 'center
                   :border-bottom (list 1.0 bdr-sub)
        (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
          (egaf-text title :size (+ base-px 1.0) :weight 'bold :color fg :ellipsis t)
          (unless (string-empty-p subtitle)
            (egaf-text subtitle :size (- base-px 2.0) :color fg-mut :ellipsis t)))
        (egfx-browser--shell-icon-btn
         'info-btn-close (egfx-browser--vec-stop fg-sec 13.0)
         :style st :size 26.0
         :on-click (lambda (_e) (egfx-browser--info-egaf-close))))
      ;; Scrollable Sections
      (egaf-scroll :scroll-id 'info-card-scroll :flex 1.0 :width 'fill :padding '(10 14)
        (egaf-vstack :width 'fill :gap 12.0
          (mapcar
           (lambda (sec)
             (let ((hdr (car sec))
                   (items (cdr sec)))
               (egaf-vstack :width 'fill :gap 5.0
                 (when (and (stringp hdr) (not (string-empty-p hdr)))
                   (egaf-text (upcase hdr) :size (- base-px 3.0) :weight 'semibold
                              :color fg-mut :ellipsis t))
                 (egaf-vstack :width 'fill :padding '(8 10) :gap 5.0 :radius 7.0
                              :bg elev :border (list 1.0 bdr-sub)
                   (mapcar
                    (lambda (item)
                      (cond
                       ((stringp item)
                        (egaf-text item :size (- base-px 1.0) :color fg-sec
                                   :max-lines 2 :ellipsis t))
                       ((consp item)
                        (let* ((lbl (format "%s" (car item)))
                               (val (if (consp (cdr item)) (nth 1 item) (cdr item)))
                               (tone (and (consp (cdr item)) (nth 2 item)))
                               (vcol (pcase tone
                                       ((or 'ok :ok) ok)
                                       ((or 'warn :warn) warn)
                                       ((or 'err :err) err)
                                       ((or 'accent :accent) acc)
                                       ((or 'dim :dim) fg-mut)
                                       (_ fg))))
                          (egaf-hstack :width 'fill :gap 10.0 :align 'center
                            (egaf-text lbl :size (- base-px 1.5) :color fg-mut
                                       :width 128.0 :flex-shrink 0.0 :ellipsis t)
                            (egaf-text (format "%s" (or val "")) :size (- base-px 1.0)
                                       :weight (if tone 'semibold 'normal)
                                       :color vcol :flex 1.0 :ellipsis t))))))
                    items)))))
           sections)))
      ;; Action Pill Bar
      (when all-acts
        (egaf-hstack :width 'fill :padding '(9 12) :gap 6.0 :align 'center :wrap t
                     :border-top (list 1.0 bdr-sub)
          (mapcar
           (lambda (act)
             (let ((k (nth 0 act))
                   (lbl (nth 1 act))
                   (fn (nth 2 act)))
               (egaf-hstack :height 26.0 :padding '(0 9) :gap 5.0 :radius 6.0
                            :align 'center :cursor 'pointer
                            :bg surf2 :border (list 1.0 bdr-sub)
                            :hover (list :bg hov)
                            :on-click (lambda (_e)
                                        (when (functionp fn) (funcall fn)))
                 (egaf-text k :size (- base-px 2.0) :weight 'bold :color acc :ellipsis nil)
                 (egaf-text lbl :size (- base-px 1.5) :color fg-sec :ellipsis nil))))
           all-acts))))))

(cl-defun egfx-browser--info-egaf-show
    (&key title subtitle sections actions buffer-fn)
  "Display the unified EGAF floating Page Info card with top-priority key routing."
  (egfx-browser--omni-close t)
  (egfx-browser--cmd-egaf-close t)
  (egfx-browser--toast-egaf-close)
  (let* ((win (or (egfx-browser--primary-browser-window) (selected-window)))
         (parent (window-frame win))
         (row-est (+ 6 (cl-loop for s in sections sum (+ 2 (length (cdr s))))))
         (act-cnt (+ (length actions) (if (functionp buffer-fn) 1 0)))
         (act-rows (if (> act-cnt 0) (max 1 (ceiling act-cnt 4.0)) 0))
         (dp-h (max 320 (min 580 (+ 86 (* act-rows 34) (* row-est 22)))))
         (msz (egfx-browser--shell-modal-size 540 dp-h parent))
         (card-w (car msz))
         (card-h (cdr msz))
         (toks (egfx-browser--shell-theme-tokens parent)))
    (cond
     (egfx-browser--force-egaf-shell
      (unless (egaf-live-p egfx-browser--info-egaf-app)
        (let ((ibuf (get-buffer-create " *egfx-browser-info-egaf*")))
          (setq egfx-browser--info-egaf-app
                (egaf-mount :name 'egfx-browser-info
                            :buffer ibuf :in 'detached :backend 'mock
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0)
                            :render #'egfx-browser--info-egaf-render)))))
     (t
      (unless (and (framep egfx-browser--info-egaf-frame)
                   (frame-live-p egfx-browser--info-egaf-frame)
                   (eq (frame-parent egfx-browser--info-egaf-frame) parent)
                   (egaf-live-p egfx-browser--info-egaf-app))
        (when (egaf-live-p egfx-browser--info-egaf-app)
          (ignore-errors (egaf-unmount egfx-browser--info-egaf-app)))
        (let ((frame-resize-pixelwise t)
              (ibuf (get-buffer-create " *egfx-browser-info-egaf*")))
          (setq egfx-browser--info-egaf-frame
                (egfx-browser--popup-make-frame
                 parent :width 68 :height 24 :fringe 0
                 :bg (plist-get toks :surface-chrome)
                 :fg (plist-get toks :text)
                 :border-color (plist-get toks :border)
                 :extra-params `((no-accept-focus . t)
                                 (width . (text-pixels . ,card-w))
                                 (height . (text-pixels . ,card-h))
                                 (internal-border-width . 0)
                                 (child-frame-border-width . 0))))
          (with-current-buffer ibuf
            (setq-local mode-line-format nil
                        header-line-format nil
                        cursor-type nil))
          (set-window-buffer (frame-root-window egfx-browser--info-egaf-frame) ibuf)
          (setq egfx-browser--info-egaf-app
                (egaf-mount :name 'egfx-browser-info
                            :buffer ibuf :in egfx-browser--info-egaf-frame
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0)
                            :render #'egfx-browser--info-egaf-render))))))
    (let ((app egfx-browser--info-egaf-app)
          (km (make-sparse-keymap)))
      (when (egaf-live-p app)
        (when-let* ((cv (egaf-canvas-of app)))
          (egfx-configure cv :width card-w :height card-h))
        (egaf-set-scale app (egfx-browser--shell-ui-scale-override)))
      (define-key km (kbd "j") (lambda () (interactive) (egfx-browser--info-egaf-scroll 48)))
      (define-key km (kbd "n") (lambda () (interactive) (egfx-browser--info-egaf-scroll 48)))
      (define-key km (kbd "C-n") (lambda () (interactive) (egfx-browser--info-egaf-scroll 48)))
      (define-key km (kbd "<down>") (lambda () (interactive) (egfx-browser--info-egaf-scroll 48)))
      (define-key km (kbd "SPC") (lambda () (interactive) (egfx-browser--info-egaf-scroll 180)))
      (define-key km (kbd "<next>") (lambda () (interactive) (egfx-browser--info-egaf-scroll 180)))
      (define-key km (kbd "C-v") (lambda () (interactive) (egfx-browser--info-egaf-scroll 180)))
      (define-key km (kbd "k") (lambda () (interactive) (egfx-browser--info-egaf-scroll -48)))
      (define-key km (kbd "p") (lambda () (interactive) (egfx-browser--info-egaf-scroll -48)))
      (define-key km (kbd "C-p") (lambda () (interactive) (egfx-browser--info-egaf-scroll -48)))
      (define-key km (kbd "<up>") (lambda () (interactive) (egfx-browser--info-egaf-scroll -48)))
      (define-key km (kbd "DEL") (lambda () (interactive) (egfx-browser--info-egaf-scroll -180)))
      (define-key km (kbd "<backspace>") (lambda () (interactive) (egfx-browser--info-egaf-scroll -180)))
      (define-key km (kbd "<prior>") (lambda () (interactive) (egfx-browser--info-egaf-scroll -180)))
      (define-key km (kbd "M-v") (lambda () (interactive) (egfx-browser--info-egaf-scroll -180)))
      (define-key km (kbd "<home>") (lambda () (interactive) (egfx-browser--info-egaf-scroll 0 0)))
      (define-key km (kbd "M-<") (lambda () (interactive) (egfx-browser--info-egaf-scroll 0 0)))
      (define-key km (kbd "<end>") (lambda () (interactive) (egfx-browser--info-egaf-scroll 0 99999)))
      (define-key km (kbd "M->") (lambda () (interactive) (egfx-browser--info-egaf-scroll 0 99999)))
      (dolist (act actions)
        (let ((k (nth 0 act))
              (fn (nth 2 act)))
          (when (and (stringp k) (functionp fn))
            (define-key km (kbd k) (lambda () (interactive) (funcall fn))))))
      (when (functionp buffer-fn)
        (let ((bfn buffer-fn))
          (define-key km (kbd "E")
                      (lambda ()
                        (interactive)
                        (let ((sw egfx-browser--info-egaf-source-window))
                          (egfx-browser--info-egaf-close)
                          (when (window-live-p sw) (select-window sw))
                          (funcall bfn))))))
      (dolist (qkey '("q" "<escape>" "C-g" "I"))
        (define-key km (kbd qkey) (lambda () (interactive) (egfx-browser--info-egaf-close))))
      (define-key km [down-mouse-1]
                  (lambda (ev)
                    (interactive "e")
                    (let* ((pos (and (listp ev) (event-start ev)))
                           (w (and (consp pos) (posn-window pos))))
                      (unless (and (window-live-p w)
                                   (eq (window-frame w) egfx-browser--info-egaf-frame))
                        (egfx-browser--info-egaf-close)))))
      (setq egfx-browser--info-egaf-parent parent
            egfx-browser--info-egaf-source-window win
            egfx-browser--info-egaf-open-p t
            egfx-browser--info-egaf-emulation-map km
            egfx-browser--info-egaf-emulation-alist
            (list (cons 'egfx-browser--info-egaf-open-p km)))
      (egfx-browser--shell-sync-app-styles parent)
      (if (or egfx-browser--force-egaf-shell
              (not (and (framep egfx-browser--info-egaf-frame)
                        (frame-live-p egfx-browser--info-egaf-frame))))
          (progn
            (egaf-batch
              (egaf-set app :title title)
              (egaf-set app :subtitle subtitle)
              (egaf-set app :sections sections)
              (egaf-set app :actions actions)
              (egaf-set app :buffer-fn buffer-fn)
              (egaf-update app :rev #'1+)
              (egaf-refresh app))
            (egfx-browser--modal-scrim-sync))
        (egfx-with-sync-inhibited
          (progn
            (egfx-browser--shell-sync-child-canvas-size
             egfx-browser--info-egaf-frame app card-w card-h)
            (egfx-browser--popup-center-frame egfx-browser--info-egaf-frame win))
          (egaf-batch
            (egaf-set app :title title)
            (egaf-set app :subtitle subtitle)
            (egaf-set app :sections sections)
            (egaf-set app :actions actions)
            (egaf-set app :buffer-fn buffer-fn)
            (egaf-update app :rev #'1+)
            (egaf-refresh app))
          (make-frame-visible egfx-browser--info-egaf-frame)
          (when (egfx-browser--modal-scrim-supported-p parent)
            (egfx-browser--modal-scrim-paint
             (egfx-browser--modal-scrim-ensure)
             (egfx-browser--modal-scrim-active-target)))
          (egfx-browser--modal-enforce-closed-frames)
          (select-frame parent)
          (when (window-live-p win) (select-window win)))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh)))
      (setq emulation-mode-map-alists
            (cons 'egfx-browser--info-egaf-emulation-alist
                  (delq 'egfx-browser--info-egaf-emulation-alist emulation-mode-map-alists)))
      app)))

;; ---------------------------------------------------------------------------
;; Unified EGAF Top-Right Non-Blocking Popover (Session, Permission, Download)
;; ---------------------------------------------------------------------------

(defun egfx-browser--toast-egaf-live-p ()
  "Return non-nil when the top-right EGAF Toast / Popover card is visible."
  (and egfx-browser--toast-egaf-open-p
       (egaf-live-p egfx-browser--toast-egaf-app)))

(defun egfx-browser--toast-egaf-resolve-pending-perm (&optional action)
  "Invoke and clear any pending permission callback with ACTION (default `deny')."
  (when-let* ((fn egfx-browser--toast-egaf-pending-perm))
    (setq egfx-browser--toast-egaf-pending-perm nil)
    (ignore-errors (funcall fn (or action 'deny)))))

(defun egfx-browser--toast-egaf-close (&optional _suppress-flush)
  "Hide the top-right EGAF Toast / Popover card cleanly."
  (when (timerp egfx-browser--toast-egaf-timer)
    (cancel-timer egfx-browser--toast-egaf-timer)
    (setq egfx-browser--toast-egaf-timer nil))
  (egfx-browser--toast-egaf-resolve-pending-perm 'deny)
  (let ((was-open egfx-browser--toast-egaf-open-p))
    (setq egfx-browser--toast-egaf-open-p nil)
    (when (and (framep egfx-browser--toast-egaf-frame)
               (frame-live-p egfx-browser--toast-egaf-frame)
               (frame-visible-p egfx-browser--toast-egaf-frame))
      (make-frame-invisible egfx-browser--toast-egaf-frame t))
    (when was-open
      (when (fboundp 'egfx-browser--shell-bump)
        (egfx-browser--shell-bump))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))))

(defun egfx-browser--toast-egaf-render (app st _vw _vh)
  "Render top-right EGAF Session Restore, Permission, or Download Complete card."
  (let* ((_rev (egaf-get app :rev 0))
         (kind (or (egaf-get app :kind) 'session))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (surf (egaf-style-get st :surface-chrome))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (ok-col (egaf-style-get st :success))
         (warn-col (egaf-style-get st :warning))
         (cta-bg (egaf-style-get st :cta-bg))
         (cta-hov (egaf-style-get st :cta-hover))
         (cta-fg (egaf-style-get st :cta-text)))
    (pcase kind
      ('permission
       (let ((orig (or (egaf-get app :perm-origin) ""))
             (pkind (or (egaf-get app :perm-kind) "permission"))
             (priv-p (egaf-get app :perm-private)))
         (egaf-vstack :width 'fill :height 'fill :padding '(11 13) :gap 8.0
                      :bg surf :border (list 1.0 bdr) :radius 8.0
           (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
             (egaf-hstack :gap 6.0 :align 'center
               (egfx-browser--vec-alert warn-col)
               (egaf-text (format "Allow %s?" pkind)
                          :size (- base-px 0.5) :weight 'bold :color fg :ellipsis t))
             (egfx-browser--shell-icon-btn
              'toast-btn-close (egfx-browser--vec-stop fg-mut 11.5)
              :style st :size 22.0
              :on-click (lambda (_e) (egfx-browser--toast-egaf-close))))
           (egaf-text (format "%s requests %s access" orig pkind)
                      :size (- base-px 2.0) :color fg-mut :ellipsis t)
           (egaf-hstack :width 'fill :gap 6.0 :align 'center
             (egaf-box :id 'toast-btn-allow :height 28.0 :padding '(0 11) :radius 5.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg cta-bg :border (list 1.0 bdr) :hover (list :bg cta-hov)
                       :on-click (lambda (_e)
                                   (egfx-browser--toast-egaf-resolve-pending-perm 'allow)
                                   (egfx-browser--toast-egaf-close))
               (egaf-text "Allow" :size (- base-px 1.5) :weight 'semibold :color cta-fg))
             (unless priv-p
               (egaf-box :id 'toast-btn-always-allow :height 28.0 :padding '(0 10) :radius 5.0
                         :align 'center :justify 'center :cursor 'pointer
                         :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                         :on-click (lambda (_e)
                                     (egfx-browser--toast-egaf-resolve-pending-perm 'always-allow)
                                     (egfx-browser--toast-egaf-close))
                 (egaf-text "Always" :size (- base-px 1.8) :color fg-sec)))
             (egaf-box :id 'toast-btn-deny :height 28.0 :padding '(0 10) :radius 5.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                       :on-click (lambda (_e)
                                   (egfx-browser--toast-egaf-resolve-pending-perm 'deny)
                                   (egfx-browser--toast-egaf-close))
               (egaf-text "Deny" :size (- base-px 1.5) :color fg-sec))
             (unless priv-p
               (egaf-box :id 'toast-btn-always-deny :height 28.0 :padding '(0 10) :radius 5.0
                         :align 'center :justify 'center :cursor 'pointer
                         :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                         :on-click (lambda (_e)
                                     (egfx-browser--toast-egaf-resolve-pending-perm 'always-deny)
                                     (egfx-browser--toast-egaf-close))
                 (egaf-text "Block" :size (- base-px 1.8) :color fg-mut)))))))
      ('download
       (let* ((rec (egaf-get app :dl-record))
              (fname (or (and rec (plist-get rec :filename)) "Download"))
              (sz-txt (or (and rec (fboundp 'egfx-browser--downloads-progress-text)
                               (egfx-browser--downloads-progress-text rec))
                          "")))
         (egaf-vstack :width 'fill :height 'fill :padding '(11 13) :gap 8.0
                      :bg surf :border (list 1.0 bdr) :radius 8.0
           (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
             (egaf-hstack :gap 6.0 :align 'center
               (egaf-box :width 7.0 :height 7.0 :radius 99.0 :bg ok-col)
               (egaf-text "Download complete" :size (- base-px 0.5) :weight 'bold :color fg))
             (egfx-browser--shell-icon-btn
              'toast-btn-close (egfx-browser--vec-stop fg-mut 11.5)
              :style st :size 22.0
              :on-click (lambda (_e) (egfx-browser--toast-egaf-close))))
           (egaf-text (if (string-empty-p sz-txt) fname (format "%s · %s" fname sz-txt))
                      :size (- base-px 1.8) :color fg-mut :ellipsis t)
           (egaf-hstack :width 'fill :gap 7.0 :align 'center
             (egaf-box :id 'toast-btn-dl-open :height 28.0 :padding '(0 12) :radius 5.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg cta-bg :border (list 1.0 bdr) :hover (list :bg cta-hov)
                       :on-click (lambda (_e)
                                   (egfx-browser--toast-egaf-close)
                                   (when (and rec (fboundp 'egfx-browser--download-open-record))
                                     (egfx-browser--shell-call-in-browser
                                      (lambda () (egfx-browser--download-open-record rec)))))
               (egaf-text "Open File" :size (- base-px 1.5) :weight 'semibold :color cta-fg))
             (egaf-box :id 'toast-btn-dl-folder :height 28.0 :padding '(0 11) :radius 5.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                       :on-click (lambda (_e)
                                   (egfx-browser--toast-egaf-close)
                                   (when rec
                                     (egfx-browser--shell-call-in-browser
                                      (lambda ()
                                        (if (fboundp 'egfx-browser--download-reveal-record)
                                            (egfx-browser--download-reveal-record rec)
                                          (egfx-browser--download-dired-record rec))))))
               (egaf-text (if (fboundp 'egfx-browser--download-reveal-label)
                              (egfx-browser--download-reveal-label rec)
                            "Show in Folder")
                          :size (- base-px 1.5) :color fg-sec))
             (egaf-box :id 'toast-btn-dl-list :height 28.0 :padding '(0 10) :radius 5.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                       :on-click (lambda (_e)
                                   (egfx-browser--toast-egaf-close)
                                   (egfx-browser--shell-call-in-browser #'egfx-browser-downloads))
               (egaf-text "All" :size (- base-px 1.8) :color fg-mut))))))
      (_
       (let ((cnt (or (egaf-get app :count) 0))
             (rfn (egaf-get app :restore-fn)))
         (egaf-vstack :width 'fill :height 'fill :padding '(11 13) :gap 8.0
                      :bg surf :border (list 1.0 bdr) :radius 10.0
           (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
             (egaf-text "Restore previous session?" :size (- base-px 0.5) :weight 'bold :color fg)
             (egfx-browser--shell-icon-btn
              'toast-btn-close (egfx-browser--vec-stop fg-mut 11.5)
              :style st :size 22.0
              :on-click (lambda (_e)
                          (if (fboundp 'egfx-browser--session-toast-close)
                              (egfx-browser--session-toast-close)
                            (egfx-browser--toast-egaf-close)))))
           (egaf-text (format "%d saved %s · lazy · M r" cnt (if (= cnt 1) "tab" "tabs"))
                      :size (- base-px 2.0) :color fg-mut :ellipsis t)
           (egaf-hstack :width 'fill :gap 8.0 :align 'center
             (egaf-box :id 'toast-btn-restore :height 28.0 :padding '(0 13) :radius 6.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg cta-bg :border (list 1.0 bdr)
                       :hover (list :bg cta-hov)
                       :on-click (lambda (_e)
                                   (if (fboundp 'egfx-browser--session-toast-close)
                                       (egfx-browser--session-toast-close t)
                                     (egfx-browser--toast-egaf-close t))
                                   (when (functionp rfn) (funcall rfn)))
               (egaf-text "Restore" :size (- base-px 1.5) :weight 'semibold :color cta-fg))
             (egaf-box :id 'toast-btn-dismiss :height 28.0 :padding '(0 12) :radius 6.0
                       :align 'center :justify 'center :cursor 'pointer
                       :bg surf2 :border (list 1.0 bdr-sub)
                       :hover (list :bg hov)
                       :on-click (lambda (_e)
                                   (if (fboundp 'egfx-browser--session-toast-close)
                                       (egfx-browser--session-toast-close)
                                     (egfx-browser--toast-egaf-close)))
               (egaf-text "Dismiss" :size (- base-px 1.5) :color fg-sec)))))))))

(defun egfx-browser--toast-egaf-mount-and-present (dp-w dp-h anchor-window timeout setup-fn)
  "Mount or reuse top-right EGAF Toast (`DP-W' x `DP-H') and run SETUP-FN.
Positions near ANCHOR-WINDOW and auto-closes after TIMEOUT seconds when > 0."
  (let* ((sw (or (and (window-live-p anchor-window) anchor-window)
                 (egfx-browser--primary-browser-window)
                 (selected-window)))
         (parent (if (window-live-p sw) (window-frame sw) (selected-frame)))
         (msz (egfx-browser--shell-modal-size dp-w dp-h parent))
         (card-w (car msz))
         (card-h (cdr msz))
         (toks (egfx-browser--shell-theme-tokens parent)))
    (when (timerp egfx-browser--toast-egaf-timer)
      (cancel-timer egfx-browser--toast-egaf-timer)
      (setq egfx-browser--toast-egaf-timer nil))
    (setq egfx-browser--toast-egaf-anchor-window sw)
    (cond
     (egfx-browser--force-egaf-shell
      (unless (egaf-live-p egfx-browser--toast-egaf-app)
        (let ((tbuf (get-buffer-create " *egfx-browser-toast-egaf*")))
          (setq egfx-browser--toast-egaf-app
                (egaf-mount :name 'egfx-browser-toast
                            :buffer tbuf :in 'detached :backend 'mock
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :kind session :count 0)
                            :render #'egfx-browser--toast-egaf-render)))))
     (t
      (unless (and (framep egfx-browser--toast-egaf-frame)
                   (frame-live-p egfx-browser--toast-egaf-frame)
                   (eq (frame-parent egfx-browser--toast-egaf-frame) parent)
                   (egaf-live-p egfx-browser--toast-egaf-app))
        (when (egaf-live-p egfx-browser--toast-egaf-app)
          (ignore-errors (egaf-unmount egfx-browser--toast-egaf-app)))
        (let ((frame-resize-pixelwise t)
              (tbuf (get-buffer-create " *egfx-browser-toast-egaf*")))
          (setq egfx-browser--toast-egaf-frame
                (egfx-browser--popup-make-frame
                 parent :width 40 :height 6 :fringe 0
                 :bg (plist-get toks :surface-chrome)
                 :fg (plist-get toks :text)
                 :border-color (plist-get toks :border)
                 :extra-params `((no-accept-focus . t)
                                 (width . (text-pixels . ,card-w))
                                 (height . (text-pixels . ,card-h))
                                 (internal-border-width . 0)
                                 (child-frame-border-width . 0))))
          (with-current-buffer tbuf
            (setq-local mode-line-format nil
                        header-line-format nil
                        cursor-type nil))
          (set-window-buffer (frame-root-window egfx-browser--toast-egaf-frame) tbuf)
          (setq egfx-browser--toast-egaf-app
                (egaf-mount :name 'egfx-browser-toast
                            :buffer tbuf :in egfx-browser--toast-egaf-frame
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :kind session :count 0)
                            :render #'egfx-browser--toast-egaf-render))))))
    (setq egfx-browser--toast-egaf-open-p t)
    (when (egaf-live-p egfx-browser--toast-egaf-app)
      (when-let* ((cv (egaf-canvas-of egfx-browser--toast-egaf-app)))
        (egfx-configure cv :width card-w :height card-h))
      (egaf-set-scale egfx-browser--toast-egaf-app
                         (egfx-browser--shell-ui-scale-override)))
    (egfx-browser--shell-sync-app-styles parent)
    (when (functionp setup-fn)
      (funcall setup-fn egfx-browser--toast-egaf-app))
    (when (and (not egfx-browser--force-egaf-shell)
               (framep egfx-browser--toast-egaf-frame)
               (frame-live-p egfx-browser--toast-egaf-frame))
      (let* ((frame-resize-pixelwise t)
             (edges (if (window-live-p sw)
                        (window-inside-pixel-edges sw)
                      (list 0 0 (frame-pixel-width parent) (frame-pixel-height parent))))
             (top-off (+ (nth 1 edges) (egfx-browser--shell-effective-topbar-height parent) 10))
             (left-x (max (+ (nth 0 edges) 10) (- (nth 2 edges) card-w 14))))
        (set-frame-size egfx-browser--toast-egaf-frame card-w card-h t)
        (when-let* ((cv (and (egaf-live-p egfx-browser--toast-egaf-app)
                             (egaf-canvas-of egfx-browser--toast-egaf-app))))
          (egfx-configure cv :width card-w :height card-h))
        (set-frame-position egfx-browser--toast-egaf-frame left-x top-off))
      (unless (frame-visible-p egfx-browser--toast-egaf-frame)
        (make-frame-visible egfx-browser--toast-egaf-frame))
      (when (eq (selected-frame) egfx-browser--toast-egaf-frame)
        (select-frame parent))
      (when (fboundp 'egfx-refresh) (egfx-refresh)))
    (when (and (numberp timeout) (> timeout 0))
      (setq egfx-browser--toast-egaf-timer
            (run-at-time timeout nil
                         (lambda ()
                           (setq egfx-browser--toast-egaf-timer nil)
                           (if (and (egaf-live-p egfx-browser--toast-egaf-app)
                                    (eq (egaf-untracked
                                         (egaf-get egfx-browser--toast-egaf-app :kind))
                                        'session)
                                    (fboundp 'egfx-browser--session-toast-close))
                               (egfx-browser--session-toast-close)
                             (egfx-browser--toast-egaf-close))))))
    (or egfx-browser--toast-egaf-frame egfx-browser--toast-egaf-app)))

(defun egfx-browser--toast-egaf-show (count restore-fn &optional anchor-window timeout)
  "Display non-blocking top-right EGAF Session Restore Toast for COUNT tabs."
  (egfx-browser--toast-egaf-resolve-pending-perm 'deny)
  (egfx-browser--toast-egaf-mount-and-present
   336 110 anchor-window (if (numberp timeout) timeout 20)
   (lambda (app)
     (egaf-batch
       (egaf-set app :kind 'session)
       (egaf-set app :count count)
       (egaf-set app :restore-fn restore-fn)
       (egaf-update app :rev #'1+)
       (when egfx-browser--force-egaf-shell
         (egaf-refresh app))))))

(defun egfx-browser--toast-egaf-show-permission (origin kind private-p respond-fn &optional anchor-window)
  "Display non-blocking top-right EGAF Permission Popover for ORIGIN / KIND."
  (egfx-browser--toast-egaf-resolve-pending-perm 'deny)
  (setq egfx-browser--toast-egaf-pending-perm respond-fn)
  (let ((host (or (egfx-browser--short-host origin) origin "This site"))
        (kstr (if (symbolp kind) (symbol-name kind) (format "%s" kind))))
    (egfx-browser--toast-egaf-mount-and-present
     364 112 anchor-window 0
     (lambda (app)
       (egaf-batch
         (egaf-set app :kind 'permission)
         (egaf-set app :perm-origin host)
         (egaf-set app :perm-kind kstr)
         (egaf-set app :perm-private (and private-p t))
         (egaf-update app :rev #'1+)
         (when egfx-browser--force-egaf-shell
           (egaf-refresh app)))))))

(defun egfx-browser--toast-egaf-show-download (rec &optional anchor-window)
  "Display non-blocking top-right EGAF Download Complete card for REC."
  ;; Never clobber an unanswered site permission prompt waiting for user input.
  (unless egfx-browser--toast-egaf-pending-perm
    (egfx-browser--toast-egaf-mount-and-present
     348 110 anchor-window 8
     (lambda (app)
       (egaf-batch
         (egaf-set app :kind 'download)
         (egaf-set app :dl-record rec)
         (egaf-update app :rev #'1+)
         (when egfx-browser--force-egaf-shell
           (egaf-refresh app)))))))

;; ---------------------------------------------------------------------------
;; Live Top-Right Floating EGAF Find Bar (`/' / `C-s' / `C-r' / `s-f')
;; Zero WebView Resize + As-You-Type Highlighting + `3/17' + `Aa' + `↑/↓'
;; ---------------------------------------------------------------------------

(defun egfx-browser--find-egaf-live-p ()
  "Return non-nil when the live top-right EGAF Find Bar is open."
  (and egfx-browser--find-egaf-open-p
       (egaf-live-p egfx-browser--find-egaf-app)))

(defun egfx-browser--find-egaf-close (&optional clear-p)
  "Hide the floating EGAF Find Bar; when CLEAR-P is non-nil, clear page highlights."
  (let ((was-open egfx-browser--find-egaf-open-p)
        (sbuf egfx-browser--find-egaf-source-buffer))
    (setq egfx-browser--find-egaf-open-p nil
          egfx-browser--find-egaf-emulation-alist nil
          emulation-mode-map-alists
          (delq 'egfx-browser--find-egaf-emulation-alist emulation-mode-map-alists))
    (when (and (framep egfx-browser--find-egaf-frame)
               (frame-live-p egfx-browser--find-egaf-frame)
               (frame-visible-p egfx-browser--find-egaf-frame))
      (make-frame-invisible egfx-browser--find-egaf-frame t))
    (when (and clear-p (buffer-live-p sbuf))
      (with-current-buffer sbuf
        (when (derived-mode-p 'egfx-browser-mode)
          (egfx-browser-find-clear))))
    (when was-open
      (when (fboundp 'egfx-browser--shell-bump)
        (egfx-browser--shell-bump))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))))

(defun egfx-browser--find-egaf-target-buffer ()
  "Return live browser buffer targeted by the active EGAF Find Bar."
  (or (and (buffer-live-p egfx-browser--find-egaf-source-buffer)
           egfx-browser--find-egaf-source-buffer)
      (egfx-browser--active-browser-buffer)))

(defun egfx-browser--find-egaf-on-query-change (val)
  "Run live as-you-type in-page find for VAL without closing the Find Bar."
  (let ((buf (egfx-browser--find-egaf-target-buffer))
        (bwd (and (egaf-live-p egfx-browser--find-egaf-app)
                  (egaf-untracked (egaf-get egfx-browser--find-egaf-app :backward)))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (if (or (null val) (string-empty-p val))
              (progn
                (setq egfx-browser--find-query nil
                      egfx-browser--find-found nil
                      egfx-browser--find-index 0
                      egfx-browser--find-count 0)
                (when-let* ((cv (egfx-browser--canvas-of buf)))
                  (egfx-browser--call cv 'find-clear))
                (egfx-browser--shell-bump))
            (egfx-browser-find val bwd)))))))

(defun egfx-browser--find-egaf-step (backward)
  "Step to next (or BACKWARD previous) match in the active EGAF Find Bar."
  (let* ((app egfx-browser--find-egaf-app)
         (q (and (egaf-live-p app)
                 (egaf-untracked (egaf-get app :query ""))))
         (buf (egfx-browser--find-egaf-target-buffer)))
    (when (and (buffer-live-p buf) (stringp q) (not (string-empty-p q)))
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (egfx-browser-find q backward))))))

(defun egfx-browser--find-egaf-toggle-case ()
  "Toggle case-sensitive matching from inside the EGAF Find Bar."
  (let ((buf (egfx-browser--find-egaf-target-buffer)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (egfx-browser-find-toggle-case))))
    (when (egaf-live-p egfx-browser--find-egaf-app)
      (egaf-update egfx-browser--find-egaf-app :rev #'1+))))

(defun egfx-browser--find-egaf-self-insert ()
  "Insert typed ASCII or OS IME character into `find-bar-input'."
  (when (and egfx-browser--find-egaf-open-p
             (egaf-live-p egfx-browser--find-egaf-app)
             (characterp last-command-event)
             (>= last-command-event 32))
    (egaf-focus egfx-browser--find-egaf-app 'find-bar-input)
    (egaf-editable-type egfx-browser--find-egaf-app 'find-bar-input
                        (char-to-string last-command-event))))

(defun egfx-browser--find-egaf-edit-key (key-str)
  "Forward editing key KEY-STR into `find-bar-input'."
  (when (and egfx-browser--find-egaf-open-p (egaf-live-p egfx-browser--find-egaf-app))
    (egaf-focus egfx-browser--find-egaf-app 'find-bar-input)
    (egaf-dispatch-key egfx-browser--find-egaf-app key-str)))

(defun egfx-browser--find-egaf-build-keymap ()
  "Build top-priority emulation keymap for the floating EGAF Find Bar."
  (let* ((km (make-sparse-keymap))
         (self-cmd (lambda () (interactive) (egfx-browser--find-egaf-self-insert))))
    (define-key km [down-mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let* ((pos (and (listp ev) (event-start ev)))
                         (w (and (consp pos) (posn-window pos))))
                    (unless (or (and (window-live-p w)
                                     (eq (window-frame w) egfx-browser--find-egaf-frame))
                                (and (window-live-p w)
                                     (egaf-buffer-editor-p (window-buffer w))))
                      ;; Clicking the web page keeps highlights visible while releasing find bar focus
                      (egfx-browser--find-egaf-close nil)))))
    (cl-loop for ch from 32 to 126 do (define-key km (vector ch) self-cmd))
    (define-key km [remap self-insert-command] self-cmd)
    (dolist (spec '(("DEL" . "DEL") ("<backspace>" . "DEL")
                    ("<delete>" . "<delete>") ("<deletechar>" . "<deletechar>")
                    ("C-d" . "C-d")
                    ("M-DEL" . "M-DEL") ("C-<backspace>" . "C-<backspace>")
                    ("<left>" . "<left>") ("C-b" . "C-b") ("M-b" . "M-b")
                    ("<right>" . "<right>") ("C-f" . "C-f") ("M-f" . "M-f")
                    ("C-a" . "C-a") ("<home>" . "C-a")
                    ("C-e" . "C-e") ("<end>" . "C-e")
                    ("C-k" . "C-k") ("C-u" . "C-u") ("C-w" . "C-w")
                    ("C-y" . "C-y") ("s-v" . "s-v")
                    ("C-/" . "C-/") ("C-_" . "C-_") ("s-z" . "s-z")
                    ("C-c '" . "C-c '")
                    ("s-a" . "s-a")))
      (let ((k (car spec)) (fwd (cdr spec)))
        (define-key km (kbd k) (lambda () (interactive) (egfx-browser--find-egaf-edit-key fwd)))))
    (dolist (nk '("RET" "<return>" "C-s" "<down>" "C-n"))
      (define-key km (kbd nk) (lambda () (interactive) (egfx-browser--find-egaf-step nil))))
    (dolist (pk '("S-RET" "S-<return>" "C-r" "<up>" "C-p"))
      (define-key km (kbd pk) (lambda () (interactive) (egfx-browser--find-egaf-step t))))
    (define-key km (kbd "M-c") (lambda () (interactive) (egfx-browser--find-egaf-toggle-case)))
    (dolist (ck '("<escape>" "C-g"))
      (define-key km (kbd ck) (lambda () (interactive) (egfx-browser--find-egaf-close t))))
    (define-key km [t]
                (lambda ()
                  (interactive)
                  (when (and (characterp last-command-event)
                             (>= last-command-event 32))
                    (egfx-browser--find-egaf-self-insert))))
    km))

(defun egfx-browser--find-egaf-sync-geometry ()
  "Position and size the live top-right EGAF Find Bar child-frame."
  (when (and (not egfx-browser--force-egaf-shell)
             (framep egfx-browser--find-egaf-frame)
             (frame-live-p egfx-browser--find-egaf-frame)
             (egaf-live-p egfx-browser--find-egaf-app))
    (let* ((sw (if (window-live-p egfx-browser--find-egaf-source-window)
                   egfx-browser--find-egaf-source-window
                 (or (egfx-browser--primary-browser-window) (selected-window))))
           (parent (if (window-live-p sw) (window-frame sw) (selected-frame)))
           (msz (egfx-browser--shell-modal-size 362 42 parent))
           (card-w (car msz))
           (card-h (cdr msz))
           (edges (if (window-live-p sw)
                      (window-inside-pixel-edges sw)
                    (list 0 0 (frame-pixel-width parent) (frame-pixel-height parent))))
           (top-h (if (and (egfx-browser--shell-sidebar-open-p)
                           (>= (- (nth 2 edges) (nth 0 edges))
                               (egfx-browser--shell-effective-narrow-threshold parent)))
                      0
                    (egfx-browser--shell-effective-topbar-height parent)))
           (top-off (+ (nth 1 edges) top-h 8))
           (left-x (max (+ (nth 0 edges) 10) (- (nth 2 edges) card-w 14)))
           (window-min-height 1)
           (window-safe-min-height 1)
           (frame-resize-pixelwise t))
      (set-frame-size egfx-browser--find-egaf-frame card-w card-h t)
      (let ((fw (max card-w (frame-pixel-width egfx-browser--find-egaf-frame)))
            (fh (max card-h (frame-pixel-height egfx-browser--find-egaf-frame))))
        (when-let* ((cv (egaf-canvas-of egfx-browser--find-egaf-app)))
          (egfx-configure cv :width fw :height fh)))
      (set-frame-position egfx-browser--find-egaf-frame left-x top-off))))

(defun egfx-browser--find-egaf-render (app st _vw _vh)
  "Render Chrome/Safari-style top-right floating EGAF Find Bar."
  (let* ((_rev (egaf-get app :rev 0))
         (q (or (egaf-get app :query) ""))
         (buf (egfx-browser--find-egaf-target-buffer))
         (f-found (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--find-found buf)))
         (f-cnt (or (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--find-count buf)) 0))
         (f-idx (or (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--find-index buf)) 0))
         (case-p (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--find-case-sensitive buf)))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (surf (egaf-style-get st :surface-chrome))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (or (egaf-style-get st :border-modal) (egaf-style-get st :border)))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (acc (egaf-style-get st :accent))
         (err (egaf-style-get st :danger))
         (has-q (not (string-empty-p q)))
         (cnt-str (cond
                   ((not has-q) "")
                   ((eq f-found 'pending) "…")
                   ((> f-cnt 0) (if (> f-idx 0) (format "%d/%d" f-idx f-cnt) (format "%d" f-cnt)))
                   ((null f-found) "0/0")
                   (t "")))
         (no-hit-p (and has-q (null f-found) (= f-cnt 0))))
    (egaf-hstack :width 'fill :height 'fill :padding '(0 8) :gap 5.0 :align 'center
                 :bg surf :border (list 1.0 bdr) :radius 7.0
      (egaf-ui-search-bar
       :bind :query :id 'find-bar-search :input-id 'find-bar-input
       :keycap nil :height 28.0 :radius 4.0 :flex 1.0
       :placeholder "Find in page…"
       :on-change #'egfx-browser--find-egaf-on-query-change
       :on-submit (lambda (_v) (egfx-browser--find-egaf-step nil)))
      (unless (string-empty-p cnt-str)
        (egaf-text cnt-str :size (- base-px 2.0) :font "tabular"
                   :weight (if no-hit-p 'bold 'semibold)
                   :color (if no-hit-p err fg-mut)
                   :flex-shrink 0.0 :ellipsis nil))
      (egaf-box :id 'find-bar-case :height 24.0 :padding '(0 6) :radius 4.0
                :align 'center :justify 'center :flex-shrink 0.0 :cursor 'pointer
                :bg (if case-p (egaf-color-alpha acc 0.20) surf2)
                :border (list 1.0 (if case-p (egaf-color-alpha acc 0.55) bdr-sub))
                :hover (list :bg hov)
                :on-click (lambda (_e) (egfx-browser--find-egaf-toggle-case))
        (egaf-text "Aa" :size (- base-px 2.2) :weight 'bold
                   :color (if case-p acc fg-sec) :ellipsis nil))
      (egaf-box :id 'find-bar-prev :width 24.0 :height 24.0 :radius 4.0
                :align 'center :justify 'center :flex-shrink 0.0
                :cursor (if has-q 'pointer 'default)
                :hover (when has-q (list :bg hov))
                :on-click (lambda (_e) (egfx-browser--find-egaf-step t))
        (egaf-icon 'chevron-up :size 12.0 :color (if has-q fg-sec fg-mut)))
      (egaf-box :id 'find-bar-next :width 24.0 :height 24.0 :radius 4.0
                :align 'center :justify 'center :flex-shrink 0.0
                :cursor (if has-q 'pointer 'default)
                :hover (when has-q (list :bg hov))
                :on-click (lambda (_e) (egfx-browser--find-egaf-step nil))
        (egaf-icon 'chevron-down :size 12.0 :color (if has-q fg-sec fg-mut)))
      (egaf-box :id 'find-bar-close :width 24.0 :height 24.0 :radius 4.0
                :align 'center :justify 'center :flex-shrink 0.0 :cursor 'pointer
                :hover (list :bg hov)
                :on-click (lambda (_e) (egfx-browser--find-egaf-close t))
        (egfx-browser--vec-stop fg-sec 11.5)))))

(defun egfx-browser--find-egaf-open (&optional backward)
  "Open and focus the live top-right EGAF Find Bar (zero WebView resize)."
  (egfx-browser--shell-hide-hover-preview)
  (egfx-browser--inline-url-close)
  (egfx-browser--ctx-menu-egaf-close)
  (egfx-browser--omni-close)
  (egfx-browser--info-egaf-close)
  (egfx-browser--cmd-egaf-close)
  (let* ((win (or (egfx-browser--primary-browser-window) (selected-window)))
         (sbuf (cond
                ((derived-mode-p 'egfx-browser-mode) (current-buffer))
                ((window-live-p win) (window-buffer win))
                (t (egfx-browser--active-browser-buffer))))
         (parent (if (window-live-p win) (window-frame win) (selected-frame)))
         (init-q (or (and (buffer-live-p sbuf)
                          (buffer-local-value 'egfx-browser--find-query sbuf))
                     ""))
         (msz (egfx-browser--shell-modal-size 362 42 parent))
         (card-w (car msz))
         (card-h (cdr msz))
         (toks (egfx-browser--shell-theme-tokens parent))
         (km (egfx-browser--find-egaf-build-keymap)))
    (when (and (buffer-live-p sbuf)
               (with-current-buffer sbuf
                 (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)))
      (with-current-buffer sbuf (egfx-browser-focus-emacs)))
    (cond
     (egfx-browser--force-egaf-shell
      (unless (egaf-live-p egfx-browser--find-egaf-app)
        (let ((fbuf (get-buffer-create " *egfx-browser-find-egaf*")))
          (setq egfx-browser--find-egaf-app
                (egaf-mount :name 'egfx-browser-find
                            :buffer fbuf :in 'detached :backend 'mock
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :query "" :backward nil)
                            :render #'egfx-browser--find-egaf-render)))))
     (t
      (unless (and (framep egfx-browser--find-egaf-frame)
                   (frame-live-p egfx-browser--find-egaf-frame)
                   (eq (frame-parent egfx-browser--find-egaf-frame) parent)
                   (egaf-live-p egfx-browser--find-egaf-app))
        (when (egaf-live-p egfx-browser--find-egaf-app)
          (ignore-errors (egaf-unmount egfx-browser--find-egaf-app)))
        (let ((frame-resize-pixelwise t)
              (window-min-height 1)
              (window-safe-min-height 1)
              (fbuf (get-buffer-create " *egfx-browser-find-egaf*")))
          (setq egfx-browser--find-egaf-frame
                (egfx-browser--popup-make-frame
                 parent :width 44 :height 1 :fringe 0
                 :bg (plist-get toks :surface-chrome)
                 :fg (plist-get toks :text)
                 :border-color (plist-get toks :border)
                 :extra-params `((no-accept-focus . t)
                                 (min-height . 1)
                                 (width . (text-pixels . ,card-w))
                                 (height . (text-pixels . ,card-h))
                                 (internal-border-width . 0)
                                 (child-frame-border-width . 0))))
          (with-current-buffer fbuf
            (setq-local mode-line-format nil
                        header-line-format nil
                        cursor-type nil))
          (set-window-buffer (frame-root-window egfx-browser--find-egaf-frame) fbuf)
          (setq egfx-browser--find-egaf-app
                (egaf-mount :name 'egfx-browser-find
                            :buffer fbuf :in egfx-browser--find-egaf-frame
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :query "" :backward nil)
                            :render #'egfx-browser--find-egaf-render))))))
    (setq egfx-browser--find-egaf-parent parent
          egfx-browser--find-egaf-source-window win
          egfx-browser--find-egaf-source-buffer sbuf
          egfx-browser--find-egaf-open-p t
          egfx-browser--find-egaf-emulation-map km
          egfx-browser--find-egaf-emulation-alist
          (list (cons 'egfx-browser--find-egaf-open-p km))
          emulation-mode-map-alists
          (cons 'egfx-browser--find-egaf-emulation-alist
                (delq 'egfx-browser--find-egaf-emulation-alist
                      emulation-mode-map-alists)))
    (egfx-browser--shell-sync-app-styles parent)
    (when (egaf-live-p egfx-browser--find-egaf-app)
      (egaf-set-scale egfx-browser--find-egaf-app
                         (egfx-browser--shell-ui-scale-override))
      (egaf-batch
        (egaf-set egfx-browser--find-egaf-app :query init-q)
        (egaf-set egfx-browser--find-egaf-app :backward (and backward t))
        (egaf-update egfx-browser--find-egaf-app :rev #'1+)
        (egaf-refresh egfx-browser--find-egaf-app))
      (egaf-layout-rect egfx-browser--find-egaf-app 'find-bar-input)
      (egaf-focus egfx-browser--find-egaf-app 'find-bar-input)
      (unless (string-empty-p init-q)
        (egaf-dispatch-key egfx-browser--find-egaf-app "s-a")))
    (when (and (not egfx-browser--force-egaf-shell)
               (framep egfx-browser--find-egaf-frame)
               (frame-live-p egfx-browser--find-egaf-frame))
      (egfx-browser--find-egaf-sync-geometry)
      (unless (frame-visible-p egfx-browser--find-egaf-frame)
        (make-frame-visible egfx-browser--find-egaf-frame))
      (when (eq (selected-frame) egfx-browser--find-egaf-frame)
        (select-frame parent))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))
    egfx-browser--find-egaf-app))

;; ---------------------------------------------------------------------------
;; Crisp EGAF GPU Right-Click Context Menu (Replaces Win32 GDI `x-popup-menu')
;; ---------------------------------------------------------------------------

(defun egfx-browser--ctx-menu-egaf-close ()
  "Hide any open EGAF right-click context menu."
  (let ((was-open egfx-browser--ctx-menu-open-p))
    (setq egfx-browser--ctx-menu-open-p nil
          egfx-browser--ctx-menu-emulation-alist nil
          emulation-mode-map-alists
          (delq 'egfx-browser--ctx-menu-emulation-alist emulation-mode-map-alists))
    (when (and (framep egfx-browser--ctx-menu-frame)
               (frame-live-p egfx-browser--ctx-menu-frame)
               (frame-visible-p egfx-browser--ctx-menu-frame))
      (make-frame-invisible egfx-browser--ctx-menu-frame t))
    (when was-open
      (when (fboundp 'egfx-browser--shell-bump)
        (egfx-browser--shell-bump))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))))

(defun egfx-browser--ctx-menu-egaf-move (delta)
  "Move highlighted row in the active EGAF context menu by DELTA."
  (when (egaf-live-p egfx-browser--ctx-menu-app)
    (let* ((app egfx-browser--ctx-menu-app)
           (items (egaf-untracked (egaf-get app :items)))
           (n (length items)))
      (when (> n 0)
        (let* ((cur (or (egaf-untracked (egaf-get app :selected-idx 0)) 0))
               (nxt (mod (+ cur delta n) n)))
          (egaf-set app :selected-idx nxt))))))

(defun egfx-browser--ctx-menu-egaf-activate (&optional idx-override)
  "Activate selected item (or IDX-OVERRIDE) in the active EGAF context menu."
  (when (egaf-live-p egfx-browser--ctx-menu-app)
    (let* ((app egfx-browser--ctx-menu-app)
           (items (egaf-untracked (egaf-get app :items)))
           (idx (or idx-override (egaf-untracked (egaf-get app :selected-idx 0)) 0))
           (it (and items (>= idx 0) (< idx (length items)) (nth idx items)))
           (cb (egaf-untracked (egaf-get app :on-select)))
           (cid (and it (plist-get it :id))))
      (egfx-browser--ctx-menu-egaf-close)
      (when (and cid (functionp cb))
        (funcall cb cid)))))

(defun egfx-browser--ctx-menu-egaf-build-keymap ()
  "Build top-priority emulation keymap for the active EGAF context menu."
  (let ((km (make-sparse-keymap)))
    (dolist (ev-sym '([down-mouse-1] [down-mouse-3]))
      (define-key km ev-sym
                  (lambda (ev)
                    (interactive "e")
                    (let* ((pos (and (listp ev) (event-start ev)))
                           (w (and (consp pos) (posn-window pos))))
                      (unless (and (window-live-p w)
                                   (eq (window-frame w) egfx-browser--ctx-menu-frame))
                        (egfx-browser--ctx-menu-egaf-close))))))
    (dolist (dk '("<down>" "C-n" "j"))
      (define-key km (kbd dk) (lambda () (interactive) (egfx-browser--ctx-menu-egaf-move 1))))
    (dolist (uk '("<up>" "C-p" "k"))
      (define-key km (kbd uk) (lambda () (interactive) (egfx-browser--ctx-menu-egaf-move -1))))
    (dolist (rk '("RET" "<return>"))
      (define-key km (kbd rk) (lambda () (interactive) (egfx-browser--ctx-menu-egaf-activate))))
    (dolist (ck '("<escape>" "C-g" "q"))
      (define-key km (kbd ck) (lambda () (interactive) (egfx-browser--ctx-menu-egaf-close))))
    km))

(defun egfx-browser--ctx-menu-egaf-render (app st _vw _vh)
  "Render crisp theme-native EGAF floating context menu."
  (let* ((_rev (egaf-get app :rev 0))
         (title (egaf-get app :title))
         (items (egaf-get app :items))
         (sel-idx (or (egaf-get app :selected-idx) 0))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (surf (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (or (egaf-style-get st :border-modal) (egaf-style-get st :border)))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (err (egaf-style-get st :danger))
         (idx -1))
    (egaf-vstack :width 'fill :height 'fill :padding '(5 5) :gap 1.0
                 :bg surf :border (list 1.0 bdr) :radius 6.0
      (when (and (stringp title) (not (string-empty-p title)))
        (egaf-box :width 'fill :height 25.0 :padding '(0 8) :align 'center
                  :border-bottom (list 1.0 bdr-sub) :margin '(0 0 3 0)
          (egaf-text title :size (- base-px 2.0) :weight 'semibold
                     :color fg-mut :ellipsis t)))
      (mapcar
       (lambda (it)
         (setq idx (1+ idx))
         (let* ((ri idx)
                (is-sel (= ri sel-idx))
                (lbl (or (plist-get it :label) ""))
                (sc (plist-get it :shortcut))
                (danger (plist-get it :danger))
                (sep (plist-get it :separator-before))
                (rid (intern (format "ctx-item-%d" ri))))
           (egaf-vstack :key rid :width 'fill :gap 0.0
             (when sep
               (egaf-box :width 'fill :height 1.0 :margin '(3 4) :bg bdr-sub))
             (egaf-hstack :id rid :width 'fill :height 27.0 :padding '(0 8)
                          :gap 10.0 :radius 4.0 :align 'center :cursor 'pointer
                          :bg (if is-sel
                                  (if danger (egaf-color-alpha err 0.14) hov)
                                'transparent)
                          :hover (list :bg (if danger (egaf-color-alpha err 0.14) hov))
                          :on-pointer-enter (lambda (_e)
                                              (unless (= ri sel-idx)
                                                (egaf-set app :selected-idx ri)))
                          :on-click (lambda (_e)
                                      (egfx-browser--ctx-menu-egaf-activate ri))
               (egaf-text lbl :size (- base-px 1.0)
                          :weight (if is-sel 'medium 'normal)
                          :color (cond (danger err) (is-sel fg) (t fg-sec))
                          :flex 1.0 :ellipsis t)
               (when (and (stringp sc) (not (string-empty-p sc)))
                 (egaf-box :height 18.0 :padding '(0 5) :radius 3.0
                           :align 'center :justify 'center :bg surf2 :flex-shrink 0.0
                   (egaf-text sc :size (- base-px 3.2) :weight 'semibold
                              :color fg-mut :ellipsis nil)))))))
       items))))

(defun egfx-browser--ctx-menu-on-outside-click (target-app ev)
  "Dismiss open browser context menu when pointer press lands on TARGET-APP.
Consumes left-clicks so dismissing a menu never misfires chrome buttons,
while letting right-clicks pass through to open the new context menu."
  (when (and egfx-browser--ctx-menu-open-p
             (not (eq target-app egfx-browser--ctx-menu-app)))
    (egfx-browser--ctx-menu-egaf-close)
    (not (eq (plist-get ev :button) 'right))))

(add-hook 'egaf-outside-click-functions #'egfx-browser--ctx-menu-on-outside-click)

(defun egfx-browser--ctx-menu-resolve-pos (parent card-w card-h &optional anchor-px)
  "Resolve clamped parent-frame `(X . Y)' for menu of CARD-W x CARD-H.
Prefers ANCHOR-PX (derived from EGAF pointer coordinates), falling back
to `(mouse-pixel-position)' only when X and Y are numbers (guarding
against Windows `(frame nil . nil)' over native child HWNDs)."
  (let* ((mpos (or (and (consp anchor-px)
                        (numberp (car anchor-px))
                        (numberp (cdr anchor-px))
                        anchor-px)
                   (let ((mp (ignore-errors (mouse-pixel-position))))
                     (when (and (consp mp) (consp (cdr mp))
                                (numberp (cadr mp)) (numberp (cddr mp)))
                       (let ((mf (car mp)))
                         (if (eq mf parent)
                             (cons (cadr mp) (cddr mp))
                           (when (and (framep mf) (eq (frame-parent mf) parent))
                             (let ((fp (ignore-errors (frame-position mf))))
                               (when (consp fp)
                                 (cons (+ (car fp) (cadr mp))
                                       (+ (cdr fp) (cddr mp))))))))))))
         (fw (frame-pixel-width parent))
         (fh (frame-pixel-height parent))
         (raw-x (if (consp mpos) (car mpos) 40))
         (raw-y (if (consp mpos) (+ (cdr mpos) 4)
                  (+ (egfx-browser--shell-effective-topbar-height parent) 6)))
         (px (max 6 (min (- fw card-w 6) raw-x)))
         (py (max 6 (min (- fh card-h 6) raw-y))))
    (cons px py)))

(defun egfx-browser--ctx-menu-egaf-open (title items on-select &optional anchor-px)
  "Open floating EGAF GPU context menu with TITLE, ITEMS, and ON-SELECT callback."
  (egfx-browser--shell-hide-hover-preview)
  (egfx-browser--inline-url-close)
  (egfx-browser--ctx-menu-egaf-close)
  (let* ((win (or (egfx-browser--primary-browser-window) (selected-window)))
         (parent (if (window-live-p win) (window-frame win) (selected-frame)))
         (n (length items))
         (n-seps (cl-count-if (lambda (it) (plist-get it :separator-before)) items))
         (dp-w 242)
         (dp-h (+ 12
                  (if (and (stringp title) (not (string-empty-p title))) 29 0)
                  (* n 28)
                  (* n-seps 7)))
         (msz (egfx-browser--shell-modal-size dp-w dp-h parent))
         (card-w (car msz))
         (card-h (cdr msz))
         (toks (egfx-browser--shell-theme-tokens parent))
         (km (egfx-browser--ctx-menu-egaf-build-keymap)))
    (cond
     (egfx-browser--force-egaf-shell
      (unless (egaf-live-p egfx-browser--ctx-menu-app)
        (let ((mbuf (get-buffer-create " *egfx-browser-ctx-menu*")))
          (setq egfx-browser--ctx-menu-app
                (egaf-mount :name 'egfx-browser-ctx-menu
                            :buffer mbuf :in 'detached :backend 'mock
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :title nil :items nil :selected-idx 0)
                            :render #'egfx-browser--ctx-menu-egaf-render)))))
     (t
      (unless (and (framep egfx-browser--ctx-menu-frame)
                   (frame-live-p egfx-browser--ctx-menu-frame)
                   (eq (frame-parent egfx-browser--ctx-menu-frame) parent)
                   (egaf-live-p egfx-browser--ctx-menu-app))
        (when (egaf-live-p egfx-browser--ctx-menu-app)
          (ignore-errors (egaf-unmount egfx-browser--ctx-menu-app)))
        (let ((frame-resize-pixelwise t)
              (mbuf (get-buffer-create " *egfx-browser-ctx-menu*")))
          (setq egfx-browser--ctx-menu-frame
                (egfx-browser--popup-make-frame
                 parent :width 30 :height 10 :fringe 0
                 :bg (plist-get toks :surface-elevated)
                 :fg (plist-get toks :text)
                 :border-color (plist-get toks :border)
                 :extra-params `((no-accept-focus . t)
                                 (width . (text-pixels . ,card-w))
                                 (height . (text-pixels . ,card-h))
                                 (internal-border-width . 0)
                                 (child-frame-border-width . 0))))
          (with-current-buffer mbuf
            (setq-local mode-line-format nil
                        header-line-format nil
                        cursor-type nil))
          (set-window-buffer (frame-root-window egfx-browser--ctx-menu-frame) mbuf)
          (setq egfx-browser--ctx-menu-app
                (egaf-mount :name 'egfx-browser-ctx-menu
                            :buffer mbuf :in egfx-browser--ctx-menu-frame
                            :palette 'emacs :style-overrides toks
                            :scale (egfx-browser--shell-ui-scale-override)
                            :width card-w :height card-h
                            :state '(:rev 0 :title nil :items nil :selected-idx 0)
                            :render #'egfx-browser--ctx-menu-egaf-render))))))
    (setq egfx-browser--ctx-menu-parent parent
          egfx-browser--ctx-menu-source-window win
          egfx-browser--ctx-menu-open-p t
          egfx-browser--ctx-menu-emulation-map km
          egfx-browser--ctx-menu-emulation-alist
          (list (cons 'egfx-browser--ctx-menu-open-p km))
          emulation-mode-map-alists
          (cons 'egfx-browser--ctx-menu-emulation-alist
                (delq 'egfx-browser--ctx-menu-emulation-alist
                      emulation-mode-map-alists)))
    (egfx-browser--shell-sync-app-styles parent)
    (when (egaf-live-p egfx-browser--ctx-menu-app)
      (when-let* ((cv (egaf-canvas-of egfx-browser--ctx-menu-app)))
        (egfx-configure cv :width card-w :height card-h))
      (egaf-set-scale egfx-browser--ctx-menu-app
                         (egfx-browser--shell-ui-scale-override))
      (egaf-batch
        (egaf-set egfx-browser--ctx-menu-app :title title)
        (egaf-set egfx-browser--ctx-menu-app :items items)
        (egaf-set egfx-browser--ctx-menu-app :on-select on-select)
        (egaf-set egfx-browser--ctx-menu-app :selected-idx 0)
        (egaf-update egfx-browser--ctx-menu-app :rev #'1+)
        (egaf-refresh egfx-browser--ctx-menu-app)))
    (when (and (not egfx-browser--force-egaf-shell)
               (framep egfx-browser--ctx-menu-frame)
               (frame-live-p egfx-browser--ctx-menu-frame))
      (let* ((frame-resize-pixelwise t)
             (xy (egfx-browser--ctx-menu-resolve-pos parent card-w card-h anchor-px))
             (px (car xy))
             (py (cdr xy)))
        (set-frame-size egfx-browser--ctx-menu-frame card-w card-h t)
        (when-let* ((cv (and (egaf-live-p egfx-browser--ctx-menu-app)
                             (egaf-canvas-of egfx-browser--ctx-menu-app))))
          (egfx-configure cv :width card-w :height card-h))
        (set-frame-position egfx-browser--ctx-menu-frame px py))
      (unless (frame-visible-p egfx-browser--ctx-menu-frame)
        (make-frame-visible egfx-browser--ctx-menu-frame))
      (when (eq (selected-frame) egfx-browser--ctx-menu-frame)
        (select-frame parent))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))
    egfx-browser--ctx-menu-app))

;; ---------------------------------------------------------------------------
;; Unified EGAF GPU Command Palette (`?' / `s' / `M' / `A' / `G' / `≡')
;; Declarative Single Source of Truth + Live Quick Toggles + Keycaps + Search
;; ---------------------------------------------------------------------------

(defun egfx-browser--cmd-egaf-live-p ()
  "Return non-nil when the EGAF GPU Command Palette is visible."
  (and egfx-browser--cmd-egaf-open-p
       (egaf-live-p egfx-browser--cmd-egaf-app)))

(defun egfx-browser--cmd-egaf-close (&optional keep-scrim)
  "Hide the EGAF GPU Command Palette and restore parent bindings cleanly."
  (let ((was-open egfx-browser--cmd-egaf-open-p)
        (parent egfx-browser--cmd-egaf-parent)
        (sw egfx-browser--cmd-egaf-source-window))
    (setq egfx-browser--cmd-egaf-open-p nil
          egfx-browser--cmd-egaf-emulation-alist nil
          emulation-mode-map-alists
          (delq 'egfx-browser--cmd-egaf-emulation-alist emulation-mode-map-alists))
    (egfx-with-sync-inhibited
      (when (and (framep egfx-browser--cmd-egaf-frame)
                 (frame-live-p egfx-browser--cmd-egaf-frame)
                 (frame-visible-p egfx-browser--cmd-egaf-frame))
        (make-frame-invisible egfx-browser--cmd-egaf-frame t))
      (when (and was-open (not keep-scrim))
        (when (and (framep parent) (frame-live-p parent))
          (select-frame parent)
          (when (window-live-p sw)
            (select-window sw)))))
    (unless keep-scrim
      (egfx-browser--modal-scrim-sync))))

(defun egfx-browser--cmd-egaf-search-candidates (query &optional buf)
  "Return fuzzy-ranked command list across all views for QUERY."
  (let* ((q (string-trim (or query "")))
         (all (if (fboundp 'egfx-browser--menu-all-search-items)
                  (egfx-browser--menu-all-search-items buf)
                nil))
         (out nil))
    (dolist (it all)
      (let* ((k (or (plist-get it :key) ""))
             (lbl (or (plist-get it :label) ""))
             (sec (or (plist-get it :section) ""))
             (cmd (or (plist-get it :cmd) 'ignore))
             (hay (concat lbl " " k " " sec " " (symbol-name cmd)))
             (sc (egfx-browser--popover-fuzzy-score q hay)))
        (when sc
          (push (plist-put (copy-sequence it) :score sc) out))))
    (sort out (lambda (a b) (> (plist-get a :score) (plist-get b :score))))))

(defun egfx-browser--cmd-egaf-execute (cmd &optional keep-open)
  "Run command CMD on the target browser buffer with armed `C-u' prefix arg."
  (let* ((app egfx-browser--cmd-egaf-app)
         (pfx (and (egaf-live-p app)
                   (egaf-untracked (egaf-get app :prefix-arg))))
         (sw egfx-browser--cmd-egaf-source-window)
         (sbuf (or (and (buffer-live-p egfx-browser--cmd-egaf-source-buffer)
                        egfx-browser--cmd-egaf-source-buffer)
                   (and (window-live-p sw) (window-buffer sw))
                   (egfx-browser--active-browser-buffer))))
    (if keep-open
        (progn
          (when (buffer-live-p sbuf)
            (with-current-buffer sbuf
              (let ((current-prefix-arg pfx))
                (call-interactively cmd))))
          (when (egaf-live-p app)
            (egaf-batch
              (egaf-set app :prefix-arg nil)
              (egaf-set app :key-prefix "")
              (egaf-update app :rev #'1+))
            (egfx-browser--cmd-egaf-sync-keymap)))
      (egfx-browser--cmd-egaf-close)
      (egfx-browser--shell-call-in-browser
       (lambda ()
         (when (buffer-live-p sbuf)
           (if (window-live-p sw)
               (with-selected-window sw
                 (with-current-buffer sbuf
                   (let ((current-prefix-arg pfx))
                     (call-interactively cmd))))
             (with-current-buffer sbuf
               (let ((current-prefix-arg pfx))
                 (call-interactively cmd))))))))))

(defun egfx-browser--cmd-egaf-card-size (view search-p &optional buf parent)
  "Return scaled `(WIDTH . HEIGHT)' in pixels for Command Palette VIEW."
  (let* ((dp-w 768)
         (dp-h (cond
                (search-p 460)
                ((eq view 'main) 476)
                (t
                 (let* ((data (and (fboundp 'egfx-browser--menu-view-data)
                                   (egfx-browser--menu-view-data view buf)))
                        (cols (plist-get data :columns))
                        (max-rows (if cols
                                      (cl-loop for c in cols maximize (length (cdr c)))
                                    5)))
                   (max 248 (min 476 (+ 134 (* max-rows 27)))))))))
    (egfx-browser--shell-modal-size dp-w dp-h parent)))

(defun egfx-browser--cmd-egaf-sync-geometry (&optional view search-p)
  "Resize and re-center the live Command Palette child frame for VIEW."
  (when (and (not egfx-browser--force-egaf-shell)
             (framep egfx-browser--cmd-egaf-frame)
             (frame-live-p egfx-browser--cmd-egaf-frame)
             (egaf-live-p egfx-browser--cmd-egaf-app))
    (let* ((app egfx-browser--cmd-egaf-app)
           (v (or view (egaf-untracked (egaf-get app :view 'main))))
           (sp (if (null view)
                   (egaf-untracked (egaf-get app :search-mode))
                 search-p))
           (sz (egfx-browser--cmd-egaf-card-size
                v sp egfx-browser--cmd-egaf-source-buffer
                egfx-browser--cmd-egaf-parent))
           (cw (car sz))
           (ch (cdr sz))
           (win (if (window-live-p egfx-browser--cmd-egaf-source-window)
                    egfx-browser--cmd-egaf-source-window
                  (or (egfx-browser--primary-browser-window) (selected-window))))
           (frame-resize-pixelwise t))
      (egfx-with-sync-inhibited
        (egfx-browser--shell-sync-child-canvas-size
         egfx-browser--cmd-egaf-frame app cw ch)
        (egfx-browser--popup-center-frame egfx-browser--cmd-egaf-frame win)
        (egaf-refresh app)
        (when (egfx-browser--modal-scrim-supported-p egfx-browser--cmd-egaf-parent)
          (egfx-browser--modal-scrim-paint
           (egfx-browser--modal-scrim-ensure)
           (egfx-browser--modal-scrim-active-target))))
      (when (and (eq (frame-visible-p egfx-browser--cmd-egaf-frame) t)
                 (fboundp 'egfx-refresh))
        (egfx-refresh)))))

(defun egfx-browser--cmd-egaf-switch-view (view)
  "Switch the live EGAF Command Palette in-place to VIEW."
  (when (egaf-live-p egfx-browser--cmd-egaf-app)
    (let ((app egfx-browser--cmd-egaf-app))
      (egaf-batch
        (egaf-set app :view view)
        (egaf-set app :key-prefix "")
        (egaf-set app :search-mode nil)
        (egaf-set app :query "")
        (egaf-set app :selected-idx 0)
        (egaf-update app :rev #'1+)
        (egfx-browser--cmd-egaf-sync-geometry view nil))
      (egfx-browser--cmd-egaf-sync-keymap))))

(defun egfx-browser--cmd-egaf-enter-search ()
  "Switch the live EGAF Command Palette into live fuzzy command search."
  (when (egaf-live-p egfx-browser--cmd-egaf-app)
    (let ((app egfx-browser--cmd-egaf-app))
      (egaf-batch
        (egaf-set app :search-mode t)
        (egaf-set app :key-prefix "")
        (egaf-set app :query "")
        (egaf-set app :selected-idx 0)
        (egaf-update app :rev #'1+)
        (egfx-browser--cmd-egaf-sync-geometry
         (or (egaf-untracked (egaf-get app :view 'main)) 'main) t))
      (egaf-layout-rect app 'cmd-search-input)
      (egaf-focus app 'cmd-search-input)
      (egfx-browser--cmd-egaf-sync-keymap))))

(defun egfx-browser--cmd-egaf-exit-search ()
  "Return from command search back to direct single-key mode."
  (when (egaf-live-p egfx-browser--cmd-egaf-app)
    (let* ((app egfx-browser--cmd-egaf-app)
           (view (or (egaf-untracked (egaf-get app :view 'main)) 'main)))
      (egaf-batch
        (egaf-set app :search-mode nil)
        (egaf-set app :query "")
        (egaf-set app :selected-idx 0)
        (egaf-update app :rev #'1+)
        (egfx-browser--cmd-egaf-sync-geometry view nil))
      (egfx-browser--cmd-egaf-sync-keymap))))

(defun egfx-browser--cmd-egaf-move-search (delta)
  "Move search result cursor by DELTA rows."
  (when (egaf-live-p egfx-browser--cmd-egaf-app)
    (let* ((app egfx-browser--cmd-egaf-app)
           (q (or (egaf-untracked (egaf-get app :query "")) ""))
           (cands (egfx-browser--cmd-egaf-search-candidates
                   q egfx-browser--cmd-egaf-source-buffer))
           (n (length cands)))
      (when (> n 0)
        (let* ((cur (or (egaf-untracked (egaf-get app :selected-idx 0)) 0))
               (next (max 0 (min (1- n) (+ cur delta)))))
          (egaf-set app :selected-idx next)
          (ignore-errors
            (egaf-scroll-into-view app 'cmd-search-scroll next 33.0)))))))

(defun egfx-browser--cmd-egaf-submit-search ()
  "Execute the currently selected search command."
  (when (egaf-live-p egfx-browser--cmd-egaf-app)
    (let* ((app egfx-browser--cmd-egaf-app)
           (q (or (egaf-untracked (egaf-get app :query "")) ""))
           (cands (egfx-browser--cmd-egaf-search-candidates
                   q egfx-browser--cmd-egaf-source-buffer))
           (idx (or (egaf-untracked (egaf-get app :selected-idx 0)) 0))
           (item (and cands (nth (max 0 (min (1- (length cands)) idx)) cands))))
      (when-let* ((cmd (plist-get item :cmd)))
        (egfx-browser--cmd-egaf-execute cmd)))))

(defun egfx-browser--cmd-egaf-self-insert ()
  "Insert typed ASCII or OS IME character into `cmd-search-input'."
  (when (and egfx-browser--cmd-egaf-open-p
             (egaf-live-p egfx-browser--cmd-egaf-app)
             (characterp last-command-event)
             (>= last-command-event 32))
    (egaf-focus egfx-browser--cmd-egaf-app 'cmd-search-input)
    (egaf-editable-type egfx-browser--cmd-egaf-app 'cmd-search-input
                        (char-to-string last-command-event))))

(defun egfx-browser--cmd-egaf-edit-key (key-str)
  "Forward editing key KEY-STR into `cmd-search-input'."
  (when (and egfx-browser--cmd-egaf-open-p (egaf-live-p egfx-browser--cmd-egaf-app))
    (egaf-focus egfx-browser--cmd-egaf-app 'cmd-search-input)
    (egaf-dispatch-key egfx-browser--cmd-egaf-app key-str)))

(defun egfx-browser--cmd-egaf-prefix-continuations (items pfx)
  "Return continuation entries `(:key K2 :full-key K :label L :cmd C)' under PFX."
  (let ((out nil))
    (dolist (it items)
      (let* ((k (or (plist-get it :key) ""))
             (parts (split-string k " " t)))
        (when (and (>= (length parts) 2)
                   (string= (car parts) pfx))
          (push (list :key (mapconcat #'identity (cdr parts) " ")
                      :full-key k
                      :label (plist-get it :label)
                      :cmd (plist-get it :cmd)
                      :subview (plist-get it :subview))
                out))))
    (nreverse out)))

(defun egfx-browser--cmd-egaf-build-keymap ()
  "Build top-priority emulation keymap for the current Command Palette state."
  (let* ((app egfx-browser--cmd-egaf-app)
         (view (or (and (egaf-live-p app) (egaf-untracked (egaf-get app :view 'main))) 'main))
         (search-p (and (egaf-live-p app) (egaf-untracked (egaf-get app :search-mode))))
         (key-pfx (or (and (egaf-live-p app) (egaf-untracked (egaf-get app :key-prefix ""))) ""))
         (km (make-sparse-keymap)))
    (define-key km [down-mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let* ((pos (and (listp ev) (event-start ev)))
                         (w (and (consp pos) (posn-window pos))))
                    (unless (or (and (window-live-p w)
                                     (eq (window-frame w) egfx-browser--cmd-egaf-frame))
                                (and (window-live-p w)
                                     (egaf-buffer-editor-p (window-buffer w))))
                      (egfx-browser--cmd-egaf-close)))))
    (if search-p
        (let ((self-cmd (lambda () (interactive) (egfx-browser--cmd-egaf-self-insert))))
          (cl-loop for ch from 32 to 126 do (define-key km (vector ch) self-cmd))
          (define-key km [remap self-insert-command] self-cmd)
          (dolist (spec '(("DEL" . "DEL") ("<backspace>" . "DEL")
                          ("<delete>" . "<delete>") ("<deletechar>" . "<deletechar>")
                          ("C-d" . "C-d")
                          ("M-DEL" . "M-DEL") ("C-<backspace>" . "C-<backspace>")
                          ("<left>" . "<left>") ("C-b" . "C-b") ("M-b" . "M-b")
                          ("<right>" . "<right>") ("C-f" . "C-f") ("M-f" . "M-f")
                          ("C-a" . "C-a") ("C-e" . "C-e")
                          ("C-k" . "C-k") ("C-u" . "C-u") ("C-w" . "C-w")
                          ("C-y" . "C-y") ("s-v" . "s-v")
                          ("C-/" . "C-/") ("C-_" . "C-_") ("s-z" . "s-z")
                          ("C-c '" . "C-c '")
                          ("s-a" . "s-a")))
            (let ((k (car spec)) (fwd (cdr spec)))
              (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-edit-key fwd)))))
          (dolist (k '("<down>" "C-n"))
            (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-move-search 1))))
          (dolist (k '("<up>" "C-p"))
            (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-move-search -1))))
          (dolist (k '("<next>" "C-v"))
            (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-move-search 6))))
          (dolist (k '("<prior>" "M-v"))
            (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-move-search -6))))
          (dolist (k '("RET" "<return>"))
            (define-key km (kbd k) (lambda () (interactive) (egfx-browser--cmd-egaf-submit-search))))
          (define-key km (kbd "<escape>") (lambda () (interactive) (egfx-browser--cmd-egaf-exit-search)))
          (define-key km (kbd "C-g") (lambda () (interactive) (egfx-browser--cmd-egaf-close)))
          (define-key km [t]
                      (lambda ()
                        (interactive)
                        (when (and (characterp last-command-event)
                                   (>= last-command-event 32))
                          (egfx-browser--cmd-egaf-self-insert)))))
      ;; Direct single-key / prefix-key dispatch mode
      (let* ((data (if (fboundp 'egfx-browser--menu-view-data)
                       (egfx-browser--menu-view-data view egfx-browser--cmd-egaf-source-buffer)
                     nil))
             (items (plist-get data :all-items))
             (zoom-cmds '(egfx-browser-zoom-in egfx-browser-zoom-out egfx-browser-zoom-reset)))
        (define-key km (kbd "C-u")
                    (lambda ()
                      (interactive)
                      (when (egaf-live-p egfx-browser--cmd-egaf-app)
                        (let ((cur (egaf-untracked (egaf-get egfx-browser--cmd-egaf-app :prefix-arg))))
                          (egaf-set egfx-browser--cmd-egaf-app :prefix-arg (if cur nil '(4)))))))
        (define-key km (kbd "C-g") (lambda () (interactive) (egfx-browser--cmd-egaf-close)))
        (define-key km (kbd "?") (lambda () (interactive) (egfx-browser--cmd-egaf-close)))
        (cond
         ((not (string-empty-p key-pfx))
          (define-key km (kbd "<escape>")
                      (lambda ()
                        (interactive)
                        (when (egaf-live-p egfx-browser--cmd-egaf-app)
                          (egaf-set egfx-browser--cmd-egaf-app :key-prefix "")
                          (egfx-browser--cmd-egaf-sync-keymap))))
          (dolist (bk '("DEL" "<backspace>"))
            (define-key km (kbd bk)
                        (lambda ()
                          (interactive)
                          (when (egaf-live-p egfx-browser--cmd-egaf-app)
                            (egaf-set egfx-browser--cmd-egaf-app :key-prefix "")
                            (egfx-browser--cmd-egaf-sync-keymap)))))
          (dolist (cit (egfx-browser--cmd-egaf-prefix-continuations items key-pfx))
            (let* ((k2 (plist-get cit :key))
                   (cmd (plist-get cit :cmd))
                   (sv (plist-get cit :subview))
                   (vec (ignore-errors (kbd k2))))
              (when (and vec (> (length vec) 0))
                (define-key km vec
                            (lambda ()
                              (interactive)
                              (if sv
                                  (egfx-browser--cmd-egaf-switch-view sv)
                                (egfx-browser--cmd-egaf-execute cmd (memq cmd zoom-cmds)))))))))
         (t
          (define-key km (kbd "<escape>") (lambda () (interactive) (egfx-browser--cmd-egaf-close)))
          (dolist (sk '("SPC" "C-s"))
            (define-key km (kbd sk) (lambda () (interactive) (egfx-browser--cmd-egaf-enter-search))))
          (when (not (eq view 'main))
            (dolist (bk '("DEL" "<backspace>"))
              (define-key km (kbd bk)
                          (lambda () (interactive) (egfx-browser--cmd-egaf-switch-view 'main)))))
          (let ((bound-prefixes (make-hash-table :test #'equal)))
            (dolist (it items)
              (let* ((k (or (plist-get it :key) ""))
                     (parts (split-string k " " t))
                     (cmd (plist-get it :cmd))
                     (sv (plist-get it :subview)))
                (cond
                 ((= (length parts) 1)
                  (let ((vec (ignore-errors (kbd k))))
                    (when (and vec (> (length vec) 0))
                      (define-key km vec
                                  (lambda ()
                                    (interactive)
                                    (if sv
                                        (egfx-browser--cmd-egaf-switch-view sv)
                                      (egfx-browser--cmd-egaf-execute cmd (memq cmd zoom-cmds))))))))
                 ((>= (length parts) 2)
                  (let ((p1 (car parts)))
                    (unless (gethash p1 bound-prefixes)
                      (puthash p1 t bound-prefixes)
                      (let ((vec (ignore-errors (kbd p1))))
                        (when (and vec (> (length vec) 0))
                          (define-key km vec
                                      (lambda ()
                                        (interactive)
                                        (when (egaf-live-p egfx-browser--cmd-egaf-app)
                                          (egaf-set egfx-browser--cmd-egaf-app :key-prefix p1)
                                          (egfx-browser--cmd-egaf-sync-keymap)))))))))))))))))
    km))

(defun egfx-browser--cmd-egaf-sync-keymap ()
  "Rebuild and install top-priority Command Palette emulation map."
  (when egfx-browser--cmd-egaf-open-p
    (let ((km (egfx-browser--cmd-egaf-build-keymap)))
      (setq egfx-browser--cmd-egaf-emulation-map km
            egfx-browser--cmd-egaf-emulation-alist
            (list (cons 'egfx-browser--cmd-egaf-open-p km))
            emulation-mode-map-alists
            (cons 'egfx-browser--cmd-egaf-emulation-alist
                  (delq 'egfx-browser--cmd-egaf-emulation-alist emulation-mode-map-alists))))))

(defun egfx-browser--cmd-egaf-render (app st _vw _vh)
  "Render architectural EGAF GPU Command Palette on APP with host theme ST."
  (let* ((_rev (egaf-get app :rev 0))
         (view (or (egaf-get app :view) 'main))
         (pfx-arg (egaf-get app :prefix-arg))
         (key-pfx (or (egaf-get app :key-prefix) ""))
         (search-p (egaf-get app :search-mode))
         (query (or (egaf-get app :query) ""))
         (raw-idx (or (egaf-get app :selected-idx) 0))
         (base-px (float (or (egaf-style-get st :shell-base-px) 13.5)))
         (surf (egaf-style-get st :surface-chrome))
         (elev (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (in-bg (egaf-style-get st :input-bg))
         (hov (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (acc (egaf-style-get st :accent))
         (ok (egaf-style-get st :success))
         (warn (egaf-style-get st :warning))
         (data (if (fboundp 'egfx-browser--menu-view-data)
                   (egfx-browser--menu-view-data view egfx-browser--cmd-egaf-source-buffer)
                 nil))
         (title (or (plist-get data :title) "Command Palette"))
         (subtitle (or (plist-get data :subtitle) ""))
         (toggles (plist-get data :toggles))
         (columns (plist-get data :columns))
         (submenus (plist-get data :submenus))
         (all-items (plist-get data :all-items))
         (conts (unless (string-empty-p key-pfx)
                  (egfx-browser--cmd-egaf-prefix-continuations all-items key-pfx)))
         (zoom-cmds '(egfx-browser-zoom-in egfx-browser-zoom-out egfx-browser-zoom-reset)))
    (cl-labels
        ((render-keycap (k &optional active-p)
           (egaf-box :height 20.0 :min-width 22.0 :padding '(0 5) :radius 3.0
                     :align 'center :justify 'center :flex-shrink 0.0
                     :bg (if active-p (egaf-color-alpha acc 0.22) surf2)
                     :border (list 1.0 (if active-p (egaf-color-alpha acc 0.55) bdr-sub))
             (egaf-text (or k "") :size (- base-px 2.5) :weight 'bold
                        :color (if active-p acc fg) :ellipsis nil)))
         (tone-color (tone)
           (pcase tone ('ok ok) ('warn warn) ('accent acc) (_ fg-mut)))
         (render-action-row (it idx-key)
           (let ((k (plist-get it :key))
                 (lbl (plist-get it :label))
                 (hint (plist-get it :hint))
                 (cmd (plist-get it :cmd))
                 (sv (plist-get it :subview)))
             (egaf-hstack
              :key idx-key :id idx-key
              :width 'fill :height 25.0 :padding '(0 5) :gap 7.0 :radius 3.0
              :align 'center :overflow 'hidden :cursor 'pointer
              :hover (list :bg hov)
              :on-click (lambda (_e)
                          (if sv
                              (egfx-browser--cmd-egaf-switch-view sv)
                            (egfx-browser--cmd-egaf-execute cmd (memq cmd zoom-cmds))))
              (render-keycap k (and (not (string-empty-p key-pfx))
                                    (string-prefix-p (concat key-pfx " ") (or k ""))))
              (egaf-text lbl :size (- base-px 1.2) :color fg-sec
                         :flex 1.0 :ellipsis t)
              (when (and (stringp hint) (not (string-empty-p hint)))
                (egaf-text hint :size (- base-px 3.0)
                           :weight (if (string= hint "ON") 'bold 'normal)
                           :color (if (string= hint "ON") ok fg-mut)
                           :flex-shrink 0.0 :ellipsis nil))))))
      (egaf-vstack :width 'fill :height 'fill :bg surf
                   :border (list 1.0 (or (egaf-style-get st :border-modal) bdr)) :radius 6.0
        ;; Row 1: Architectural Header Bar (Breadcrumb / Search Input / C-u pill / Close)
        (egaf-hstack :width 'fill :height 42.0 :padding '(0 12) :gap 8.0 :align 'center
                     :border-bottom (list 1.0 bdr-sub)
          (if search-p
              (list
               (egaf-ui-search-bar
                :bind :query :id 'cmd-search :input-id 'cmd-search-input
                :keycap nil :height 28.0 :radius 3.0 :flex 1.0
                :placeholder "Filter all 65+ browser commands (key, name, or section)…"
                :on-change (lambda (_val) (egaf-set app :selected-idx 0))
                :on-submit (lambda (_val) (egfx-browser--cmd-egaf-submit-search)))
               (egaf-box :id 'cmd-btn-exit-search :height 24.0 :padding '(0 8) :radius 3.0
                         :align 'center :justify 'center :cursor 'pointer
                         :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                         :on-click (lambda (_e) (egfx-browser--cmd-egaf-exit-search))
                 (egaf-text "ESC Keys" :size (- base-px 2.5) :color fg-sec :ellipsis nil)))
            (list
             (when (not (eq view 'main))
               (egaf-box :id 'cmd-btn-back :height 24.0 :padding '(0 8) :radius 3.0
                         :align 'center :justify 'center :cursor 'pointer :flex-shrink 0.0
                         :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                         :on-click (lambda (_e) (egfx-browser--cmd-egaf-switch-view 'main))
                 (egaf-text "← Back" :size (- base-px 2.0) :weight 'semibold :color fg-sec :ellipsis nil)))
             (egaf-text title :size (+ base-px 0.5) :weight 'bold :color fg :flex-shrink 0.0 :ellipsis nil)
             (unless (string-empty-p subtitle)
               (egaf-text (concat "· " subtitle) :size (- base-px 1.8) :color fg-mut
                          :flex 1.0 :ellipsis t))
             (when (string-empty-p subtitle)
               (egaf-spacer))
             (when pfx-arg
               (egaf-box :id 'cmd-pfx-pill :height 22.0 :padding '(0 7) :radius 3.0
                         :align 'center :justify 'center :flex-shrink 0.0
                         :bg (egaf-color-alpha warn 0.22)
                         :border (list 1.0 (egaf-color-alpha warn 0.55))
                 (egaf-text "C-u" :size (- base-px 2.0) :weight 'bold :color warn :ellipsis nil)))
             (egaf-hstack :id 'cmd-btn-search :height 26.0 :padding '(0 9) :gap 6.0
                          :radius 3.0 :align 'center :cursor 'pointer :flex-shrink 0.0
                          :bg in-bg :border (list 1.0 bdr-sub) :hover (list :bg hov)
                          :on-click (lambda (_e) (egfx-browser--cmd-egaf-enter-search))
               (egfx-browser--vec-search fg-mut 12.5)
               (egaf-text "Search commands…" :size (- base-px 2.0) :color fg-mut :ellipsis nil)
               (egaf-box :height 17.0 :padding '(0 4) :radius 2.0 :align 'center :justify 'center
                         :bg surf2
                 (egaf-text "SPC" :size (- base-px 3.2) :weight 'semibold :color fg-mut :ellipsis nil)))
             (egfx-browser--shell-icon-btn
              'cmd-btn-close (egfx-browser--vec-stop fg-sec 13.0)
              :style st :size 26.0
              :on-click (lambda (_e) (egfx-browser--cmd-egaf-close))))))
        ;; Optional Live Multi-Key Prefix Continuation Strip (e.g., `y -> f / s / o / m / l')
        (when (and (not search-p) conts)
          (egaf-hstack :id 'cmd-prefix-strip :width 'fill :padding '(6 12) :gap 8.0
                       :align 'center :wrap t
                       :bg (egaf-color-alpha acc 0.12)
                       :border-bottom (list 1.0 (egaf-color-alpha acc 0.35))
            (egaf-text (format "Prefix %s ›" key-pfx) :size (- base-px 1.8) :weight 'bold
                       :color acc :flex-shrink 0.0 :ellipsis nil)
            (mapcar
             (lambda (cit)
               (let ((k2 (plist-get cit :key))
                     (lbl (plist-get cit :label))
                     (cmd (plist-get cit :cmd)))
                 (egaf-hstack :height 24.0 :padding '(0 6) :gap 5.0 :radius 3.0
                              :align 'center :cursor 'pointer :bg elev
                              :border (list 1.0 bdr-sub) :hover (list :bg hov)
                              :on-click (lambda (_e) (egfx-browser--cmd-egaf-execute cmd))
                   (render-keycap k2 t)
                   (egaf-text lbl :size (- base-px 2.0) :color fg :ellipsis nil))))
             conts)))
        ;; Body: Either Live Search Results OR Quick Toggles + Keycap Columns
        (if search-p
            (let* ((cands (egfx-browser--cmd-egaf-search-candidates
                           query egfx-browser--cmd-egaf-source-buffer))
                   (n (length cands))
                   (sel-idx (if (> n 0) (max 0 (min (1- n) raw-idx)) 0)))
              (egaf-scroll :scroll-id 'cmd-search-scroll :flex 1.0 :width 'fill :padding '(8 12)
                           :virtual-items cands
                           :item-height 33.0
                           :overscan 4
                           :empty-node
                           (egaf-vstack :width 'fill :height 180.0 :align 'center :justify 'center
                             (egaf-text "No matching commands" :size base-px :color fg-mut))
                           :render-item
                           (lambda (cit ri)
                             (let ((is-sel (= ri sel-idx))
                                   (cmd (plist-get cit :cmd))
                                   (rid (intern (format "cmd-res-%d" ri))))
                               (egaf-box :key rid :width 'fill :height 33.0 :padding '(1.5 0)
                                 (egaf-hstack :id rid :width 'fill :height 30.0
                                              :padding '(0 8) :gap 8.0 :radius 3.0 :align 'center
                                              :cursor 'pointer
                                              :bg (if is-sel elev 'transparent)
                                              :border (list 1.0 (if is-sel bdr 'transparent))
                                              :hover (unless is-sel (list :bg hov))
                                              :on-pointer-enter (lambda (_e)
                                                                  (unless (= ri sel-idx)
                                                                    (egaf-set app :selected-idx ri)))
                                              :on-click (lambda (_e) (egfx-browser--cmd-egaf-execute cmd))
                                   (egaf-box :height 18.0 :min-width 52.0 :padding '(0 5) :radius 2.0
                                             :align 'center :justify 'center :bg surf2 :flex-shrink 0.0
                                     (egaf-text (plist-get cit :section) :size (- base-px 3.2)
                                                :weight 'semibold :color fg-mut :ellipsis nil))
                                   (render-keycap (plist-get cit :key) is-sel)
                                   (egaf-text (plist-get cit :label) :size (- base-px 1.0)
                                              :weight (if is-sel 'semibold 'normal)
                                              :color (if is-sel fg fg-sec) :flex 1.0 :ellipsis t)
                                   (egaf-text (symbol-name cmd) :size (- base-px 3.0)
                                              :color fg-mut :flex-shrink 0.0 :ellipsis t)))))))
          (list
           ;; Main View Row 2: Live Page Quick Toggles Strip
           (when (and (eq view 'main) toggles)
             (egaf-hstack :id 'cmd-quick-toggles :width 'fill :padding '(10 12 4 12) :gap 6.0
                          :align 'center
               (mapcar
                (lambda (tg)
                  (let ((tid (plist-get tg :id))
                        (kind (plist-get tg :kind))
                        (act (plist-get tg :active))
                        (tcol (tone-color (plist-get tg :tone))))
                    (if (eq kind 'zoom)
                        (egaf-vstack :key tid :id tid :flex 1.15 :height 46.0
                                     :padding '(5 8) :gap 3.0 :radius 4.0 :justify 'center
                                     :bg elev :border (list 1.0 (if act (egaf-color-alpha acc 0.45) bdr-sub))
                          (egaf-hstack :width 'fill :justify 'between :align 'center
                            (egaf-text "Zoom" :size (- base-px 2.2) :color fg-mut :ellipsis nil)
                            (egaf-text (plist-get tg :state) :size (- base-px 2.0) :weight 'bold
                                       :color (if act acc fg-sec) :ellipsis nil))
                          (egaf-hstack :width 'fill :gap 4.0 :align 'center
                            (egaf-box :id 'cmd-zoom-out :flex 1.0 :height 18.0 :radius 3.0
                                      :align 'center :justify 'center :cursor 'pointer
                                      :bg surf2 :hover (list :bg hov)
                                      :on-click (lambda (_e)
                                                  (egfx-browser--cmd-egaf-execute
                                                   'egfx-browser-zoom-out t))
                              (egaf-text (plist-get tg :key-out) :size (- base-px 2.2)
                                         :weight 'bold :color fg-sec :ellipsis nil))
                            (egaf-box :id 'cmd-zoom-reset :flex 1.0 :height 18.0 :radius 3.0
                                      :align 'center :justify 'center :cursor 'pointer
                                      :bg surf2 :hover (list :bg hov)
                                      :on-click (lambda (_e)
                                                  (egfx-browser--cmd-egaf-execute
                                                   'egfx-browser-zoom-reset t))
                              (egaf-text (plist-get tg :key-reset) :size (- base-px 2.2)
                                         :weight 'bold :color fg-sec :ellipsis nil))
                            (egaf-box :id 'cmd-zoom-in :flex 1.0 :height 18.0 :radius 3.0
                                      :align 'center :justify 'center :cursor 'pointer
                                      :bg surf2 :hover (list :bg hov)
                                      :on-click (lambda (_e)
                                                  (egfx-browser--cmd-egaf-execute
                                                   'egfx-browser-zoom-in t))
                              (egaf-text (plist-get tg :key-in) :size (- base-px 2.2)
                                         :weight 'bold :color fg-sec :ellipsis nil))))
                      (let ((cmd (plist-get tg :cmd)))
                        (egaf-vstack :key tid :id tid :flex 1.0 :height 46.0
                                     :padding '(5 8) :gap 3.0 :radius 4.0 :justify 'center
                                     :cursor 'pointer
                                     :bg elev
                                     :border (list 1.0 (if act (egaf-color-alpha tcol 0.45) bdr-sub))
                                     :hover (list :bg hov)
                                     :on-click (lambda (_e) (egfx-browser--cmd-egaf-execute cmd))
                          (egaf-hstack :width 'fill :justify 'between :align 'center
                            (render-keycap (plist-get tg :key) act)
                            (egaf-box :width 6.0 :height 6.0 :radius 99.0
                                      :bg (if act tcol bdr)))
                          (egaf-hstack :width 'fill :justify 'between :align 'center :gap 4.0
                            (egaf-text (plist-get tg :label) :size (- base-px 2.0)
                                       :color fg-sec :ellipsis t)
                            (egaf-text (plist-get tg :state) :size (- base-px 2.4)
                                       :weight (if act 'semibold 'normal)
                                       :color (if act tcol fg-mut) :flex-shrink 0.0 :ellipsis nil)))))))
                toggles)))
           ;; Row 3: Clean Multi-Column Keycap Action Grid
           (egaf-scroll :scroll-id 'cmd-body-scroll :flex 1.0 :width 'fill :padding '(6 12 8 12)
             (egaf-hstack :width 'fill :gap 10.0 :align 'start
               (let ((ci -1))
                 (mapcar
                  (lambda (col)
                    (setq ci (1+ ci))
                    (let ((ctitle (car col))
                          (citems (cdr col))
                          (ii -1))
                      (egaf-vstack :key (intern (format "cmd-col-%d" ci))
                                   :flex 1.0 :padding '(8 8) :gap 2.0 :radius 4.0
                                   :bg elev :border (list 1.0 bdr-sub)
                        (egaf-text (upcase ctitle) :size (- base-px 3.2) :weight 'semibold
                                   :color fg-mut :margin '(0 0 4 4) :ellipsis t)
                        (mapcar
                         (lambda (it)
                           (setq ii (1+ ii))
                           (render-action-row it (intern (format "cmd-it-%d-%d" ci ii))))
                         citems))))
                  columns))))
           ;; Row 4 (Main View): 4 Crisp Sub-Workspace Dock Cards
           (when (and (eq view 'main) submenus)
             (egaf-hstack :id 'cmd-submenus :width 'fill :padding '(0 12 8 12) :gap 6.0 :align 'center
               (mapcar
                (lambda (sm)
                  (let ((sv (plist-get sm :subview))
                        (badge (plist-get sm :badge))
                        (sid (intern (format "cmd-sub-%s" (plist-get sm :subview)))))
                    (egaf-hstack :key sid :id sid :flex 1.0 :height 36.0 :padding '(0 8)
                                 :gap 6.0 :radius 4.0 :align 'center :cursor 'pointer
                                 :bg elev :border (list 1.0 bdr-sub) :hover (list :bg hov)
                                 :on-click (lambda (_e) (egfx-browser--cmd-egaf-switch-view sv))
                      (render-keycap (plist-get sm :key))
                      (egaf-vstack :flex 1.0 :gap 0.0 :overflow 'hidden
                        (egaf-text (plist-get sm :label) :size (- base-px 1.6)
                                   :weight 'semibold :color fg :ellipsis t)
                        (when (and (stringp badge) (not (string-empty-p badge)))
                          (egaf-text badge :size (- base-px 3.2) :color fg-mut :ellipsis t)))
                      (egaf-text "›" :size base-px :color fg-mut :flex-shrink 0.0 :ellipsis nil))))
                submenus)))))
        ;; Footer Hint Bar
        (egaf-hstack :width 'fill :height 26.0 :padding '(0 12) :gap 12.0 :align 'center
                     :border-top (list 1.0 bdr-sub)
          (egaf-text
           (cond
            (search-p "↑/↓ Select  ·  RET Execute  ·  ESC Keys  ·  C-g Close")
            ((not (string-empty-p key-pfx))
             (format "Press 2nd key after `%s'  ·  DEL/ESC Cancel prefix" key-pfx))
            ((not (eq view 'main))
             "Press key or click  ·  DEL Back to Main  ·  SPC Search all  ·  C-u Prefix  ·  ESC Close")
            (t
             "Press key or click  ·  SPC / C-s Search all 65+ commands  ·  C-u Prefix  ·  ESC Close"))
           :size (- base-px 3.0) :color fg-mut :ellipsis t))))))

(defun egfx-browser--cmd-egaf-open (&optional view)
  "Open or switch the unified EGAF GPU Command Palette on VIEW."
  (let ((target (or view 'main)))
    (cond
     ((and egfx-browser--cmd-egaf-open-p
           (egaf-live-p egfx-browser--cmd-egaf-app)
           (eq (egaf-untracked (egaf-get egfx-browser--cmd-egaf-app :view 'main)) target)
           (eq target 'main))
      (egfx-browser--cmd-egaf-close)
      nil)
     ((and egfx-browser--cmd-egaf-open-p (egaf-live-p egfx-browser--cmd-egaf-app))
      (egfx-browser--cmd-egaf-switch-view target)
      egfx-browser--cmd-egaf-app)
     (t
      (egfx-browser--shell-hide-hover-preview)
      (egfx-browser--inline-url-close)
      (egfx-browser--ctx-menu-egaf-close)
      (egfx-browser--find-egaf-close)
      (egfx-browser--omni-close t)
      (egfx-browser--info-egaf-close t)
      (egfx-browser--toast-egaf-close)
      (let* ((win (or (egfx-browser--primary-browser-window) (selected-window)))
             (sbuf (cond
                    ((derived-mode-p 'egfx-browser-mode) (current-buffer))
                    ((window-live-p win) (window-buffer win))
                    (t (egfx-browser--active-browser-buffer))))
             (parent (if (window-live-p win) (window-frame win) (selected-frame)))
             (sz (egfx-browser--cmd-egaf-card-size target nil sbuf parent))
             (card-w (car sz))
             (card-h (cdr sz))
             (toks (egfx-browser--shell-theme-tokens parent)))
        (when (and (buffer-live-p sbuf)
                   (with-current-buffer sbuf
                     (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)))
          (with-current-buffer sbuf (egfx-browser-focus-emacs)))
        (cond
         (egfx-browser--force-egaf-shell
          (unless (egaf-live-p egfx-browser--cmd-egaf-app)
            (let ((cbuf (get-buffer-create " *egfx-browser-cmd-egaf*")))
              (setq egfx-browser--cmd-egaf-app
                    (egaf-mount :name 'egfx-browser-cmd
                                :buffer cbuf :in 'detached :backend 'mock
                                :palette 'emacs :style-overrides toks
                                :scale (egfx-browser--shell-ui-scale-override)
                                :width card-w :height card-h
                                :state '(:rev 0 :view main :prefix-arg nil
                                              :key-prefix "" :search-mode nil
                                              :query "" :selected-idx 0)
                                :render #'egfx-browser--cmd-egaf-render)))))
         (t
          (unless (and (framep egfx-browser--cmd-egaf-frame)
                       (frame-live-p egfx-browser--cmd-egaf-frame)
                       (eq (frame-parent egfx-browser--cmd-egaf-frame) parent)
                       (egaf-live-p egfx-browser--cmd-egaf-app))
            (when (egaf-live-p egfx-browser--cmd-egaf-app)
              (ignore-errors (egaf-unmount egfx-browser--cmd-egaf-app)))
            (let ((frame-resize-pixelwise t)
                  (cbuf (get-buffer-create " *egfx-browser-cmd-egaf*")))
              (setq egfx-browser--cmd-egaf-frame
                    (egfx-browser--popup-make-frame
                     parent :width 92 :height 28 :fringe 0
                     :bg (plist-get toks :surface-chrome)
                     :fg (plist-get toks :text)
                     :border-color (plist-get toks :border)
                     :extra-params `((no-accept-focus . t)
                                     (width . (text-pixels . ,card-w))
                                     (height . (text-pixels . ,card-h))
                                     (internal-border-width . 0)
                                     (child-frame-border-width . 0))))
              (with-current-buffer cbuf
                (setq-local mode-line-format nil
                            header-line-format nil
                            cursor-type nil))
              (set-window-buffer (frame-root-window egfx-browser--cmd-egaf-frame) cbuf)
              (setq egfx-browser--cmd-egaf-app
                    (egaf-mount :name 'egfx-browser-cmd
                                :buffer cbuf :in egfx-browser--cmd-egaf-frame
                                :palette 'emacs :style-overrides toks
                                :scale (egfx-browser--shell-ui-scale-override)
                                :width card-w :height card-h
                                :state '(:rev 0 :view main :prefix-arg nil
                                              :key-prefix "" :search-mode nil
                                              :query "" :selected-idx 0)
                                :render #'egfx-browser--cmd-egaf-render))))))
        (setq egfx-browser--cmd-egaf-parent parent
              egfx-browser--cmd-egaf-source-window win
              egfx-browser--cmd-egaf-source-buffer sbuf
              egfx-browser--cmd-egaf-open-p t)
        (when (egaf-live-p egfx-browser--cmd-egaf-app)
          (when-let* ((cv (egaf-canvas-of egfx-browser--cmd-egaf-app)))
            (egfx-configure cv :width card-w :height card-h))
          (egaf-set-scale egfx-browser--cmd-egaf-app
                             (egfx-browser--shell-ui-scale-override)))
        (egfx-browser--shell-sync-app-styles parent)
        (if (or egfx-browser--force-egaf-shell
                (not (and (framep egfx-browser--cmd-egaf-frame)
                          (frame-live-p egfx-browser--cmd-egaf-frame))))
            (progn
              (egaf-batch
                (egaf-set egfx-browser--cmd-egaf-app :view target)
                (egaf-set egfx-browser--cmd-egaf-app :prefix-arg nil)
                (egaf-set egfx-browser--cmd-egaf-app :key-prefix "")
                (egaf-set egfx-browser--cmd-egaf-app :search-mode nil)
                (egaf-set egfx-browser--cmd-egaf-app :query "")
                (egaf-set egfx-browser--cmd-egaf-app :selected-idx 0)
                (egaf-update egfx-browser--cmd-egaf-app :rev #'1+)
                (egaf-refresh egfx-browser--cmd-egaf-app))
              (egfx-browser--modal-scrim-sync))
          (egfx-with-sync-inhibited
            (egaf-batch
              (egaf-set egfx-browser--cmd-egaf-app :view target)
              (egaf-set egfx-browser--cmd-egaf-app :prefix-arg nil)
              (egaf-set egfx-browser--cmd-egaf-app :key-prefix "")
              (egaf-set egfx-browser--cmd-egaf-app :search-mode nil)
              (egaf-set egfx-browser--cmd-egaf-app :query "")
              (egaf-set egfx-browser--cmd-egaf-app :selected-idx 0)
              (egaf-update egfx-browser--cmd-egaf-app :rev #'1+)
              (egfx-browser--cmd-egaf-sync-geometry target nil))
            (make-frame-visible egfx-browser--cmd-egaf-frame)
            (when (egfx-browser--modal-scrim-supported-p parent)
              (egfx-browser--modal-scrim-paint
               (egfx-browser--modal-scrim-ensure)
               (egfx-browser--modal-scrim-active-target)))
            (egfx-browser--modal-enforce-closed-frames)
            (select-frame parent)
            (when (window-live-p win) (select-window win)))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh)))
        (egfx-browser--cmd-egaf-sync-keymap)
        egfx-browser--cmd-egaf-app)))))

(provide 'egfx-browser-shell)
;;; egfx-browser-shell.el ends here
