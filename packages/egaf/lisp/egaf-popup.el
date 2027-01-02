;;; egaf-popup.el --- Floating child-frame surface host & IME input proxy for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reusable, domain-agnostic floating `child-frame' surface host for EGAF:
;; - Hide-and-reuse `child-frame' + `egaf-app' pool keyed by `(parent . name)'
;;   for sub-frame warm open (< 16 ms) with zero layout disruption.
;; - Non-focus-stealing `child-frame' (`no-accept-focus') paired with a
;;   re-entrant top-priority `emulation-mode-map-alists' stack so the parent
;;   Emacs frame retains rock-solid OS keyboard & CJK IME focus across macOS,
;;   Linux, and Windows, ahead of modal modes (Evil, Meow, AutoModal).
;; - Placement engine (`center', `top-center', `at-point', `top-right') with
;;   pixel clamping, automatic host-theme synchronization, tooltip draining,
;;   and `egfx-refresh' occlusion hole coordination.
;; - Both non-blocking (`egaf-popup-open') and synchronous re-entrant blocking
;;   (`egaf-popup-read' / `egaf-popup-finish' / `egaf-popup-abort') lifecycles.
;; - First-class headless / `'mock' backend support for deterministic ERT tests.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-runtime)

(defvar tooltip-help-message)

(cl-defstruct (egaf-popup (:constructor egaf--popup-make))
  "Handle representing a pooled floating EGAF `child-frame' popup."
  name
  parent-frame
  source-window
  frame
  buffer
  app
  open-p
  suspended-p
  width
  height
  placement
  margin
  top-ratio
  palette
  aesthetic
  typography
  style-overrides
  input-id
  emulation-map
  modeless
  (close-on-outside-click t)
  on-outside-click
  scrim-app
  on-close
  read-tag
  read-result
  read-aborted)

(defvar egaf--popup-pool (make-hash-table :test #'equal)
  "Pool mapping `(PARENT-FRAME . NAME)' to reusable `egaf-popup' handles.")

(defvar egaf--popup-stack nil
  "LIFO stack of currently open `egaf-popup' handles (topmost first).")

(defvar egaf--popup-active-p nil
  "Non-nil while at least one `egaf-popup' is open and intercepting keys.")

(defvar egaf--popup-emulation-alist nil
  "Top-priority `emulation-mode-map-alists' cell for the active `egaf-popup'.")

(defvar egaf--popup-tooltip-timer nil
  "Short follow-up timer clearing any queued `HELP_EVENT' tooltip on close.")

(defvar egaf--popup-prewarm-timer nil
  "Idle timer pre-allocating one hidden spare `child-frame' popup on GUI frames.")

(defvar egaf--popup-minibuffer-restore-timer nil
  "Zero-delay timer restoring modal `egaf-popup' frames after minibuffer exit.")

(defvar egaf--popup-in-position-frame nil
  "Non-nil while `egaf--popup-position-frame' is programmatically sizing a frame.")

(defvar egaf--popup-resize-specs (make-hash-table :test #'eq :weakness 'key)
  "Weak table mapping resizable `egaf-popup' handles to perimeter resize specs.")

(defvar egaf--popup-remote-meta (make-hash-table :test #'eq :weakness 'key)
  "Weak table mapping remote-hosted `egaf-popup' handles to viewport geometry.")

(defvar egaf--popup-remote-session-fn nil
  "Optional zero-arg fn returning `(SESSION VW VH)' when inside a remote view.")

(defvar egaf--popup-remote-lifecycle-fn nil
  "Optional `(lambda (action popup &rest args))' syncing remote popup surfaces.")

(defvar egaf--popup-remote-live-fn nil
  "Optional `(lambda (popup) -> bool)' testing whether remote session is live.")

(defsubst egaf--popup-remote-session (popup)
  "Return remote session ID owning POPUP, or nil for local desktop/mock popups."
  (and (egaf-popup-p popup)
       (plist-get (gethash popup egaf--popup-remote-meta) :session)))

(defun egaf-popup-position (popup)
  "Return current `(X . Y)' coordinates of POPUP on its host frame or viewport."
  (cond
   ((not (egaf-popup-p popup)) '(0 . 0))
   ((egaf--popup-remote-session popup)
    (let ((m (gethash popup egaf--popup-remote-meta)))
      (cons (round (or (plist-get m :x) 0))
            (round (or (plist-get m :y) 0)))))
   ((and (framep (egaf-popup-frame popup))
         (frame-live-p (egaf-popup-frame popup)))
    (frame-position (egaf-popup-frame popup)))
   ((and (consp (egaf-popup-placement popup))
         (numberp (car (egaf-popup-placement popup)))
         (numberp (cdr (egaf-popup-placement popup))))
    (egaf-popup-placement popup))
   (t '(0 . 0))))

(defalias 'egaf--popup-position #'egaf-popup-position)

(defun egaf--popup-compute-box-geometry (vw vh width height placement margin top-ratio)
  "Compute clamped `(X Y W H)' in 1x logical `dp' inside viewport `VW x VH'."
  (let* ((pw (max 240 (round (or vw 1280))))
         (ph (max 180 (round (or vh 800))))
         (pad (max 4 (round (or margin 12))))
         (min-w (min pw 200))
         (min-h (min ph 120))
         (w (max min-w (min (round (float (or width 640))) (max min-w (- pw (* 2 pad))))))
         (h (max min-h (min (round (float (or height 420))) (max min-h (- ph (* 2 pad))))))
         (raw-x 0)
         (raw-y 0))
    (pcase placement
      (`(,(and (pred numberp) cx) . ,(and (pred numberp) cy))
       (setq raw-x cx raw-y cy))
      ('top-center
       (setq raw-x (/ (- pw w) 2)
             raw-y (round (* (float ph) (or top-ratio 0.16)))))
      ('top-right
       (setq raw-x (- pw w pad)
             raw-y pad))
      ('top-left
       (setq raw-x pad
             raw-y pad))
      ('bottom-right
       (setq raw-x (- pw w pad)
             raw-y (- ph h pad)))
      ('bottom-left
       (setq raw-x pad
             raw-y (- ph h pad)))
      (_
       (setq raw-x (/ (- pw w) 2)
             raw-y (/ (- ph h) 2))))
    (let* ((clamp-pad (if (consp placement) 4 pad))
           (x (max clamp-pad (min (max clamp-pad (- pw w clamp-pad)) (round raw-x))))
           (y (max clamp-pad (min (max clamp-pad (- ph h clamp-pad)) (round raw-y)))))
      (list x y w h))))

(defconst egaf--popup-default-edit-keys
  '(("DEL" . "DEL")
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
    ("s-x" . "s-x")
    ("s-c" . "s-c")
    ("C-y" . "C-y")
    ("s-v" . "s-v")
    ("s-a" . "s-a")
    ("C-x h" . "C-x h"))
  "Standard Emacs editing keys forwarded to a popup's focused `:input-id'.")

;;;; Public Inspection Helpers

(defun egaf-popup-live-p (popup)
  "Return non-nil when POPUP is an open, live `egaf-popup'."
  (and (egaf-popup-p popup)
       (egaf-popup-open-p popup)
       (egaf-live-p (egaf-popup-app popup))))

(defun egaf-popup-active ()
  "Return the topmost open modal `egaf-popup' in the active session, or nil."
  (cl-find-if (lambda (p)
                (and (egaf-popup-live-p p)
                     (not (egaf-popup-modeless p))
                     (equal (egaf--popup-remote-session p)
                            egaf--active-remote-session)))
              egaf--popup-stack))

(defun egaf-popup-dismiss-outside (&optional target-app event)
  "Dismiss active `egaf-popup' when a pointer press lands on TARGET-APP.
Returns non-nil if an open popup owned by another app handled or closed on
the outside click EVENT, so underlying canvas widgets do not misfire."
  (when-let* ((top (egaf-popup-active)))
    (when (and (not (eq (egaf-popup-app top) target-app))
               (not (active-minibuffer-window))
               (not (egaf-popup-suspended-p top))
               (egaf-popup-close-on-outside-click top))
      (let ((cb (egaf-popup-on-outside-click top)))
        (if (functionp cb)
            (funcall cb top event)
          (egaf-popup-abort top)))
      t)))

(defun egaf--popup-blocks-wheel-p (&optional target-app)
  "Return non-nil when an open modal `egaf-popup' blocks wheel on TARGET-APP."
  (when-let* ((top (egaf-popup-active)))
    (and (not (eq (egaf-popup-app top) target-app))
         (not (active-minibuffer-window))
         (not (egaf-popup-suspended-p top))
         (or (null (egaf-popup-parent-frame top))
             (null target-app)
             (eq (egaf-popup-parent-frame top) (egaf--app-frame target-app))))))

;;;; Tooltip Drain & Frame Lifecycle Helpers

(defun egaf--popup-dismiss-tooltip (&optional post-tick)
  "Cancel any active or pending Emacs tooltip cleanly.
When POST-TICK is non-nil, schedule a 20 ms follow-up pass to clear any
queued `HELP_EVENT' left in `kbd_buffer' right before hiding a child frame."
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
    (when (timerp egaf--popup-tooltip-timer)
      (cancel-timer egaf--popup-tooltip-timer))
    (setq egaf--popup-tooltip-timer
          (run-at-time 0.02 nil
                       (lambda ()
                         (setq egaf--popup-tooltip-timer nil)
                         (egaf--popup-dismiss-tooltip nil))))))

(defun egaf--popup-minibuffer-active-p ()
  "Return non-nil when an interactive minibuffer prompt is currently active."
  (or (> (minibuffer-depth) 0)
      (not (null (active-minibuffer-window)))))

(defun egaf--popup-sync-emulation ()
  "Install or remove top-priority emulation keymap for `egaf--popup-stack'."
  (setq egaf--popup-stack (cl-remove-if-not #'egaf-popup-live-p egaf--popup-stack))
  (let ((top (and (not (egaf--popup-minibuffer-active-p))
                  (cl-find-if (lambda (p)
                                (and (egaf-popup-live-p p)
                                     (null (egaf--popup-remote-session p))
                                     (not (egaf-popup-modeless p))
                                     (not (egaf-popup-suspended-p p))
                                     (keymapp (egaf-popup-emulation-map p))))
                              egaf--popup-stack))))
    (if top
        (progn
          (setq egaf--popup-active-p t
                egaf--popup-emulation-alist
                (list (cons 'egaf--popup-active-p (egaf-popup-emulation-map top))))
          (let ((gval (default-value 'emulation-mode-map-alists)))
            (setq-default emulation-mode-map-alists
                          (cons 'egaf--popup-emulation-alist
                                (delq 'egaf--popup-emulation-alist
                                      (copy-sequence gval)))))
          (when (and (local-variable-p 'emulation-mode-map-alists)
                     (not (egaf-buffer-editor-p)))
            (setq-local emulation-mode-map-alists
                        (cons 'egaf--popup-emulation-alist
                              (delq 'egaf--popup-emulation-alist
                                    (copy-sequence emulation-mode-map-alists)))))
          (when (fboundp 'egaf--ensure-emulation-registered)
            (egaf--ensure-emulation-registered)))
      (setq egaf--popup-active-p nil
            egaf--popup-emulation-alist nil)
      (setq-default emulation-mode-map-alists
                    (delq 'egaf--popup-emulation-alist
                          (copy-sequence (default-value 'emulation-mode-map-alists))))
      (when (local-variable-p 'emulation-mode-map-alists)
        (setq-local emulation-mode-map-alists
                    (delq 'egaf--popup-emulation-alist
                          (copy-sequence emulation-mode-map-alists))))
      (when (fboundp 'egaf--ensure-emulation-registered)
        (egaf--ensure-emulation-registered)))))

(defun egaf--popup-opaque-color (color &optional bg)
  "Normalize COLOR to an opaque `#RRGGBB' string for Emacs frame/face APIs.
Emacs on Windows (`w32') cannot parse 8-digit `#RRGGBBAA' colors and logs
`Unable to load color' warnings; alpha-composite onto BG when present."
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

(defun egaf--popup-apply-frame-theme (frame bg fg border-color)
  "Synchronize opaque surface BG, FG, and BORDER-COLOR on child FRAME."
  (when (and (framep frame) (frame-live-p frame))
    (let* ((obg (egaf--popup-opaque-color bg))
           (ofg (egaf--popup-opaque-color fg obg))
           (obdr (egaf--popup-opaque-color border-color obg))
           (sig (list obg ofg obdr)))
      ;; Strip any frame-level transparency injected by user/Doom/transwin hooks
      ;; so popup dialogs and floating companion monitors stay 100% opaque.
      ;; On Cocoa (`ns'), `ns_set_alpha' ignores `nil', so explicitly restore
      ;; `100' (`1.0' NSWindow alphaValue) before clearing the parameter.
      (when (frame-parameter frame 'alpha)
        (when (eq window-system 'ns)
          (ignore-errors (set-frame-parameter frame 'alpha 100)))
        (ignore-errors (set-frame-parameter frame 'alpha nil)))
      (when (frame-parameter frame 'alpha-background)
        (when (eq window-system 'ns)
          (ignore-errors (set-frame-parameter frame 'alpha-background 100)))
        (ignore-errors (set-frame-parameter frame 'alpha-background nil)))
      ;; Skip costly Cocoa `recompute_basic_faces' when pooled frame colors match.
      (unless (equal (frame-parameter frame 'egaf--applied-theme) sig)
        (set-frame-parameter frame 'egaf--applied-theme sig)
        (when obg
          (set-frame-parameter frame 'background-color obg))
        (when ofg
          (set-frame-parameter frame 'foreground-color ofg))
        (when (and obdr (facep 'child-frame-border))
          (set-face-background 'child-frame-border obdr frame))
        (when (and obdr (facep 'internal-border))
          (set-face-background 'internal-border obdr frame))
        (when (and obg (facep 'fringe))
          (set-face-background 'fringe obg frame))))))

(defvar server-after-make-frame-hook)

(defun egaf--popup-make-child-frame (parent width height bg fg border-color)
  "Create a hidden, non-focus-stealing borderless child frame over PARENT."
  (let* ((frame-resize-pixelwise t)
         (obg (egaf--popup-opaque-color bg))
         (ofg (egaf--popup-opaque-color fg obg))
         (params
          `((parent-frame . ,parent)
            (frame-resize-pixelwise . t)
            (undecorated . t)
            (fullscreen . nil)
            (no-accept-focus . t)
            (no-focus-on-map . t)
            (no-other-frame . t)
            (skip-taskbar . t)
            (desktop-dont-save . t)
            (unsplittable . t)
            (no-special-glyphs . t)
            (minibuffer . nil)
            (visibility . nil)
            (cursor-type . nil)
            (alpha . nil)
            (alpha-background . nil)
            (font . ,(face-attribute 'default :font parent))
            (left-fringe . 0)
            (right-fringe . 0)
            (border-width . 0)
            (internal-border-width . 0)
            (child-frame-border-width . 0)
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
            (width . (text-pixels . ,(round width)))
            (height . (text-pixels . ,(round height)))
            (z-group . above)))
         (frame
          (let ((default-frame-alist nil)
                (initial-frame-alist nil)
                (window-system-default-frame-alist nil)
                (before-make-frame-hook nil)
                (after-make-frame-functions nil)
                (server-after-make-frame-hook nil))
            (make-frame params))))
    (let ((rw (frame-root-window frame)))
      (when (window-live-p rw)
        (ignore-errors (set-window-scroll-bars rw 0 nil 0 nil t))
        (ignore-errors (set-window-fringes rw 0 0 nil t))))
    (egaf--popup-apply-frame-theme frame bg fg border-color)
    frame))

(defun egaf--popup-compute-geometry (parent anchor-window width height placement margin top-ratio &optional scale-override)
  "Compute clamped `(X Y W H)' in pixels for a child frame on PARENT.
WIDTH, HEIGHT, and MARGIN are specified in logical `dp' and scaled by
`egaf-scale' (with optional SCALE-OVERRIDE) for PARENT."
  (let* ((sc (egaf-scale parent scale-override))
         (pad (max 4 (round (* (float (or margin 12)) sc))))
         (pw (max 200 (frame-pixel-width parent)))
         (ph (max 160 (frame-pixel-height parent)))
         (min-w (min pw (round (* 200.0 sc))))
         (min-h (min ph (round (* 120.0 sc))))
         (w (max min-w (min (round (* (float width) sc)) (max min-w (- pw (* 2 pad))))))
         (h (max min-h (min (round (* (float height) sc)) (max min-h (- ph (* 2 pad))))))
         (anchored (and (window-live-p anchor-window)
                        (eq (window-frame anchor-window) parent)))
         (edges (if anchored
                    (window-pixel-edges anchor-window)
                  (list 0 0 pw ph)))
         (wl (nth 0 edges))
         (wt (nth 1 edges))
         (wr (nth 2 edges))
         (wb (nth 3 edges))
         (raw-x 0)
         (raw-y 0))
    (pcase placement
      (`(,(and (pred numberp) cx) . ,(and (pred numberp) cy))
       (setq raw-x cx
             raw-y cy))
      ('top-center
       (setq raw-x (+ wl (/ (- (- wr wl) w) 2))
             raw-y (+ wt (round (* (float (- wb wt)) (or top-ratio 0.16))))))
      ('top-right
       (let ((hl-h (if (and anchored (fboundp 'window-header-line-height))
                       (or (window-header-line-height anchor-window) 0)
                     0)))
         (setq raw-x (- wr w pad)
               raw-y (+ wt hl-h pad))))
      ('top-left
       (let ((hl-h (if (and anchored (fboundp 'window-header-line-height))
                       (or (window-header-line-height anchor-window) 0)
                     0)))
         (setq raw-x (+ wl pad)
               raw-y (+ wt hl-h pad))))
      ('bottom-right
       (let ((mb-reserve (if anchored 0
                           (max 22
                                (+ (or (frame-char-height parent) 18) 6)
                                (let ((mw (minibuffer-window parent)))
                                  (if (window-live-p mw)
                                      (+ (window-pixel-height mw) 4)
                                    0))))))
         (setq raw-x (- wr w pad)
               raw-y (- wb h pad mb-reserve))))
      ('bottom-left
       (let ((mb-reserve (if anchored 0
                           (max 22
                                (+ (or (frame-char-height parent) 18) 6)
                                (let ((mw (minibuffer-window parent)))
                                  (if (window-live-p mw)
                                      (+ (window-pixel-height mw) 4)
                                    0))))))
         (setq raw-x (+ wl pad)
               raw-y (- wb h pad mb-reserve))))
      ('at-point
       (let* ((win (if anchored anchor-window (frame-selected-window parent)))
              (pos (and (window-live-p win)
                        (posn-at-point (window-point win) win)))
              (xy (and pos (posn-x-y pos)))
              (we (if (window-live-p win) (window-inside-pixel-edges win) edges))
              (lh (or (and (window-live-p win) (frame-char-height parent)) 18))
              (px (+ (nth 0 we) (or (car-safe xy) 0)))
              (py (+ (nth 1 we) (or (cdr-safe xy) 0))))
         (setq raw-x px
               raw-y (if (<= (+ py lh 6 h pad) ph)
                         (+ py lh 6)
                       (- py h 6)))))
      (_ ;; `center'
       (setq raw-x (+ wl (/ (- (- wr wl) w) 2))
             raw-y (+ wt (/ (- (- wb wt) h) 2)))))
    (let* ((clamp-pad (if (consp placement)
                          (max 2 (round (* 4.0 sc)))
                        pad))
           (x (max clamp-pad (min (max clamp-pad (- pw w clamp-pad)) (round raw-x))))
           (y (max clamp-pad (min (max clamp-pad (- ph h clamp-pad)) (round raw-y)))))
      (list x y w h))))

(defun egaf--popup-position-frame (popup &optional anchor-window)
  "Resize and position POPUP's floating child frame cleanly without stealing focus."
  (let ((frame (egaf-popup-frame popup))
        (parent (egaf-popup-parent-frame popup)))
    (when (and (framep frame) (frame-live-p frame)
               (framep parent) (frame-live-p parent))
      (let* ((win (or anchor-window (egaf-popup-source-window popup)))
             (papp (egaf-popup-app popup))
             (sc-spec (and (egaf-app-p papp) (egaf-app-scale-spec papp)))
             (geom (egaf--popup-compute-geometry
                    parent win
                    (egaf-popup-width popup) (egaf-popup-height popup)
                    (egaf-popup-placement popup) (egaf-popup-margin popup)
                    (egaf-popup-top-ratio popup)
                    sc-spec))
             (x (nth 0 geom))
             (y (nth 1 geom))
             (w (nth 2 geom))
             (h (nth 3 geom))
             (egaf--popup-in-position-frame t)
             (frame-resize-pixelwise t))
        (unless (eq (frame-parameter frame 'frame-resize-pixelwise) t)
          (ignore-errors (set-frame-parameter frame 'frame-resize-pixelwise t)))
        (set-frame-size frame w h t)
        ;; Never force synchronous `(redisplay t)' here on macOS NS (`ns'):
        ;; `set-frame-size' / `make-frame' opens an implicit AppKit
        ;; `CATransaction' whose inner `NSAutoreleasePool' would be popped out
        ;; of order by GNU Emacs `ns_update_end' (`[ns_autorelease_pool release]').
        (when (and (not noninteractive) (not (eq window-system 'ns)))
          (redisplay t))
        (when (egaf-live-p (egaf-popup-app popup))
          (let* ((app (egaf-popup-app popup))
                 (cv (egaf-canvas-of app))
                 (sc (max 0.25 (float (or (egaf-app-effective-scale app)
                                          (egaf-scale parent)
                                          1.0))))
                 ;; Always use exact target pixel dimensions `(w, h)' rather than
                 ;; querying `(frame-edges frame 'inner-edges)' right after
                 ;; `set-frame-size': on macOS AppKit (`ns') without synchronous
                 ;; `redisplay', `inner-edges' still reports the pre-resize pooled
                 ;; frame dimensions (e.g. `637x480'), leaving a stale right/bottom
                 ;; framebuffer strip on wider popups.
                 (cw (max 1 (round w)))
                 (ch (max 1 (round h)))
                 (dw (/ (float cw) sc))
                 (dh (/ (float ch) sc)))
            (setf (egaf-popup-width popup) (round dw)
                  (egaf-popup-height popup) (round dh)
                  (egaf-app-cached-scale app) sc
                  (egaf-app-width app) dw
                  (egaf-app-height app) dh)
            (when (and cv (fboundp 'egfx-configure))
              (ignore-errors (egfx-configure cv :width cw :height ch)))))
        (let ((cur (frame-position frame)))
          (unless (and (consp cur) (= (car cur) x) (= (cdr cur) y))
            (set-frame-position frame x y)))
        (when (eq (selected-frame) frame)
          (select-frame parent))))))

;;;; Emulation Keymap Builder (OS IME & Modal-Mode Safe)

(defun egaf--popup-minibuffer-safe-cmd (cmd)
  "Wrap popup keymap CMD so nested minibuffer prompts (`read-file-name') work."
  (if (not (commandp cmd))
      cmd
    (lambda ()
      (interactive)
      (if (or (minibufferp) (active-minibuffer-window))
          (let ((egaf--popup-active-p nil))
            (when-let* ((mb-cmd (key-binding (this-command-keys-vector) t)))
              (call-interactively mb-cmd)))
        (call-interactively cmd)))))

(defun egaf--popup-wrap-keymap-for-minibuffer (keymap)
  "Return a copy of KEYMAP whose commands yield cleanly to active minibuffers."
  (if (not (keymapp keymap))
      (make-sparse-keymap)
    (let ((out (make-sparse-keymap)))
      (map-keymap
       (lambda (ev binding)
         (cond
          ((keymapp binding)
           (define-key out (vector ev)
                       (egaf--popup-wrap-keymap-for-minibuffer binding)))
          ((commandp binding)
           (define-key out (vector ev)
                       (egaf--popup-minibuffer-safe-cmd binding)))
          (t
           (define-key out (vector ev) binding))))
       keymap)
      out)))

(defun egaf--popup-resolve-active-input (popup)
  "Return focused or default editable identifier on POPUP's app, or nil."
  (let* ((app (and (egaf-popup-p popup) (egaf-popup-app popup)))
         (fallback (and (egaf-popup-p popup) (egaf-popup-input-id popup)))
         (cur (and (egaf-app-p app) (egaf-app-focused-id app)))
         (emap (and (egaf-app-p app) (egaf-app-editable-map app))))
    (cond
     ((and cur (hash-table-p emap) (gethash cur emap)) cur)
     ((and fallback (hash-table-p emap) (gethash fallback emap)) fallback)
     (t fallback))))

(defun egaf--popup-active-type-char (ch)
  "Type character CH into the active modal popup's focused input."
  (when-let* ((pop (egaf-popup-active))
              (app (egaf-popup-app pop))
              ((egaf-live-p app))
              (tid (egaf--popup-resolve-active-input pop)))
    (unless (equal (egaf-app-focused-id app) tid)
      (egaf-focus app tid))
    (egaf-editable-type app tid (char-to-string ch))))

(defun egaf--popup-active-edit-key (fwd)
  "Forward edit key string FWD into the active modal popup's focused input."
  (when-let* ((pop (egaf-popup-active))
              (app (egaf-popup-app pop))
              ((egaf-live-p app))
              (tid (egaf--popup-resolve-active-input pop)))
    (unless (equal (egaf-app-focused-id app) tid)
      (egaf-focus app tid))
    (egaf-dispatch-key app fwd)))

(defvar egaf--popup-shared-modal-parent-map
  (let ((km (make-sparse-keymap)))
    (dolist (k '("ESC" "<escape>" "C-g"))
      (define-key km (kbd k)
                  (lambda ()
                    (interactive)
                    (if (or (minibufferp) (active-minibuffer-window))
                        (abort-recursive-edit)
                      (when-let* ((pop (egaf-popup-active)))
                        (egaf-popup-abort pop))))))
    (dolist (mvec0 '([down-mouse-1] [down-mouse-2] [down-mouse-3]))
      (let ((mvec mvec0))
        (define-key km mvec
                    (lambda (ev)
                      (interactive "e")
                      (if (active-minibuffer-window)
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding mvec t)))
                              (call-interactively cmd)))
                        (when-let* ((pop (egaf-popup-active)))
                          (when (egaf-popup-close-on-outside-click pop)
                            (let* ((pos (and (listp ev) (event-start ev)))
                                   (w (and (consp pos) (posn-window pos)))
                                   (pf (egaf-popup-frame pop)))
                              (unless (or (and pf (window-live-p w)
                                               (eq (window-frame w) pf))
                                          (and (window-live-p w)
                                               (egaf-buffer-editor-p (window-buffer w))))
                                (if (functionp (egaf-popup-on-outside-click pop))
                                    (funcall (egaf-popup-on-outside-click pop) pop ev)
                                  (egaf-popup-abort pop)))))))))))
    km)
  "Shared parent emulation keymap for non-input modal `egaf-popup' frames.")

(defvar egaf--popup-shared-input-parent-map
  (let* ((km (make-sparse-keymap))
         (self-cmd
          (lambda ()
            (interactive)
            (if (or (minibufferp) (active-minibuffer-window))
                (call-interactively #'self-insert-command)
              (when (and (characterp last-command-event)
                         (>= last-command-event 32))
                (egaf--popup-active-type-char last-command-event))))))
    (set-keymap-parent km egaf--popup-shared-modal-parent-map)
    (cl-loop for ch from 32 to 126
             do (define-key km (vector ch) self-cmd))
    (dolist (kp '(("<kp-0>" . ?0) ("<kp-1>" . ?1) ("<kp-2>" . ?2) ("<kp-3>" . ?3)
                  ("<kp-4>" . ?4) ("<kp-5>" . ?5) ("<kp-6>" . ?6) ("<kp-7>" . ?7)
                  ("<kp-8>" . ?8) ("<kp-9>" . ?9)
                  ("<kp-decimal>" . ?.) ("<kp-add>" . ?+) ("<kp-subtract>" . ?-)
                  ("<kp-multiply>" . ?*) ("<kp-divide>" . ?/)
                  ("<kp-space>" . ?\s) ("<kp-equal>" . ?=)))
      (let ((kvec (kbd (car kp)))
            (ch (cdr kp)))
        (define-key km kvec
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((mb-cmd (key-binding (this-command-keys-vector) t)))
                              (call-interactively mb-cmd)))
                        (egaf--popup-active-type-char ch))))))
    (define-key km [remap self-insert-command] self-cmd)
    (dolist (spec egaf--popup-default-edit-keys)
      (let ((kvec (kbd (car spec)))
            (fwd (cdr spec)))
        (define-key km kvec
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding kvec t)))
                              (call-interactively cmd)))
                        (egaf--popup-active-edit-key fwd))))))
    (dolist (tk0 '("TAB" "<tab>"))
      (let ((tk tk0))
        (define-key km (kbd tk)
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding (kbd tk) t)))
                              (call-interactively cmd)))
                        (when-let* ((pop (egaf-popup-active))
                                    (app (egaf-popup-app pop))
                                    ((egaf-live-p app)))
                          (egaf-focus-next app nil)))))))
    (dolist (btk0 '("<backtab>" "S-TAB"))
      (let ((btk btk0))
        (define-key km (kbd btk)
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding (kbd btk) t)))
                              (call-interactively cmd)))
                        (when-let* ((pop (egaf-popup-active))
                                    (app (egaf-popup-app pop))
                                    ((egaf-live-p app)))
                          (egaf-focus-next app t)))))))
    (dolist (rk0 '("RET" "<return>"))
      (let ((rk rk0))
        (define-key km (kbd rk)
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding (kbd rk) t)))
                              (call-interactively cmd)))
                        (when-let* ((pop (egaf-popup-active))
                                    (app (egaf-popup-app pop))
                                    ((egaf-live-p app)))
                          (if (egaf--focused-editable-entry app)
                              (egaf-dispatch-key app "RET")
                            (egaf-activate-focused app))))))))
    (define-key km [t]
                (lambda ()
                  (interactive)
                  (if (or (minibufferp) (active-minibuffer-window))
                      (let ((egaf--popup-active-p nil))
                        (when-let* ((cmd (key-binding (this-command-keys-vector) t)))
                          (call-interactively cmd)))
                    (when (and (characterp last-command-event)
                               (>= last-command-event 32))
                      (egaf--popup-active-type-char last-command-event)))))
    km)
  "Shared parent emulation keymap for input-enabled modal `egaf-popup' frames.")

(defun egaf--popup-build-emulation-map
    (popup base-keymap input-id on-self-insert on-edit-key
           close-on-outside-click on-outside-click)
  "Build top-priority emulation keymap for POPUP."
  (if (and (null on-self-insert) (null on-edit-key))
      ;; O(|base-keymap|) fast path: inherit pre-built shared parent map instead
      ;; of allocating ~160 closures per popup open.
      (let ((km (egaf--popup-wrap-keymap-for-minibuffer base-keymap)))
        (set-keymap-parent km (if input-id
                                  egaf--popup-shared-input-parent-map
                                egaf--popup-shared-modal-parent-map))
        km)
    (let* ((km (egaf--popup-wrap-keymap-for-minibuffer base-keymap))
         (resolve-target-input
          (lambda (app)
            (let ((cur (and (egaf-app-p app) (egaf-app-focused-id app)))
                  (emap (and (egaf-app-p app) (egaf-app-editable-map app))))
              (cond
               ((and cur (hash-table-p emap) (gethash cur emap)) cur)
               ((and input-id (hash-table-p emap) (gethash input-id emap)) input-id)
               (t input-id)))))
         (self-fn
          (or on-self-insert
              (when input-id
                (lambda (ch)
                  (let ((app (egaf-popup-app popup)))
                    (when (egaf-live-p app)
                      (when-let* ((tid (funcall resolve-target-input app)))
                        (unless (equal (egaf-app-focused-id app) tid)
                          (egaf-focus app tid))
                        (egaf-editable-type app tid (char-to-string ch)))))))))
         (edit-fn
          (or on-edit-key
              (when input-id
                (lambda (fwd)
                  (let ((app (egaf-popup-app popup)))
                    (when (egaf-live-p app)
                      (when-let* ((tid (funcall resolve-target-input app)))
                        (unless (equal (egaf-app-focused-id app) tid)
                          (egaf-focus app tid))
                        (egaf-dispatch-key app fwd))))))))
         (self-cmd
          (when (functionp self-fn)
            (lambda ()
              (interactive)
              (if (or (minibufferp) (active-minibuffer-window))
                  (call-interactively #'self-insert-command)
                (when (and (egaf-popup-live-p popup)
                           (characterp last-command-event)
                           (>= last-command-event 32))
                  (funcall self-fn last-command-event)))))))
    ;; Route printable ASCII & numpad keys when not explicitly claimed by BASE-KEYMAP.
    (when self-cmd
      (cl-loop for ch from 32 to 126
               unless (lookup-key km (vector ch))
               do (define-key km (vector ch) self-cmd))
      (dolist (kp '(("<kp-0>" . ?0) ("<kp-1>" . ?1) ("<kp-2>" . ?2) ("<kp-3>" . ?3)
                    ("<kp-4>" . ?4) ("<kp-5>" . ?5) ("<kp-6>" . ?6) ("<kp-7>" . ?7)
                    ("<kp-8>" . ?8) ("<kp-9>" . ?9)
                    ("<kp-decimal>" . ?.) ("<kp-add>" . ?+) ("<kp-subtract>" . ?-)
                    ("<kp-multiply>" . ?*) ("<kp-divide>" . ?/)
                    ("<kp-space>" . ?\s) ("<kp-equal>" . ?=)))
        (let ((kvec (kbd (car kp)))
              (ch (cdr kp)))
          (unless (lookup-key km kvec)
            (define-key km kvec
                        (lambda ()
                          (interactive)
                          (if (or (minibufferp) (active-minibuffer-window))
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((mb-cmd (key-binding (this-command-keys-vector) t)))
                                  (call-interactively mb-cmd)))
                            (when (egaf-popup-live-p popup)
                              (funcall self-fn ch))))))))
      (unless (lookup-key km [remap self-insert-command])
        (define-key km [remap self-insert-command] self-cmd)))
    ;; Route standard Emacs editing keys when not explicitly claimed.
    (when (functionp edit-fn)
      (dolist (spec egaf--popup-default-edit-keys)
        (let* ((kvec (kbd (car spec)))
               (fwd (cdr spec))
               (existing (lookup-key km kvec)))
          (unless (and existing (not (numberp existing)))
            (define-key km kvec
                        (lambda ()
                          (interactive)
                          (if (or (minibufferp) (active-minibuffer-window))
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((cmd (key-binding kvec t)))
                                  (call-interactively cmd)))
                            (when (egaf-popup-live-p popup)
                              (funcall edit-fn fwd)))))))))
    ;; Focus cycling (`TAB' / `S-TAB') and `RET' dispatch inside multi-input popups.
    (when input-id
      (dolist (tk0 '("TAB" "<tab>"))
        (let ((tk tk0))
          (unless (lookup-key km (kbd tk))
            (define-key km (kbd tk)
                        (lambda ()
                          (interactive)
                          (if (or (minibufferp) (active-minibuffer-window))
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((cmd (key-binding (kbd tk) t)))
                                  (call-interactively cmd)))
                            (when-let* (((egaf-popup-live-p popup))
                                        (app (egaf-popup-app popup))
                                        ((egaf-live-p app)))
                              (egaf-focus-next app nil))))))))
      (dolist (btk0 '("<backtab>" "S-TAB"))
        (let ((btk btk0))
          (unless (lookup-key km (kbd btk))
            (define-key km (kbd btk)
                        (lambda ()
                          (interactive)
                          (if (or (minibufferp) (active-minibuffer-window))
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((cmd (key-binding (kbd btk) t)))
                                  (call-interactively cmd)))
                            (when-let* (((egaf-popup-live-p popup))
                                        (app (egaf-popup-app popup))
                                        ((egaf-live-p app)))
                              (egaf-focus-next app t))))))))
      (dolist (rk0 '("RET" "<return>"))
        (let ((rk rk0))
          (unless (lookup-key km (kbd rk))
            (define-key km (kbd rk)
                        (lambda ()
                          (interactive)
                          (if (or (minibufferp) (active-minibuffer-window))
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((cmd (key-binding (kbd rk) t)))
                                  (call-interactively cmd)))
                            (when-let* (((egaf-popup-live-p popup))
                                        (app (egaf-popup-app popup))
                                        ((egaf-live-p app)))
                              (if (egaf--focused-editable-entry app)
                                  (egaf-dispatch-key app "RET")
                                (egaf-activate-focused app))))))))))
    ;; Default escape / quit handlers when caller did not bind them.
    (dolist (k0 '("<escape>" "C-g"))
      (let ((k k0))
        (unless (lookup-key km (kbd k))
          (define-key km (kbd k)
                      (lambda ()
                        (interactive)
                        (if (or (minibufferp) (active-minibuffer-window))
                            (abort-recursive-edit)
                          (egaf-popup-abort popup)))))))
    ;; Clicking outside the floating frame in any Emacs window closes cleanly
    ;; (except while a nested minibuffer / `read-file-name' prompt is active).
    (when close-on-outside-click
      (dolist (mvec0 '([down-mouse-1] [down-mouse-2] [down-mouse-3]))
        (let ((mvec mvec0))
          (unless (lookup-key km mvec)
            (define-key km mvec
                        (lambda (ev)
                          (interactive "e")
                          (if (active-minibuffer-window)
                              (let ((egaf--popup-active-p nil))
                                (when-let* ((cmd (key-binding mvec t)))
                                  (call-interactively cmd)))
                            (let* ((pos (and (listp ev) (event-start ev)))
                                   (w (and (consp pos) (posn-window pos)))
                                   (pf (egaf-popup-frame popup)))
                              (unless (or (and pf (window-live-p w)
                                               (eq (window-frame w) pf))
                                          (and (window-live-p w)
                                               (egaf-buffer-editor-p (window-buffer w))))
                                (if (functionp on-outside-click)
                                    (funcall on-outside-click popup ev)
                                  (egaf-popup-abort popup)))))))))))
    ;; Catch OS IME committed Unicode / CJK characters (`>= 128').
    (when self-cmd
      (unless (lookup-key km [t])
        (define-key km [t]
                    (lambda ()
                      (interactive)
                      (if (or (minibufferp) (active-minibuffer-window))
                          (let ((egaf--popup-active-p nil))
                            (when-let* ((cmd (key-binding (this-command-keys-vector) t)))
                              (call-interactively cmd)))
                        (when (and (egaf-popup-live-p popup)
                                   (characterp last-command-event)
                                   (>= last-command-event 32))
                          (funcall self-fn last-command-event)))))))
    km)))

;;;; Pool Cleanup on Parent Frame Deletion

(defun egaf--popup-on-delete-frame (frame)
  "Destroy all pooled `egaf-popup' entries parented to deleted FRAME."
  (let (to-drop)
    (maphash (lambda (k pop)
               (when (or (eq (car-safe k) frame)
                         (eq (egaf-popup-parent-frame pop) frame))
                 (push pop to-drop)))
             egaf--popup-pool)
    (dolist (pop to-drop)
      (egaf-popup-destroy pop))))

(defun egaf--popup-on-scale-change ()
  "Resize and re-center open `egaf-popup' frames when UI scale changes."
  (dolist (pop egaf--popup-stack)
    (when (egaf-popup-live-p pop)
      (let* ((app (egaf-popup-app pop))
             (host (egaf-popup-scrim-app pop)))
        (when (and (egaf-app-p host) (egaf-app-p app))
          (setf (egaf-app-scale-spec app) (egaf-app-scale-spec host)))
        (if (and (egaf-popup-frame pop) (frame-live-p (egaf-popup-frame pop)))
            (progn
              (egaf--popup-position-frame pop (egaf-popup-source-window pop))
              (when (fboundp 'egfx-refresh) (egfx-refresh))
              (egaf-refresh app))
          (let* ((cv (egaf-canvas-of app))
                 (sc (egaf-scale (egaf-popup-parent-frame pop)
                                 (and (egaf-app-p app) (egaf-app-scale-spec app)))))
            (when (and cv (fboundp 'egfx-configure))
              (ignore-errors
                (egfx-configure cv
                                :width (round (* (float (egaf-popup-width pop)) sc))
                                :height (round (* (float (egaf-popup-height pop)) sc)))))
            (egaf-refresh app)))))))

(defun egaf--popup-on-frame-size-change (frame)
  "Synchronize `egaf-popup' surfaces on OS child-frame or parent-frame resize."
  (unless egaf--popup-in-position-frame
    (dolist (pop egaf--popup-stack)
      (when (and (egaf-popup-live-p pop)
                 (egaf-popup-frame pop)
                 (frame-live-p (egaf-popup-frame pop)))
        (cond
         ;; 1. Child-frame itself was resized directly by OS / AppKit / WM:
         ;;    immediately re-fit canvas & responsive layout 1:1 to `frame'
         ;;    so borders and columns never clip or drift!
         ((eq (egaf-popup-frame pop) frame)
          (let* ((app (egaf-popup-app pop))
                 (cv (and (egaf-live-p app) (egaf-canvas-of app)))
                 (parent (egaf-popup-parent-frame pop))
                 (sc (max 0.25 (float (or (and app (egaf-app-effective-scale app))
                                          (egaf-scale parent)
                                          1.0))))
                 (ie (ignore-errors (frame-edges frame 'inner-edges)))
                 (fw (max 1 (if (and ie (> (- (nth 2 ie) (nth 0 ie)) 0))
                                (- (nth 2 ie) (nth 0 ie))
                              (frame-pixel-width frame))))
                 (fh (max 1 (if (and ie (> (- (nth 3 ie) (nth 1 ie)) 0))
                                (- (nth 3 ie) (nth 1 ie))
                              (frame-pixel-height frame))))
                 (cv-sz (and cv (egfx-canvas-size cv)))
                 (cur-cw (or (car-safe cv-sz) 0))
                 (cur-ch (or (cdr-safe cv-sz) 0)))
            (when (or (> (abs (- fw cur-cw)) 1)
                      (> (abs (- fh cur-ch)) 1))
              (let* ((dw (/ (float fw) sc))
                     (dh (/ (float fh) sc))
                     (nw (round dw))
                     (nh (round dh))
                     (fpos (ignore-errors (frame-position frame)))
                     (sp (gethash pop egaf--popup-resize-specs))
                     (on-rz (plist-get sp :on-resize)))
                (setf (egaf-popup-width pop) nw
                      (egaf-popup-height pop) nh)
                (when (and (consp fpos)
                           (numberp (car fpos))
                           (numberp (cdr fpos))
                           (consp (egaf-popup-placement pop)))
                  (setf (egaf-popup-placement pop) fpos))
                (egfx-with-sync-inhibited
                  (when (egaf-live-p app)
                    (setf (egaf-app-cached-scale app) sc
                          (egaf-app-width app) dw
                          (egaf-app-height app) dh)
                    (when (and cv (fboundp 'egfx-configure))
                      (ignore-errors (egfx-configure cv :width fw :height fh)))
                    (egaf-refresh app))
                  (when (fboundp 'egfx-refresh)
                    (egfx-refresh)))
                (when (functionp on-rz)
                  (funcall on-rz pop nw nh (egaf-popup-placement pop) 'end))))))
         ;; 2. Parent Emacs frame resized: keep corner-anchored modeless float aligned
         ((and (egaf-popup-modeless pop)
               (eq (egaf-popup-parent-frame pop) frame))
          (egaf--popup-position-frame pop (egaf-popup-source-window pop))))))))

(add-hook 'window-size-change-functions #'egaf--popup-on-frame-size-change)
(add-hook 'egaf-scale-change-hook #'egaf--popup-on-scale-change)

(defun egaf--popup-on-theme-change (&rest _args)
  "Re-sync host-theme colors on all pooled `egaf-popup' surfaces."
  (maphash
   (lambda (_k pop)
     (when (and (egaf-popup-p pop)
                (egaf-live-p (egaf-popup-app pop))
                (memq (egaf-popup-palette pop) '(emacs nil)))
       (let* ((app (egaf-popup-app pop))
              (pal (or (egaf-popup-palette pop) 'emacs))
              (aes (egaf-popup-aesthetic pop))
              (typo (egaf-popup-typography pop))
              (ovr (egaf-popup-style-overrides pop))
              (st (egaf-style-resolve pal aes ovr typo))
              (bg (or (plist-get st :surface-chrome) (plist-get st :bg)))
              (fg (plist-get st :text))
              (bdr (plist-get st :border))
              (frame (egaf-popup-frame pop)))
         (egaf-set-style app :palette pal :aesthetic aes :typography typo :overrides ovr)
         (when (and (framep frame) (frame-live-p frame))
           (egaf--popup-apply-frame-theme frame bg fg bdr))
         (when (egaf-popup-open-p pop)
           (egaf-refresh app)))))
   egaf--popup-pool))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'egaf--popup-on-theme-change))
(when (boundp 'disable-theme-functions)
  (add-hook 'disable-theme-functions #'egaf--popup-on-theme-change))

(add-hook 'delete-frame-functions #'egaf--popup-on-delete-frame)

(defconst egaf--popup-spare-slots '(__egaf_spare_0__ __egaf_spare_1__ __egaf_spare_2__)
  "Three warm hidden child-frame popup slots per parent frame.")

(defvar egaf--popup-scrim-timers (make-hash-table :test #'eq :weakness 'key)
  "Legacy weak table retained for cleanup compatibility.")

(defun egaf--popup-flush-scrim-now (scrim)
  "Flush and present SCRIM app's GPU scene synchronously in the active sync batch."
  (when (and (egaf-live-p scrim)
             (not (egaf-app-headless scrim)))
    (when (egaf-app-dirty scrim)
      (egaf--flush-app scrim))
    (when-let* ((cv (egaf-canvas-of scrim)))
      (when (fboundp 'egfx-present-sync)
        (ignore-errors (egfx-present-sync cv))))))

(defun egaf--popup-wrap-resizable-render (popup inner-render)
  "Wrap INNER-RENDER with 8 invisible OS-frame perimeter resize hit zones."
  (let ((drag-state (list nil)))
    (lambda (papp st vw vh)
      (let* ((spec (gethash popup egaf--popup-resize-specs))
             (en (plist-get spec :enabled))
             (body (funcall inner-render papp st vw vh)))
        (if (not en)
            body
          (let* ((edge-t 5.5)
                 (cor-t 11.0)
                 (mk-zone
                  (lambda (dir cur &rest pos-props)
                    (let ((west-p (memq dir '(w nw sw)))
                          (east-p (memq dir '(e ne se)))
                          (north-p (memq dir '(n nw ne)))
                          (south-p (memq dir '(s sw se))))
                      (apply
                       #'egaf-box
                       :key (format "egaf-pop-rz-%s" dir)
                       :id (intern (format "egaf-popup-resize-%s" dir))
                       :position 'absolute
                       :cursor cur
                       :on-drag
                       (lambda (ev)
                         (when (egaf-popup-live-p popup)
                           (let* ((sp (gethash popup egaf--popup-resize-specs))
                                  (min-w (max 160 (round (or (plist-get sp :min-width) 240))))
                                  (min-h (max 120 (round (or (plist-get sp :min-height) 180))))
                                  (max-w (max min-w (round (or (plist-get sp :max-width) 1400))))
                                  (max-h (max min-h (round (or (plist-get sp :max-height) 1200))))
                                  (on-rz (plist-get sp :on-resize))
                                  (phase (plist-get ev :phase))
                                  (cframe (egaf-popup-frame popup))
                                  (parent (egaf-popup-parent-frame popup))
                                  (rem-p (not (null (egaf--popup-remote-session popup))))
                                  (sc (if rem-p
                                          1.0
                                        (max 0.5 (egaf-scale parent (egaf-app-scale-spec papp))))))
                             (pcase phase
                               ('start
                                (let* ((fpos (egaf--popup-position popup))
                                       (w0 (float (egaf-popup-width popup)))
                                       (h0 (float (egaf-popup-height popup)))
                                       (pw0 (if (and (framep cframe) (frame-live-p cframe))
                                                (frame-pixel-width cframe)
                                              (round (* w0 sc))))
                                       (ph0 (if (and (framep cframe) (frame-live-p cframe))
                                                (frame-pixel-height cframe)
                                              (round (* h0 sc))))
                                       (sx0 (float (or (plist-get ev :start-x)
                                                       (plist-get ev :x) 0.0)))
                                       (sy0 (float (or (plist-get ev :start-y)
                                                       (plist-get ev :y) 0.0))))
                                  (setcar drag-state
                                          (list w0 h0 (car fpos) (cdr fpos) pw0 ph0 sx0 sy0))))
                               ((or 'move 'end)
                                (let* ((cur-fpos (and (or rem-p
                                                          (and (framep cframe) (frame-live-p cframe)))
                                                      (egaf--popup-position popup)))
                                       (anc (or (car drag-state)
                                                (list (float (egaf-popup-width popup))
                                                      (float (egaf-popup-height popup))
                                                      (or (car-safe cur-fpos) 0)
                                                      (or (cdr-safe cur-fpos) 0)
                                                      (round (* (egaf-popup-width popup) sc))
                                                      (round (* (egaf-popup-height popup) sc))
                                                      (plist-get ev :start-x)
                                                      (plist-get ev :start-y))))
                                       (w0 (nth 0 anc)) (h0 (nth 1 anc))
                                       (fx0 (nth 2 anc)) (fy0 (nth 3 anc))
                                       (pw0 (nth 4 anc)) (ph0 (nth 5 anc))
                                       (sx0 (nth 6 anc)) (sy0 (nth 7 anc))
                                       (ex (plist-get ev :x))
                                       (ey (plist-get ev :y))
                                       (cfx (if (consp cur-fpos) (car cur-fpos) fx0))
                                       (cfy (if (consp cur-fpos) (cdr cur-fpos) fy0))
                                       ;; Exact parent-frame screen displacement in dp using
                                       ;; hardware canvas event coordinates + live frame shift
                                       ;; (zero `mouse-absolute-pixel-position' desync!).
                                       (dw (if (and (numberp ex) (numberp sx0))
                                               (+ (- (float ex) (float sx0))
                                                  (/ (float (- cfx fx0)) sc))
                                             (float (or (plist-get ev :dx) 0.0))))
                                       (dh (if (and (numberp ey) (numberp sy0))
                                               (+ (- (float ey) (float sy0))
                                                  (/ (float (- cfy fy0)) sc))
                                             (float (or (plist-get ev :dy) 0.0))))
                                       (raw-w (cond (east-p (+ w0 dw))
                                                    (west-p (- w0 dw))
                                                    (t w0)))
                                       (raw-h (cond (south-p (+ h0 dh))
                                                    (north-p (- h0 dh))
                                                    (t h0)))
                                       (nw (max min-w (min max-w (round raw-w))))
                                       (nh (max min-h (min max-h (round raw-h))))
                                       (npw (round (* (float nw) sc)))
                                       (nph (round (* (float nh) sc)))
                                       (nx (if west-p (- (+ fx0 pw0) npw) fx0))
                                       (ny (if north-p (- (+ fy0 ph0) nph) fy0))
                                       (next-plc (if (or rem-p
                                                         (and (framep cframe) (frame-live-p cframe)))
                                                     (cons nx ny)
                                                   (egaf-popup-placement popup))))
                                  (egaf-popup-resize popup nw nh next-plc)
                                  (when (eq phase 'end)
                                    (setcar drag-state nil))
                                  (when (functionp on-rz)
                                    (funcall on-rz popup
                                             (egaf-popup-width popup)
                                             (egaf-popup-height popup)
                                             (egaf-popup-placement popup) phase))))))))
                       pos-props)))))
            (egaf-zstack :key 'egaf-popup-rz-host :width 'fill :height 'fill
              body
              (funcall mk-zone 'n 'ns-resize :top 0.0 :left cor-t :right cor-t :height edge-t)
              (funcall mk-zone 's 'ns-resize :bottom 0.0 :left cor-t :right cor-t :height edge-t)
              (funcall mk-zone 'w 'ew-resize :left 0.0 :top cor-t :bottom cor-t :width edge-t)
              (funcall mk-zone 'e 'ew-resize :right 0.0 :top cor-t :bottom cor-t :width edge-t)
              (funcall mk-zone 'nw 'move :top 0.0 :left 0.0 :width cor-t :height cor-t)
              (funcall mk-zone 'ne 'move :top 0.0 :right 0.0 :width cor-t :height cor-t)
              (funcall mk-zone 'sw 'move :bottom 0.0 :left 0.0 :width cor-t :height cor-t)
              (funcall mk-zone 'se 'move :bottom 0.0 :right 0.0 :width cor-t :height cor-t))))))))

(defun egaf--popup-cancel-scrim-timer (popup)
  "Cancel any pending `:popup-scrim' timer for POPUP."
  (when-let* ((old-stm (gethash popup egaf--popup-scrim-timers)))
    (when (timerp old-stm)
      (ignore-errors (cancel-timer old-stm)))
    (remhash popup egaf--popup-scrim-timers)))

(defun egaf--popup-mount-scrim (popup &optional _immediate)
  "Mount `:popup-scrim' backdrop synchronously on POPUP's `:scrim-app'."
  (egaf--popup-cancel-scrim-timer popup)
  (let ((eff-scrim (egaf-popup-scrim-app popup))
        (eff-close-outside (egaf-popup-close-on-outside-click popup)))
    (when (and (null (egaf--popup-remote-session popup))
               (egaf-live-p eff-scrim)
               (not (egaf-popup-modeless popup))
               (not (egaf-popup-suspended-p popup))
               (egaf-popup-open-p popup))
      (egaf-overlay-set
       eff-scrim :popup-scrim
       (lambda (st _vw _vh)
         (let ((bd (if (plist-member (egaf-app-style-overrides eff-scrim) :scrim)
                       (plist-get st :scrim)
                     (egaf--resolve-scrim (plist-get st :scrim)
                                          (plist-get st :dark)))))
           (egaf-portal
            :key "egaf-rt-popup-scrim" :placement 'center :z 228
            :backdrop bd
            :on-dismiss (when eff-close-outside
                          (lambda (_ev) (egaf-popup-abort popup)))
            (egaf-box :width 1.0 :height 1.0))))))))

(defun egaf--popup-on-minibuffer-setup ()
  "Suspend open modal `egaf-popup' child-frames so minibuffer UIs are unoccluded.
Yields both the `(z-group . above)' child-frame and `:popup-scrim' backdrop
across standard minibuffers, multi-line Vertico/Ivy/Icomplete windows,
`*Completions*' buffers, and Posframe completion child-frames."
  (when (timerp egaf--popup-minibuffer-restore-timer)
    (cancel-timer egaf--popup-minibuffer-restore-timer)
    (setq egaf--popup-minibuffer-restore-timer nil))
  (setq egaf--popup-stack (cl-remove-if-not #'egaf-popup-live-p egaf--popup-stack))
  (when egaf--popup-stack
    (let (touched)
      (egfx-with-sync-inhibited
        (dolist (pop egaf--popup-stack)
          (cond
           ((not (egaf-popup-modeless pop))
            (egaf--popup-cancel-scrim-timer pop)
            (unless (egaf-popup-suspended-p pop)
              (setf (egaf-popup-suspended-p pop) t)
              (setq touched t))
            (let ((frame (egaf-popup-frame pop))
                  (scrim (egaf-popup-scrim-app pop)))
              (when (and (framep frame) (frame-live-p frame) (frame-visible-p frame))
                (make-frame-invisible frame t)
                (setq touched t))
              (when (egaf-live-p scrim)
                (ignore-errors (egaf-overlay-clear scrim :popup-scrim))
                (egaf--popup-flush-scrim-now scrim)
                (setq touched t))))
           ((and (egaf-popup-frame pop)
                 (frame-live-p (egaf-popup-frame pop))
                 (memq (egaf-popup-placement pop) '(bottom-left bottom-right)))
            (egaf--popup-position-frame pop (egaf-popup-source-window pop))
            (setq touched t))))
        (when touched
          (egaf--popup-dismiss-tooltip nil)
          (when (fboundp 'egfx-refresh)
            (egfx-refresh))))
      (egaf--popup-sync-emulation))))

(defun egaf--popup-restore-after-minibuffer ()
  "Restore modal `egaf-popup' frames that remain open after minibuffer exit."
  (setq egaf--popup-minibuffer-restore-timer nil)
  (unless (egaf--popup-minibuffer-active-p)
    (setq egaf--popup-stack (cl-remove-if-not #'egaf-popup-live-p egaf--popup-stack))
    (let (touched)
      (egfx-with-sync-inhibited
        (dolist (pop (reverse egaf--popup-stack))
          (cond
           ((egaf-popup-suspended-p pop)
            (setf (egaf-popup-suspended-p pop) nil)
            (setq touched t)
            (let ((app (egaf-popup-app pop))
                  (cframe (egaf-popup-frame pop))
                  (parent (egaf-popup-parent-frame pop))
                  (win (egaf-popup-source-window pop)))
              (egaf--popup-mount-scrim pop t)
              (if (and (framep cframe) (frame-live-p cframe))
                  (progn
                    (egaf--popup-position-frame pop win)
                    (egaf-refresh app)
                    (when (egaf-app-dirty app)
                      (egaf--flush-app app))
                    (unless (frame-visible-p cframe)
                      (make-frame-visible cframe))
                    (egaf--popup-flush-scrim-now (egaf-popup-scrim-app pop))
                    (unless (eq window-system 'ns)
                      (ignore-errors (raise-frame cframe)))
                    (when (and (framep parent) (frame-live-p parent)
                               (not (eq (selected-frame) parent)))
                      (select-frame parent))
                    (when (and (window-live-p win)
                               (eq (window-frame win) (selected-frame))
                               (not (eq (selected-window) win)))
                      (select-window win)))
                (egaf--popup-flush-scrim-now (egaf-popup-scrim-app pop))
                (egaf-refresh app))
              (when (and (egaf-popup-input-id pop) (not (egaf-popup-modeless pop)))
                (egaf--sync-emulation-keymaps app))))
           ((and (egaf-popup-modeless pop)
                 (egaf-popup-frame pop)
                 (frame-live-p (egaf-popup-frame pop))
                 (memq (egaf-popup-placement pop) '(bottom-left bottom-right)))
            (egaf--popup-position-frame pop (egaf-popup-source-window pop))
            (setq touched t))))
        (when (and touched (fboundp 'egfx-refresh))
          (egfx-refresh)))
      (egaf--popup-sync-emulation))))

(defun egaf--popup-on-minibuffer-exit ()
  "Schedule modal `egaf-popup' restoration once `read_minibuf' finishes unwinding."
  (if (and noninteractive (not (egaf--popup-minibuffer-active-p)))
      (egaf--popup-restore-after-minibuffer)
    (unless (timerp egaf--popup-minibuffer-restore-timer)
      (setq egaf--popup-minibuffer-restore-timer
            (run-at-time 0 nil #'egaf--popup-restore-after-minibuffer)))))

(defun egaf--popup-around-file-dialog (orig-fn &rest args)
  "Suspend open modal `egaf-popup' child-frames across native OS file dialogs."
  (let ((had-modal (and (egaf-popup-active) t)))
    (when had-modal
      (egaf--popup-on-minibuffer-setup))
    (unwind-protect
        (apply orig-fn args)
      (when had-modal
        (egaf--popup-on-minibuffer-exit)))))

(add-hook 'minibuffer-setup-hook #'egaf--popup-on-minibuffer-setup)
(add-hook 'minibuffer-exit-hook #'egaf--popup-on-minibuffer-exit)
(when (fboundp 'x-file-dialog)
  (advice-add 'x-file-dialog :around #'egaf--popup-around-file-dialog))

(defvar egaf--popup-quick-prewarm-timer nil
  "Short wall-clock timer warming the first spare popup right after mount.")

(defun egaf--popup-prewarm (&optional parent-frame max-new)
  "Pre-allocate hidden spare `child-frame' popups on PARENT-FRAME.
When MAX-NEW is a positive integer, allocate at most MAX-NEW missing slots."
  (let ((parent (or parent-frame (selected-frame)))
        (created 0))
    (when (and (not noninteractive)
               (framep parent)
               (frame-live-p parent)
               (null (frame-parent parent))
               (display-graphic-p parent))
      (dolist (slot egaf--popup-spare-slots)
        (when (and (or (null max-new) (< created max-new))
                   (null (gethash (cons parent slot) egaf--popup-pool)))
          (ignore-errors
            (let* ((resolved-style (egaf-style-resolve 'emacs nil nil nil))
                   (bg (or (plist-get resolved-style :surface-chrome)
                           (plist-get resolved-style :bg)))
                   (fg (plist-get resolved-style :text))
                   (bdr (plist-get resolved-style :border))
                   (buf (generate-new-buffer " *egaf-popup:spare*"))
                   (sc (egaf-scale parent))
                   (px-w (round (* 640.0 sc)))
                   (px-h (round (* 420.0 sc)))
                   (cframe (egaf--popup-make-child-frame parent px-w px-h bg fg bdr)))
              (with-current-buffer buf
                (setq-local mode-line-format nil
                            header-line-format nil
                            cursor-type nil
                            truncate-lines t))
              (when cframe
                (set-window-buffer (frame-root-window cframe) buf))
              (let* ((app (egaf-mount
                           :name (intern (format "egaf-popup-spare-%s" (sxhash-eq buf)))
                           :buffer buf
                           :in cframe
                           :palette 'emacs
                           :width px-w
                           :height px-h
                           :render (lambda (_a _s vw vh)
                                     (egaf-box :width vw :height vh))))
                     (spare (egaf--popup-make
                             :name slot
                             :parent-frame parent
                             :source-window (frame-selected-window parent)
                             :frame cframe
                             :buffer buf
                             :app app
                             :open-p nil
                             :width 640
                             :height 420
                             :placement 'center
                             :margin 12
                             :top-ratio 0.16)))
                ;; Keep spare child-frame strictly hidden (`visibility . nil')
                ;; and 100% opaque (`alpha . nil') across all window systems:
                ;; never set `alpha' to `0.0', which Emacs clamps to
                ;; `frame-alpha-lower-limit' (`20%') and Cocoa leaves stuck at
                ;; `0.20' when cleared to `nil'.
                (puthash (cons parent slot) spare egaf--popup-pool)
                (cl-incf created)))))))))

(defun egaf--popup-schedule-prewarm (&optional app)
  "Schedule pre-warm of spare popup child-frames for APP's host frame.
Warms 1 spare slot on a short wall-clock timer (`0.03s') so immediate first-open
clicks never stall on live-streaming apps whose activity resets idle timers,
and replenishes remaining spare slots on idle."
  (when (and (not noninteractive)
             (or (null app)
                 (and (egaf-app-p app)
                      (not (egaf-app-headless app))
                      (not (egaf-app-inline app)))))
    (let ((parent (or (and (egaf-app-p app) (egaf--app-frame app))
                      (selected-frame))))
      (when (and (framep parent)
                 (frame-live-p parent)
                 (null (frame-parent parent))
                 (display-graphic-p parent))
        (when (and (cl-every (lambda (slot)
                               (null (gethash (cons parent slot) egaf--popup-pool)))
                             egaf--popup-spare-slots)
                   (not (timerp egaf--popup-quick-prewarm-timer)))
          (setq egaf--popup-quick-prewarm-timer
                (run-at-time
                 0.03 nil
                 (lambda (pf)
                   (setq egaf--popup-quick-prewarm-timer nil)
                   (egaf--popup-prewarm pf 1))
                 parent)))
        (when (and (cl-some (lambda (slot)
                              (null (gethash (cons parent slot) egaf--popup-pool)))
                            egaf--popup-spare-slots)
                   (not (timerp egaf--popup-prewarm-timer)))
          (setq egaf--popup-prewarm-timer
                (run-with-idle-timer
                 0.18 nil
                 (lambda (pf)
                   (setq egaf--popup-prewarm-timer nil)
                   (egaf--popup-prewarm pf))
                 parent)))))))

(add-hook 'egaf-app-mount-hook #'egaf--popup-schedule-prewarm)

;;;; Public Lifecycle API

(cl-defun egaf-popup-open (&key (name 'egaf-popup) render state store styles
                                palette aesthetic typography style-overrides
                                scale
                                (width 780) (height 496)
                                (placement 'center) anchor-window
                                (margin 12) (top-ratio 0.16)
                                input-id keymap on-self-insert on-edit-key
                                on-outside-click on-close
                                (close-on-outside-click t)
                                modeless
                                resizable (min-width 240) (min-height 180)
                                (max-width 1400) (max-height 1200) on-resize
                                scrim-app backend headless parent-frame)
  "Open or reuse a floating `child-frame' EGAF popup named NAME.
RENDER is `(lambda (app style width height) -> egaf-node)'.
When MODELESS is non-nil, mounts a non-modal floating companion window that
never installs global emulation keymaps or closes on outside clicks.
When SCRIM-APP is a live non-headless `egaf-app' (and MODELESS is nil),
automatically mounts a backdrop scrim on SCRIM-APP and clears it on close.
When BACKEND is `mock', HEADLESS is non-nil, or PARENT-FRAME is non-graphic,
mounts a detached mock/headless `egaf-app' so tests and TTY sessions run
without creating OS child frames.  Returns the `egaf-popup' handle."
  (unless (functionp render)
    (user-error "egaf-popup-open requires a :render function"))
  (let* ((parent (or parent-frame
                     (and (windowp anchor-window) (window-live-p anchor-window)
                          (window-frame anchor-window))
                     (selected-frame)))
         (win (cond ((eq anchor-window 'frame) nil)
                    ((and (windowp anchor-window) (window-live-p anchor-window))
                     anchor-window)
                    (modeless nil)
                    (t (selected-window))))
         (eff-close-outside (and (not modeless) close-on-outside-click))
         (remote-info (and (not (eq backend 'mock))
                           (functionp egaf--popup-remote-session-fn)
                           (funcall egaf--popup-remote-session-fn)))
         (remote-p (not (null remote-info)))
         (remote-sess (car-safe remote-info))
         (remote-vw (nth 1 remote-info))
         (remote-vh (nth 2 remote-info))
         (mock-p (and (not remote-p)
                      (or headless
                          (eq backend 'mock)
                          noninteractive
                          (not (display-graphic-p parent)))))
         (pool-key (cons (cond (remote-p remote-sess)
                               (mock-p 'mock)
                               (t parent))
                         name))
         (popup (gethash pool-key egaf--popup-pool))
         (host-app (cond ((egaf-live-p scrim-app) scrim-app)
                         ((and (windowp win) (window-live-p win))
                          (let ((ba (buffer-local-value 'egaf--buffer-app
                                                        (window-buffer win))))
                            (and (egaf-live-p ba) ba)))
                         (t nil)))
         (eff-pal (or palette
                      (and host-app
                           (or (egaf-app-palette-spec host-app)
                               (egaf-style-get (egaf-style host-app) :palette)))
                      egaf-default-palette
                      'emacs))
         (eff-aes (or aesthetic
                      (and host-app
                           (or (egaf-app-aesthetic-spec host-app)
                               (egaf-style-get (egaf-style host-app) :aesthetic)))))
         (eff-typo (or typography
                       (and host-app
                            (or (egaf-app-typography-spec host-app)
                                (egaf-style-get (egaf-style host-app) :typography)))))
         (eff-ovr (let ((base (and host-app
                                   (copy-sequence (egaf-app-style-overrides host-app)))))
                    (if (and base style-overrides)
                        (let ((merged base)
                              (cur style-overrides))
                          (while cur
                            (setq merged (plist-put merged (car cur) (cadr cur))
                                  cur (cddr cur)))
                          merged)
                      (or style-overrides base))))
         (eff-scale (cond (scale scale)
                          ((and host-app (egaf-app-p host-app))
                           (egaf-app-scale-spec host-app))
                          (t 'inherit)))
         (resolved-style (egaf-style-resolve eff-pal eff-aes eff-ovr eff-typo))
         (bg (egaf--popup-opaque-color
              (or (plist-get resolved-style :surface-chrome)
                  (plist-get resolved-style :bg))))
         (canvas-bg (egaf--popup-opaque-color
                     (or (plist-get resolved-style :surface)
                         (plist-get resolved-style :bg))
                     bg))
         (fg (plist-get resolved-style :text))
         (bdr (plist-get resolved-style :border)))
    ;; Validate pooled handle; rebuild if app or frame died.
    (when (and popup
               (or (not (egaf-live-p (egaf-popup-app popup)))
                   (and remote-p
                        (not (equal (egaf--popup-remote-session popup) remote-sess)))
                   (and (not mock-p) (not remote-p)
                        (not (and (framep (egaf-popup-frame popup))
                                  (frame-live-p (egaf-popup-frame popup))
                                  (eq (frame-parent (egaf-popup-frame popup)) parent))))))
      (egaf-popup-destroy popup)
      (setq popup nil))
    (unless popup
      (when (and (not mock-p) (not remote-p))
        (let ((slots egaf--popup-spare-slots))
          (while (and slots (null popup))
            (let* ((slot (pop slots))
                   (spare (gethash (cons parent slot) egaf--popup-pool)))
              (when (and spare
                         (not (egaf-popup-open-p spare))
                         (egaf-live-p (egaf-popup-app spare))
                         (framep (egaf-popup-frame spare))
                         (frame-live-p (egaf-popup-frame spare))
                         (eq (frame-parent (egaf-popup-frame spare)) parent))
                (remhash (cons parent slot) egaf--popup-pool)
                (setf (egaf-popup-name spare) name)
                (when (buffer-live-p (egaf-popup-buffer spare))
                  (with-current-buffer (egaf-popup-buffer spare)
                    (rename-buffer (format " *egaf-popup:%s*" name) t)))
                (puthash pool-key spare egaf--popup-pool)
                (setq popup spare)
                (egaf--popup-schedule-prewarm)))))
        ;; If all 3 spare slots were consumed before the idle timer replenished
        ;; them and the pool already holds >= 4 closed popups on PARENT, recycle
        ;; an idle closed non-modeless popup immediately instead of paying cold
        ;; OS `make-frame' allocation latency.
        (when (null popup)
          (let ((idle-cands nil))
            (maphash
             (lambda (k v)
               (when (and (consp k)
                          (eq (car k) parent)
                          (not (memq (cdr k) egaf--popup-spare-slots))
                          (egaf-popup-p v)
                          (not (egaf-popup-open-p v))
                          (not (egaf-popup-modeless v))
                          (not (memq v egaf--popup-stack))
                          (egaf-live-p (egaf-popup-app v))
                          (framep (egaf-popup-frame v))
                          (frame-live-p (egaf-popup-frame v))
                          (eq (frame-parent (egaf-popup-frame v)) parent))
                 (push (cons k v) idle-cands)))
             egaf--popup-pool)
            (when (>= (length idle-cands) 4)
              (let* ((pick (car idle-cands))
                     (old-k (car pick))
                     (recycled (cdr pick)))
                (remhash old-k egaf--popup-pool)
                (setf (egaf-popup-name recycled) name)
                (when (buffer-live-p (egaf-popup-buffer recycled))
                  (with-current-buffer (egaf-popup-buffer recycled)
                    (rename-buffer (format " *egaf-popup:%s*" name) t)))
                (puthash pool-key recycled egaf--popup-pool)
                (setq popup recycled)))))))
    (unless popup
      (let* ((buf-name (format " *egaf-popup:%s*" name))
             (buf (generate-new-buffer buf-name))
             (sc (if remote-p 1.0 (egaf-scale parent eff-scale)))
             (px-w (round (* (float width) sc)))
             (px-h (round (* (float height) sc)))
             (cframe (unless (or mock-p remote-p)
                       (egaf--popup-make-child-frame parent px-w px-h bg fg bdr))))
        (with-current-buffer buf
          (setq-local mode-line-format nil
                      header-line-format nil
                      cursor-type nil
                      truncate-lines t))
        (when cframe
          (set-window-buffer (frame-root-window cframe) buf))
        (let ((app (egaf-mount
                    :name (intern (format "egaf-popup-%s-%s"
                                          name (sxhash-eq buf)))
                    :buffer buf
                    :in (if (or mock-p remote-p) 'detached cframe)
                    :backend (if mock-p 'mock (unless remote-p backend))
                    :headless (if remote-p t headless)
                    :palette eff-pal
                    :aesthetic eff-aes
                    :typography eff-typo
                    :style-overrides eff-ovr
                    :styles styles
                    :store store
                    :state state
                    :width px-w
                    :height px-h
                    :render render)))
          (setq popup (egaf--popup-make
                       :name name
                       :parent-frame parent
                       :source-window win
                       :frame cframe
                       :buffer buf
                       :app app
                       :width width
                       :height height
                       :placement placement
                       :margin margin
                       :top-ratio top-ratio
                       :input-id input-id))
          (puthash pool-key popup egaf--popup-pool))))
    ;; Refresh runtime state, theme, geometry, scrim, and input proxy on every open.
    (let* ((app (egaf-popup-app popup))
           (eff-scrim (and (not modeless)
                           (not remote-p)
                           (egaf-live-p scrim-app)
                           (not (egaf-headless-p scrim-app))
                           scrim-app))
           (prev-scrim (egaf-popup-scrim-app popup))
           (suspend-now (and (not remote-p) (not modeless) (egaf--popup-minibuffer-active-p))))
      (when (and (egaf-live-p prev-scrim) (not (eq prev-scrim eff-scrim)))
        (ignore-errors (egaf-overlay-clear prev-scrim :popup-scrim)))
      (setf (egaf-popup-parent-frame popup) parent
            (egaf-popup-source-window popup) win
            (egaf-popup-width popup) width
            (egaf-popup-height popup) height
            (egaf-popup-placement popup) placement
            (egaf-popup-margin popup) margin
            (egaf-popup-top-ratio popup) top-ratio
            (egaf-popup-palette popup) eff-pal
            (egaf-popup-aesthetic popup) eff-aes
            (egaf-popup-typography popup) eff-typo
            (egaf-popup-style-overrides popup) eff-ovr
            (egaf-popup-input-id popup) (unless modeless input-id)
            (egaf-popup-modeless popup) (not (null modeless))
            (egaf-popup-close-on-outside-click popup) eff-close-outside
            (egaf-popup-on-outside-click popup) on-outside-click
            (egaf-popup-scrim-app popup) eff-scrim
            (egaf-popup-on-close popup) on-close
            (egaf-popup-read-aborted popup) nil
            (egaf-popup-suspended-p popup) suspend-now
            (egaf-popup-open-p popup) t)
      (egaf--popup-mount-scrim popup t)
      (if resizable
          (puthash popup
                   (list :enabled t
                         :min-width min-width :min-height min-height
                         :max-width max-width :max-height max-height
                         :on-resize on-resize)
                   egaf--popup-resize-specs)
        (remhash popup egaf--popup-resize-specs))
      (let ((eff-render (if resizable
                            (egaf--popup-wrap-resizable-render popup render)
                          render)))
        (when (and suspend-now (not (timerp egaf--popup-minibuffer-restore-timer)))
          (setq egaf--popup-minibuffer-restore-timer
                (run-at-time 0 nil #'egaf--popup-restore-after-minibuffer)))
        (unless (eq (egaf-app-render-fn app) eff-render)
          (clrhash (egaf-app-instances app))
          (clrhash (egaf-app-scroll-offsets app))
          (clrhash (egaf-app-editable-map app))
          (setf (egaf-app-focused-id app) nil
                (egaf-app-hovered-key app) nil
                (egaf-app-hovered-keys app) nil
                (egaf-app-hovered-id app) nil
                (egaf-app-hovered-lbox app) nil
                (egaf-app-active-key app) nil))
        (setf (egaf-app-render-fn app) eff-render
              (egaf-app-scale-spec app) eff-scale
              (egaf-app-width app) (float width)
              (egaf-app-height app) (float height)
              (egaf-app-palette-spec app) eff-pal
              (egaf-app-aesthetic-spec app) eff-aes
              (egaf-app-typography-spec app) eff-typo
              (egaf-app-style-overrides app) eff-ovr
              (egaf-app-style app) resolved-style
              (egaf-app-root-dirty app) t))
      (when (and (egaf-app-canvas app)
                 (egfx-live-p (egaf-app-canvas app))
                 canvas-bg)
        (ignore-errors
          (egfx-configure (egaf-app-canvas app)
                          :background canvas-bg)))
      (when state
        (egaf-batch
          (let ((p state))
            (while p
              (egaf-set app (car p) (cadr p))
              (setq p (cddr p))))))
      (when (and (egaf-popup-frame popup) (frame-live-p (egaf-popup-frame popup)))
        (egaf--popup-apply-frame-theme (egaf-popup-frame popup) bg fg bdr))
      (if modeless
          (setf (egaf-popup-emulation-map popup) nil)
        (let* ((eff-km (if (functionp keymap) (funcall keymap app popup) keymap))
               (emap (egaf--popup-build-emulation-map
                      popup eff-km input-id on-self-insert on-edit-key
                      eff-close-outside on-outside-click)))
          (setf (egaf-popup-emulation-map popup) emap)))
      (setq egaf--popup-stack (cons popup (delq popup egaf--popup-stack)))
      (when (and input-id (not modeless))
        (setf (egaf-app-focused-id app) input-id
              (egaf-app-focus-visible app) t))
      (cond
       (remote-p
        (let* ((geom (egaf--popup-compute-box-geometry
                      remote-vw remote-vh width height placement margin top-ratio))
               (rx (nth 0 geom)) (ry (nth 1 geom))
               (rw (nth 2 geom)) (rh (nth 3 geom)))
          (puthash popup
                   (list :session remote-sess
                         :x rx :y ry :w rw :h rh
                         :vw remote-vw :vh remote-vh)
                   egaf--popup-remote-meta)
          (setf (egaf-popup-width popup) rw
                (egaf-popup-height popup) rh
                (egaf-app-cached-scale app) 1.0
                (egaf-app-width app) (float rw)
                (egaf-app-height app) (float rh))
          (when modeless
            (setf (egaf-popup-placement popup) (cons rx ry)))
          (when (functionp egaf--popup-remote-lifecycle-fn)
            (funcall egaf--popup-remote-lifecycle-fn
                     :open popup remote-sess rx ry rw rh resolved-style))))
       ((and (egaf-popup-frame popup) (frame-live-p (egaf-popup-frame popup)))
        (let ((cframe (egaf-popup-frame popup))
              (was-vis (frame-visible-p (egaf-popup-frame popup))))
          ;; 1. Pre-stage geometry and BOTH GPU scenes (popup card + backdrop
          ;;    scrim) BEFORE changing OS window visibility so zero empty or
          ;;    desynchronized frames can ever escape to WindowServer.
          (egfx-with-sync-inhibited
            (egaf--popup-position-frame popup win)
            (egaf-refresh app)
            (when (egaf-app-dirty app)
              (egaf--flush-app app))
            (when (and (egaf-live-p prev-scrim)
                       (not (eq prev-scrim eff-scrim))
                       (not (egaf-app-headless prev-scrim))
                       (egaf-app-dirty prev-scrim))
              (egaf--flush-app prev-scrim))
            (when (and (egaf-live-p eff-scrim)
                       (not (egaf-app-headless eff-scrim))
                       (egaf-app-dirty eff-scrim))
              (egaf--flush-app eff-scrim))
            ;; 2. Commit scrim drawable, child-frame visibility, and child-frame
            ;;    Metal drawable together inside one native compositor batch.
            (if suspend-now
                (when was-vis
                  (make-frame-invisible cframe t))
              (when (and (egaf-live-p prev-scrim) (not (eq prev-scrim eff-scrim)))
                (egaf--popup-flush-scrim-now prev-scrim))
              (egaf--popup-flush-scrim-now eff-scrim)
              (unless was-vis
                (make-frame-visible cframe))
              (when (and was-vis (egaf-canvas-of app) (fboundp 'egfx-present-sync))
                (ignore-errors (egfx-present-sync (egaf-canvas-of app))))
              (unless (eq window-system 'ns)
                (ignore-errors (raise-frame cframe)))
              (unless (eq (selected-frame) parent)
                (select-frame parent))
              (when (and (window-live-p win) (not (eq (selected-window) win)))
                (select-window win)))
            (when (fboundp 'egfx-refresh)
              (egfx-refresh (frame-root-window cframe))
              (when (and (egaf-live-p eff-scrim)
                         (window-live-p (egaf-app-window eff-scrim))
                         (not (eq (egaf-app-window eff-scrim) win)))
                (egfx-refresh (egaf-app-window eff-scrim)))
              (when (window-live-p win)
                (egfx-refresh win))))))
       (t
        ;; Mock / headless resize synchronization.
        (when (and (egaf-live-p prev-scrim) (not (eq prev-scrim eff-scrim)))
          (egaf--popup-flush-scrim-now prev-scrim))
        (egaf--popup-flush-scrim-now eff-scrim)
        (let ((cv (egaf-canvas-of app))
              (sc (egaf-scale parent eff-scale)))
          (setf (egaf-app-cached-scale app) sc)
          (when (and cv (fboundp 'egfx-configure))
            (ignore-errors
              (egfx-configure cv
                              :width (round (* (float width) sc))
                              :height (round (* (float height) sc))))))
        (egaf-refresh app)))
      (unless remote-p
        (when (and input-id (not modeless))
          (egaf--sync-emulation-keymaps app))
        (egaf--popup-sync-emulation)))
    popup))

(defun egaf-popup-move (popup x y)
  "Move open POPUP to parent-frame pixel coordinates `(X . Y)' and clamp.
Updates POPUP's `:placement' to the clamped `(CLAMPED-X . CLAMPED-Y)' cons
so host window resizes keep POPUP inside parent bounds, and returns that cons."
  (when (egaf-popup-p popup)
    (if-let* ((rm (and (egaf--popup-remote-session popup)
                       (gethash popup egaf--popup-remote-meta))))
        (let* ((pw (max 240 (round (or (plist-get rm :vw) 1280))))
               (ph (max 180 (round (or (plist-get rm :vh) 800))))
               (fw (max 120 (round (or (egaf-popup-width popup) (plist-get rm :w) 320))))
               (fh (max 100 (round (or (egaf-popup-height popup) (plist-get rm :h) 300))))
               (pad 4)
               (cx (max pad (min (max pad (- pw fw pad)) (round x))))
               (cy (max pad (min (max pad (- ph fh pad)) (round y))))
               (pos (cons cx cy)))
          (setf (egaf-popup-placement popup) pos)
          (plist-put rm :x cx)
          (plist-put rm :y cy)
          (when (and (egaf-popup-open-p popup)
                     (functionp egaf--popup-remote-lifecycle-fn))
            (funcall egaf--popup-remote-lifecycle-fn :move popup cx cy))
          pos)
      (let* ((parent (egaf-popup-parent-frame popup))
             (frame (egaf-popup-frame popup))
             (papp (egaf-popup-app popup))
             (sc (egaf-scale parent (and (egaf-app-p papp) (egaf-app-scale-spec papp))))
             (pad (max 2 (round (* 4.0 sc))))
             (pw (if (and (framep parent) (frame-live-p parent))
                     (max 200 (frame-pixel-width parent))
                   1600))
             (ph (if (and (framep parent) (frame-live-p parent))
                     (max 160 (frame-pixel-height parent))
                   1000))
             (fw (if (and (framep frame) (frame-live-p frame))
                     (frame-pixel-width frame)
                   (round (* (float (or (egaf-popup-width popup) 320)) sc))))
             (fh (if (and (framep frame) (frame-live-p frame))
                     (frame-pixel-height frame)
                   (round (* (float (or (egaf-popup-height popup) 300)) sc))))
             (cx (max pad (min (max pad (- pw fw pad)) (round x))))
             (cy (max pad (min (max pad (- ph fh pad)) (round y))))
             (pos (cons cx cy)))
        (setf (egaf-popup-placement popup) pos)
        (when (and (framep frame) (frame-live-p frame))
          (let ((cur (frame-position frame)))
            (unless (and (consp cur) (= (car cur) cx) (= (cdr cur) cy))
              (set-frame-position frame cx cy)
              (when (fboundp 'egfx-refresh)
                (egfx-refresh (frame-root-window frame))))))
        pos))))

(defun egaf-popup-resize (popup width height &optional placement anchor-window)
  "Resize open POPUP to WIDTH x HEIGHT logical dp and optionally update PLACEMENT."
  (when (egaf-popup-p popup)
    (setf (egaf-popup-width popup) width
          (egaf-popup-height popup) height)
    (when placement
      (setf (egaf-popup-placement popup) placement))
    (when (egaf-popup-live-p popup)
      (cond
       ((egaf--popup-remote-session popup)
        (let* ((rm (gethash popup egaf--popup-remote-meta))
               (rvw (or (plist-get rm :vw) 1280))
               (rvh (or (plist-get rm :vh) 800))
               (geom (egaf--popup-compute-box-geometry
                      rvw rvh width height
                      (egaf-popup-placement popup)
                      (egaf-popup-margin popup)
                      (egaf-popup-top-ratio popup)))
               (rx (nth 0 geom)) (ry (nth 1 geom))
               (rw (nth 2 geom)) (rh (nth 3 geom))
               (app (egaf-popup-app popup)))
          (when rm
            (plist-put rm :x rx)
            (plist-put rm :y ry)
            (plist-put rm :w rw)
            (plist-put rm :h rh))
          (setf (egaf-popup-width popup) rw
                (egaf-popup-height popup) rh
                (egaf-app-cached-scale app) 1.0
                (egaf-app-width app) (float rw)
                (egaf-app-height app) (float rh))
          (when (egaf-popup-modeless popup)
            (setf (egaf-popup-placement popup) (cons rx ry)))
          (when (functionp egaf--popup-remote-lifecycle-fn)
            (funcall egaf--popup-remote-lifecycle-fn :resize popup rx ry rw rh))))
       ((and (egaf-popup-frame popup) (frame-live-p (egaf-popup-frame popup)))
        (egfx-with-sync-inhibited
          (egaf--popup-position-frame popup anchor-window)
          (egaf-refresh (egaf-popup-app popup))
          (when (fboundp 'egfx-refresh)
            (egfx-refresh))))
       (t
        (let* ((app (egaf-popup-app popup))
               (cv (egaf-canvas-of app))
               (sc (egaf-scale (egaf-popup-parent-frame popup)
                               (and (egaf-app-p app) (egaf-app-scale-spec app)))))
          (setf (egaf-app-cached-scale app) sc
                (egaf-app-width app) (float width)
                (egaf-app-height app) (float height))
          (when (and cv (fboundp 'egfx-configure))
            (ignore-errors
              (egfx-configure cv
                              :width (round (* (float width) sc))
                              :height (round (* (float height) sc)))))
          (egaf-refresh app))))))
  popup)

(defun egaf-popup-close (popup &optional abort)
  "Hide POPUP (keeping its pooled frame warm) and restore focus/bindings.
When ABORT is non-nil, pass non-nil ABORT to POPUP's `:on-close' callback."
  (when (egaf-popup-p popup)
    (let ((was-open (egaf-popup-open-p popup))
          (rem-sess (egaf--popup-remote-session popup))
          (frame (egaf-popup-frame popup))
          (parent (egaf-popup-parent-frame popup))
          (sw (egaf-popup-source-window popup))
          (scrim (egaf-popup-scrim-app popup))
          (cb (egaf-popup-on-close popup)))
      (egaf--popup-cancel-scrim-timer popup)
      (setf (egaf-popup-open-p popup) nil
            (egaf-popup-suspended-p popup) nil
            (egaf-popup-scrim-app popup) nil
            (egaf-popup-emulation-map popup) nil)
      (setq egaf--popup-stack (delq popup egaf--popup-stack))
      (if rem-sess
          (let ((egaf--active-remote-session rem-sess))
            (when (and was-open (functionp egaf--popup-remote-lifecycle-fn))
              (funcall egaf--popup-remote-lifecycle-fn :close popup))
            (when (and was-open (functionp cb))
              (funcall cb popup abort)))
        (egaf--popup-sync-emulation)
        (when (egaf-live-p scrim)
          (ignore-errors (egaf-overlay-clear scrim :popup-scrim))
          (when (and (not (egaf-app-headless scrim))
                     (egaf-app-dirty scrim))
            (egaf--flush-app scrim)))
        (egfx-with-sync-inhibited
          (when (egaf-live-p scrim)
            (egaf--popup-flush-scrim-now scrim))
          (when (and (framep frame) (frame-live-p frame) (frame-visible-p frame))
            (make-frame-invisible frame t))
          (when was-open
            (egaf--popup-dismiss-tooltip t)
            (when (and (null (cl-find-if (lambda (p) (null (egaf--popup-remote-session p)))
                                         egaf--popup-stack))
                       (framep parent) (frame-live-p parent))
              (select-frame parent)
              (when (window-live-p sw)
                (select-window sw)))
            (when (functionp cb)
              (funcall cb popup abort))
            (when (fboundp 'egfx-refresh)
              (egfx-refresh)))))))
  nil)

(defun egaf-popup-destroy (popup-or-name &optional parent-frame)
  "Permanently unmount and delete pooled popup POPUP-OR-NAME."
  (let ((popup
         (cond
          ((egaf-popup-p popup-or-name) popup-or-name)
          (egaf--active-remote-session
           (gethash (cons egaf--active-remote-session popup-or-name)
                    egaf--popup-pool))
          (t
           (let ((p (or parent-frame (selected-frame))))
             (or (gethash (cons p popup-or-name) egaf--popup-pool)
                 (gethash (cons 'mock popup-or-name) egaf--popup-pool)))))))
    (when (egaf-popup-p popup)
      (let ((rem-sess (egaf--popup-remote-session popup)))
        (when (egaf-popup-open-p popup)
          (egaf-popup-close popup t))
        (when (and rem-sess (functionp egaf--popup-remote-lifecycle-fn))
          (funcall egaf--popup-remote-lifecycle-fn :destroy popup))
        (remhash popup egaf--popup-remote-meta))
      (let (drop-keys)
        (maphash (lambda (k v) (when (eq v popup) (push k drop-keys)))
                 egaf--popup-pool)
        (dolist (k drop-keys)
          (remhash k egaf--popup-pool)))
      (when (egaf-live-p (egaf-popup-app popup))
        (ignore-errors (egaf-unmount (egaf-popup-app popup))))
      (when (and (framep (egaf-popup-frame popup))
                 (frame-live-p (egaf-popup-frame popup)))
        (ignore-errors (delete-frame (egaf-popup-frame popup))))
      (when (and (bufferp (egaf-popup-buffer popup))
                 (buffer-live-p (egaf-popup-buffer popup)))
        (ignore-errors (kill-buffer (egaf-popup-buffer popup))))
      (setf (egaf-popup-frame popup) nil
            (egaf-popup-app popup) nil
            (egaf-popup-buffer popup) nil)))
  nil)

(defun egaf-popup-finish (popup value)
  "Resolve a blocking `egaf-popup-read' POPUP with VALUE and close it."
  (when (egaf-popup-p popup)
    (setf (egaf-popup-read-result popup) value
          (egaf-popup-read-aborted popup) nil)
    (let ((tag (egaf-popup-read-tag popup)))
      (egaf-popup-close popup nil)
      (when tag
        (throw tag (cons 'ok value)))))
  value)

(defun egaf-popup-abort (popup)
  "Abort POPUP; exits blocking `egaf-popup-read' or closes a modeless popup."
  (when (egaf-popup-p popup)
    (setf (egaf-popup-read-aborted popup) t)
    (let ((tag (egaf-popup-read-tag popup)))
      (egaf-popup-close popup t)
      (when tag
        (throw tag '(abort . nil)))))
  nil)

(defun egaf--popup-dispatch-key (popup kstr)
  "Dispatch remote key chord KSTR onto open POPUP's emulation map or app."
  (when (and (egaf-popup-live-p popup) (stringp kstr) (not (string-empty-p kstr)))
    (let* ((km (egaf-popup-emulation-map popup))
           (vec (ignore-errors (kbd kstr)))
           (cmd (and (keymapp km) vec (> (length vec) 0)
                     (let ((b (lookup-key km vec)))
                       (or (and (commandp b) b)
                           (and (= (length kstr) 1)
                                (>= (aref kstr 0) 128)
                                (let ((def (lookup-key km [t])))
                                  (and (commandp def) def)))))))
           (papp (egaf-popup-app popup)))
      (cond
       ((commandp cmd)
        (let ((last-command-event
               (if (= (length kstr) 1)
                   (aref kstr 0)
                 (aref vec (1- (length vec))))))
          (call-interactively cmd))
        t)
       ((egaf-live-p papp)
        (if (and (not (egaf--focused-editable-entry papp))
                 (member kstr '("<escape>" "ESC" "C-g")))
            (egaf-popup-abort popup)
          (egaf-dispatch-key papp kstr))
        t)
       (t nil)))))

(defun egaf-popup-read (&rest open-args)
  "Open a floating EGAF popup with OPEN-ARGS and block until resolved.
Returns the value passed to `egaf-popup-finish', or signals `quit' when
aborted via `egaf-popup-abort' (`ESC' / `C-g' / outside click).  Supports
re-entrant nesting and non-blocking event-loop pumping for remote sessions."
  (let* ((tag (make-symbol "egaf-popup-read"))
         (popup (apply #'egaf-popup-open open-args))
         (rem-sess (egaf--popup-remote-session popup))
         (outcome nil))
    (setf (egaf-popup-read-tag popup) tag
          (egaf-popup-read-result popup) nil
          (egaf-popup-read-aborted popup) nil)
    (unwind-protect
        (setq outcome
              (catch tag
                (if rem-sess
                    (progn
                      (while (and (egaf-popup-open-p popup)
                                  (or (null egaf--popup-remote-live-fn)
                                      (funcall egaf--popup-remote-live-fn popup)))
                        (accept-process-output nil 0.03))
                      (if (egaf-popup-read-aborted popup)
                          '(abort . nil)
                        (cons 'ok (egaf-popup-read-result popup))))
                  (recursive-edit)
                  '(abort . nil))))
      (setf (egaf-popup-read-tag popup) nil)
      (when (egaf-popup-open-p popup)
        (egaf-popup-close popup (not (eq (car-safe outcome) 'ok)))))
    (if (eq (car-safe outcome) 'ok)
        (cdr outcome)
      (signal 'quit nil))))

(provide 'egaf-popup)
;;; egaf-popup.el ends here
