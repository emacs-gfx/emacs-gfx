;;; egaf-theme.el --- OKLCH host-adaptive theme palette & WCAG contrast engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Host-adaptive OKLCH semantic color engine and WCAG AA contrast / legibility
;; utilities for EGAF.  Samples the active Emacs frame faces (or explicit color
;; seeds), calms oversaturated dark-mode accents in OKLCH space, enforces WCAG
;; legibility, and updates reactively on Emacs theme switches.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'egaf-signal)

(defun egaf-theme-token (key fallback &optional transform)
  "Construct a deferred theme token reference for KEY with FALLBACK."
  (list 'egaf-theme-token key fallback transform))

(defun egaf-theme-token-p (value)
  "Return non-nil when VALUE is a deferred `egaf-theme-token' form."
  (and (consp value) (eq (car value) 'egaf-theme-token)))

(defvar egaf--headless-theme-mode nil
  "Optional `dark' or `light' override on non-graphic headless hosts.")

(defun egaf-theme-current-mode (&optional frame)
  "Return `dark' or `light' for FRAME's current background mode."
  (let ((f (or frame (selected-frame))))
    (if (and (not (display-graphic-p f))
             (memq egaf--headless-theme-mode '(dark light)))
        egaf--headless-theme-mode
      (let ((bg-mode (frame-parameter f 'background-mode)))
        (if (eq bg-mode 'light) 'light 'dark)))))

(defun egaf-appearance (&optional frame)
  "Return system/frame appearance (`dark' or `light') for FRAME."
  (let ((ns-app (frame-parameter (or frame (selected-frame)) 'ns-appearance)))
    (cond
     ((eq ns-app 'light) 'light)
     ((eq ns-app 'dark) 'dark)
     (t (egaf-theme-current-mode frame)))))



(defconst egaf--style-palette
  '(:ui-fg "#252A2E"
    :ui-bg "#FFFDF8"
    :ui-border "#687386"
    :ui-muted-fg "#526174"
    :ui-danger-fg "#FF6B6B"
    :ui-success-fg "#2F6B43"
    :ui-success-bg "#DCEBDD"
    :ui-success-border "#6D8A73"
    :ui-danger-bg "#FFF0F0"
    :ui-danger-border "#CF6A6A"
    :ui-warning-fg "#8A4B08"
    :ui-warning-bg "#FFF3D6"
    :ui-warning-border "#D99A2B"
    :ui-info-fg "#155E75"
    :ui-info-bg "#E0F2FE"
    :ui-info-border "#38A3C7"
    :ui-disabled-fg "#687386"
    :ui-disabled-bg "#E5E7EB"
    :ui-disabled-border "#9CA3AF"
    ;; Buttons and selection controls are tonal pills: primary fills the
    ;; accent, secondary and selected states use its soft tint.
    :ui-button-primary-fg "#FFFFFF"
    :ui-button-primary-bg "#2F6FE4"
    :ui-button-primary-hover-bg (egaf-theme-token :ui-button-primary-bg "#2F6FE4"
                                                   egaf--state-hover-deepen)
    :ui-button-secondary-fg "#1F4FB0"
    :ui-button-secondary-bg "#DCE7FA"
    :ui-button-secondary-hover-bg (egaf-theme-token :ui-button-secondary-bg "#DCE7FA"
                                                     egaf--state-hover-shift)
    :ui-button-ghost-fg "#252A2E"
    :ui-button-ghost-hover-bg (egaf-theme-token :ui-bg "#FFFDF8"
                                                 egaf--state-hover-shift)
    :ui-checkbox-enabled-fg "#252A2E"
    :ui-checkbox-disabled-fg "#6B7280"
    :ui-table-border "#687386"
    :ui-table-selected-fg "#1F4FB0"
    :ui-table-selected-bg "#DCE7FA"
    :ui-data-grid-error-fg "#FF6B6B"
    :ui-pagination-muted-fg "#526174"
    :ui-panel-fg "#252A2E"
    :ui-panel-bg "#FFFDF8"
    :ui-panel-hover-bg (egaf-theme-token :ui-panel-bg "#FFFDF8"
                                         egaf--state-hover-shift)
    :ui-panel-border "#687386"
    ;; Desktop surface tokens.  Bars, windows, dividers and pickers read
    ;; these so a Desktop Theme restyles the whole shell through paint slots.
    :ui-accent "#2F6FE4"
    :ui-accent-fg "#FFFFFF"
    :ui-accent-soft-bg "#DCE7FA"
    :ui-shell-bg "#E3E9F0"
    :ui-shell-fg "#16202C"
    :ui-shell-muted-fg "#66727F"
    :ui-shell-item-fg "#4A5664"
    :ui-shell-item-minimized-fg "#98A3AF"
    :ui-window-bg "#FFFFFF"
    :ui-window-fg "#16202C"
    :ui-window-border "#D6DEE7"
    :ui-window-title-bg "#F7F9FC"
    :ui-window-title-fg "#7B8794"
    :ui-window-title-active-fg "#16202C"
    :ui-divider-bg "#DCE3EB"
    :ui-search-bg "#EEF2F6"
    :ui-search-fg "#16202C"
    :ui-picker-item-bg "#F7F9FC"
    :ui-picker-item-fg "#16202C"
    :ui-picker-item-muted-fg "#66727F"
    :ui-cue-inactive-bg "#EFF1F4"
    :ui-cue-inactive-fg "#656D76"
    :ui-cue-inactive-border "#D0D7DE"
    :ui-cue-calm-bg "#F3F4F6"
    :ui-cue-calm-fg "#4B5563"
    :ui-cue-calm-border "#D0D7DE"
    :ui-cue-active-bg "#DCE7FA"
    :ui-cue-active-fg "#2F6FE4"
    :ui-cue-active-border "#7BA3EC"
    :ui-cue-flash-bg "#2F6FE4"
    :ui-cue-flash-fg "#FFFFFF"
    :ui-cue-flash-border "#2F6FE4"
    :ui-region-active-border "#7BA3EC"
    :ui-region-flash-border "#2F6FE4")
  "Fallback values for semantic tokens used by EGAF UI Components.")

(defun egaf--style-tokens (&rest keys)
  "Return deferred EGAF Theme values for private catalog token KEYS."
  (let (result)
    (dolist (key keys result)
      (setq result
            (plist-put
             result key
             (egaf-theme-token key (plist-get egaf--style-palette key)))))))

(defun egaf--style-token (key)
  "Return the deferred EGAF Theme value for private catalog token KEY."
  (egaf-theme-token key (plist-get egaf--style-palette key)))

(defun egaf--color-hex (color)
  "Return COLOR as #RRGGBB, or nil when Emacs cannot resolve it.
A `#RRGGBB' string is read as it stands.  A face may name its colour, as the
moccasin a string inherits from a theme does, and a name goes through Emacs'
colour table; that table answers in a terminal's own colours, which is why the
hex form is read directly instead of through it."
  (when (stringp color)
    (cond
     ((string-match "\\`#[0-9a-fA-F]\\{6\\}\\'" color) (upcase color))
     (t (when-let* ((channels (ignore-errors (color-name-to-rgb color))))
          (when (cl-every #'numberp channels)
            (apply #'format "#%02X%02X%02X"
                   (mapcar (lambda (channel)
                             (let ((scaled (if (> channel 1.0)
                                               (/ channel 65535.0)
                                             channel)))
                               (max 0 (min 255 (round (* scaled 255))))))
                           channels))))))))

(defun egaf--color-luminance (color)
  "Return the relative luminance of COLOR, or nil when Emacs cannot resolve it.
The channels are linearised the way WCAG defines them, because the contrast
ratio below is only meaningful on that scale."
  (when-let* ((channels (egaf--color-channels (egaf--color-hex color))))
    (cl-destructuring-bind (red green blue) channels
      (let ((linear (lambda (value)
                      (let ((scaled (/ value 255.0)))
                        (if (<= scaled 0.04045)
                            (/ scaled 12.92)
                          (expt (/ (+ scaled 0.055) 1.055) 2.4))))))
        (+ (* 0.2126 (funcall linear red))
           (* 0.7152 (funcall linear green))
           (* 0.0722 (funcall linear blue)))))))

(defun egaf-color-contrast (from to)
  "Return the WCAG contrast ratio between FROM and TO, from 1 to 21.
Either colour may be written the way Emacs resolves colours, `#RRGGBB' or a
name such as `moccasin'; one Emacs cannot resolve has no measurable contrast
and answers 0, which reads as a colour nobody checked."
  (let ((first (egaf--color-luminance from))
        (second (egaf--color-luminance to)))
    (if (and first second)
        (/ (+ (max first second) 0.05) (+ (min first second) 0.05))
      0)))

(defvar egaf--color-legible-cache (make-hash-table :test #'equal)
  "Readable variants of a colour on a surface, keyed by the three inputs.")

(defun egaf-color-legible (color background &optional ratio)
  "Return COLOR made readable on BACKGROUND, keeping its hue.
A syntax colour written for one page disappears on another: the pale pink a
dark theme gives strings vanishes on a white page.  COLOR is mixed toward
black on a light surface and toward white on a dark one, in steps, until it
reaches RATIO (default 4.5, the WCAG AA ratio for body text); a colour that
already passes, and a colour in any spelling other than #RRGGBB, comes back
unchanged.  The answer is cached per (COLOR BACKGROUND RATIO), because a page
re-renders its code blocks on every repaint."
  (let* ((target (or ratio 4.5))
         (start (egaf--color-hex color))
         (surface (egaf--color-hex background)))
    (or (gethash (list color background target) egaf--color-legible-cache)
        (puthash (list color background target)
                 (if (or (not start) (not surface)
                         (>= (egaf-color-contrast start surface) target))
                     color
                   (let* ((toward (if (>= (or (egaf--color-luminance surface) 0) 0.5)
                                      "#000000" "#FFFFFF"))
                          (ink start)
                          (step 0.08))
                     (while (and (< step 1.0)
                                 (< (egaf-color-contrast ink surface) target))
                       (setq ink (egaf-theme--color-mix start toward step))
                       (setq step (+ step 0.08)))
                     (if (>= (egaf-color-contrast ink surface) target)
                         ink
                       toward)))
                 egaf--color-legible-cache))))

(defun egaf-theme--color-mix (from to amount)
  "Return FROM mixed AMOUNT of the way toward TO.
Both colors are #RRGGBB strings; a color in any other spelling is returned
unchanged, which keeps a Theme that uses a named color usable."
  (let ((start (egaf--color-channels from))
        (end (egaf--color-channels to)))
    (if (and start end)
        (apply #'format "#%02X%02X%02X"
               (cl-mapcar (lambda (a b)
                            (max 0 (min 255 (round (+ a (* (- b a) amount))))))
                          start end))
      from)))

(defun egaf--color-channels (color)
  "Return COLOR's (RED GREEN BLUE) channels as numbers, or nil."
  (when (and (stringp color)
             (string-match
              "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'"
              color))
    (list (string-to-number (match-string 1 color) 16)
          (string-to-number (match-string 2 color) 16)
          (string-to-number (match-string 3 color) 16))))



;;; Application palettes

(defconst egaf--theme-roles
  '(:bg :fg :panel :track :border :muted :dim :accent :accent-fg :accent-soft
        :success :success-bg :success-border :warning :warning-bg :warning-border
        :danger :danger-bg :danger-border :info :info-bg :info-border
        :important :important-bg :important-border)
  "Palette roles `egaf-theme-tokens' accepts.")

(defconst egaf--theme-status-colors
  '((:success "#1A7F37" "#3FB950")
    (:warning "#9A6700" "#D29922")
    (:danger "#D1242F" "#F85149")
    (:important "#8250DF" "#A371F7"))
  "Status colors for light and dark backgrounds when a palette omits them.")

(defun egaf--theme-palette-roles (palette)
  "Return PALETTE's roles with every omitted role derived.
PALETTE must name `:bg' and `:fg' as #RRGGBB strings unless every derived
role is supplied too."
  (unless (and (proper-list-p palette) (cl-evenp (length palette)))
    (signal 'wrong-type-argument (list 'plistp palette)))
  (cl-loop for (role value) on palette by #'cddr
           do (unless (memq role egaf--theme-roles)
                (signal 'wrong-type-argument
                        (list (cons 'member egaf--theme-roles) role)))
           do (unless (stringp value)
                (signal 'wrong-type-argument (list 'stringp role value))))
  (dolist (role '(:bg :fg))
    (unless (plist-get palette role)
      (signal 'wrong-type-argument (list 'stringp role nil))))
  (let* ((roles (copy-sequence palette))
         (get (lambda (role) (plist-get roles role)))
         (default (lambda (role value)
                    (unless (plist-get roles role)
                      (setq roles (plist-put roles role value)))))
         (bg (funcall get :bg))
         (fg (funcall get :fg))
         (dark (< (or (egaf--color-luminance bg) 1.0) 0.5)))
    (funcall default :panel bg)
    (funcall default :track (funcall get :panel))
    (funcall default :border (egaf-theme--color-mix bg fg 0.18))
    (funcall default :muted (egaf-theme--color-mix fg bg 0.35))
    (funcall default :dim (funcall get :muted))
    (funcall default :accent fg)
    (funcall default :accent-fg "#FFFFFF")
    (funcall default :accent-soft (egaf-theme--color-mix bg (funcall get :accent) 0.16))
    (dolist (status egaf--theme-status-colors)
      (funcall default (car status) (if dark (nth 2 status) (nth 1 status))))
    (funcall default :info (funcall get :accent))
    (dolist (status '(:success :warning :danger :info :important))
      (let ((color (funcall get status))
            (name (substring (symbol-name status) 1)))
        (funcall default (intern (format ":%s-bg" name))
                 (egaf-theme--color-mix bg color 0.12))
        (funcall default (intern (format ":%s-border" name))
                 (egaf-theme--color-mix bg color 0.35))))
    roles))

(defun egaf-theme-tokens (palette)
  "Return the catalog Theme tokens for application PALETTE.
PALETTE is a plist of #RRGGBB color roles.  `:bg' (the application
surface) and `:fg' (its text) are required.  Optional roles, each derived
when omitted: `:panel' (raised surfaces, default `:bg'), `:track'
\(progress and range tracks, default `:panel'), `:border' (lines),
`:muted' (secondary text), `:dim' (disabled text, default `:muted'),
`:accent' (default `:fg'), `:accent-fg' (text on the accent, default
white), `:accent-soft' (selection and tonal fills), and `:success',
`:warning', `:danger', `:info' and `:important' (default status hues),
each with a `-bg' and `-border' variant.  The result maps these roles
onto every color token the catalog components read, so an application
provides one coherent palette instead of listing each token.  An
application that wants a different value for one token puts that token
before the result when it provides the Theme; the first value of a key
wins."
  (let* ((roles (egaf--theme-palette-roles palette))
         (role (lambda (name) (plist-get roles name)))
         (bg (funcall role :bg)) (fg (funcall role :fg))
         (panel (funcall role :panel)) (track (funcall role :track))
         (border (funcall role :border)) (muted (funcall role :muted))
         (dim (funcall role :dim)) (accent (funcall role :accent))
         (accent-fg (funcall role :accent-fg))
         (accent-soft (funcall role :accent-soft)))
    (list :ui-fg fg :ui-bg bg :ui-border border :ui-muted-fg muted
          :ui-disabled-fg dim :ui-disabled-bg panel :ui-disabled-border border
          :ui-accent accent :ui-accent-fg accent-fg :ui-accent-soft-bg accent-soft
          :ui-button-primary-fg accent-fg :ui-button-primary-bg accent
          :ui-button-secondary-fg accent :ui-button-secondary-bg accent-soft
          :ui-button-ghost-fg muted
          :ui-success-fg (funcall role :success)
          :ui-success-bg (funcall role :success-bg)
          :ui-success-border (funcall role :success-border)
          :ui-warning-fg (funcall role :warning)
          :ui-warning-bg (funcall role :warning-bg)
          :ui-warning-border (funcall role :warning-border)
          :ui-danger-fg (funcall role :danger)
          :ui-danger-bg (funcall role :danger-bg)
          :ui-danger-border (funcall role :danger-border)
          :ui-info-fg (funcall role :info)
          :ui-info-bg (funcall role :info-bg)
          :ui-info-border (funcall role :info-border)
          :ui-important-fg (funcall role :important)
          :ui-important-bg (funcall role :important-bg)
          :ui-important-border (funcall role :important-border)
          :ui-panel-fg fg :ui-panel-bg panel
          :ui-panel-hover-bg (if (and track (not (string-equal-ignore-case track panel)))
                                 track
                               (egaf--state-hover-shift panel))
          :ui-panel-border border
          :ui-divider-bg border
          :ui-progress-track track :ui-range-track track :ui-range-fill accent
          :ui-table-border border :ui-table-selected-fg accent
          :ui-table-selected-bg accent-soft
          :ui-shell-bg panel :ui-shell-fg fg :ui-shell-muted-fg muted
          :ui-shell-item-fg muted :ui-shell-item-minimized-fg dim
          :ui-window-bg bg :ui-window-fg fg :ui-window-border border
          :ui-window-title-bg panel :ui-window-title-fg muted
          :ui-window-title-active-fg fg
          :ui-picker-item-bg panel :ui-picker-item-fg fg
          :ui-picker-item-muted-fg muted
          :ui-pagination-muted-fg muted
          :ui-data-grid-error-fg (funcall role :danger)
          :ui-checkbox-enabled-fg fg :ui-checkbox-disabled-fg dim
          :ui-cue-inactive-bg track
          :ui-cue-inactive-fg muted
          :ui-cue-inactive-border border
          :ui-cue-calm-bg (egaf-theme--color-mix track bg 0.25)
          :ui-cue-calm-fg (egaf-theme--color-mix fg muted 0.55)
          :ui-cue-calm-border border
          :ui-cue-active-bg accent-soft
          :ui-cue-active-fg accent
          :ui-cue-active-border (egaf-theme--color-mix border accent 0.45)
          :ui-cue-flash-bg accent
          :ui-cue-flash-fg accent-fg
          :ui-cue-flash-border accent
          :ui-region-active-border (egaf-theme--color-mix border accent 0.42)
          :ui-region-flash-border accent)))

(defun egaf--state-hover-step (color amount)
  "Return COLOR stepped AMOUNT away from mid grey for a hover fill.
A dark surface gets a darker fill and a light one a lighter fill, so the
fill moves away from the label a themed application paints on it instead
of toward it: the label keeps at least its resting contrast, and one
control adapts to both palettes instead of repeating one fixed tint.  A
surface already near the light or dark extreme steps the other way so the
hover stays visibly distinct."
  (if-let* ((luminance (egaf--color-luminance color)))
      (let* ((dark-p (< luminance 0.5))
             (extreme-p (or (<= luminance 0.02) (>= luminance 0.98)))
             (target (if (eq dark-p extreme-p) "#FFFFFF" "#000000"))
             (fill (egaf-theme--color-mix color target amount)))
        (if (string-equal-ignore-case fill color)
            (egaf-theme--color-mix color (if (equal target "#FFFFFF") "#000000" "#FFFFFF") amount)
          fill))
    color))

(defun egaf--state-hover-shift (color)
  "Return COLOR shifted for a tonal or ghost control's hover fill."
  (egaf--state-hover-step color 0.06))

(defun egaf--state-hover-deepen (color)
  "Return COLOR shifted for a filled control's hover fill.
The filled-control path shares the distance rule with tonal and ghost
controls, so a filled label keeps its contrast in a light or a dark
palette; the historical name is kept for its callers."
  (egaf--state-hover-step color 0.12))

(defun egaf--style-border (value &optional width)
  "Return canonical border VALUE from a semantic EGAF Theme value.
Optional WIDTH is the border thickness in pixels (default 1)."
  (let ((px (or width 1)))
    (cond
     ((egaf-theme-token-p value)
      (egaf-theme-token (nth 1 value) (nth 2 value)
                        (lambda (color) (egaf--style-border color px))))
     ((and (stringp value)
           (string-match-p "\\`#[[:xdigit:]]+\\'" value))
      (list (list 'px px) 'solid value))
     (t value))))




(defvar egaf-host-theme--epoch
  (egaf-ref 0 :name 'egaf-host-theme-epoch)
  "Reactive counter bumped when Emacs enables or disables a theme.")

(defvar egaf-host-theme--epoch-counter 0
  "Monotonic integer mirroring `egaf-host-theme--epoch' without tracking.")

(defvar egaf-host-theme--cache (make-hash-table :test #'equal)
  "Bounded cache mapping (SIGNATURE . OPTIONS) to derived palette plists.")

(defconst egaf-host-theme--cache-limit 128
  "Maximum cached palette entries before clearing.")

(defconst egaf-host-theme--palette-options
  '(:mode :frame :bg :fg :surface-1 :surface-2 :surface-3 :sunken
    :ink-2 :ink-3 :border :border-subtle :border-strong :select :hover :track
    :accent :accent-fg :accent-soft :accent-border
    :ok :ok-soft :ok-border
    :warn :warn-soft :warn-border
    :danger :danger-soft :danger-border
    :info :info-soft :info-border
    :important :important-soft :important-border
    :curated :calm-dark :aliases :extras)
  "Accepted option keywords for `egaf-host-theme-palette'.")

(defconst egaf-host-theme--css-var-map
  '((:surface-0 . --egaf-surface-0)
    (:surface-1 . --egaf-surface-1)
    (:surface-2 . --egaf-surface-2)
    (:surface-3 . --egaf-surface-3)
    (:surface-chrome . --egaf-surface-chrome)
    (:sunken . --egaf-sunken)
    (:ink-1 . --egaf-ink-1)
    (:ink-2 . --egaf-ink-2)
    (:ink-3 . --egaf-ink-3)
    (:border . --egaf-border)
    (:border-subtle . --egaf-border-subtle)
    (:border-strong . --egaf-border-strong)
    (:accent . --egaf-accent)
    (:accent-fg . --egaf-accent-fg)
    (:accent-soft . --egaf-accent-soft)
    (:ok . --egaf-ok)
    (:ok-soft . --egaf-ok-soft)
    (:warn . --egaf-warn)
    (:warn-soft . --egaf-warn-soft)
    (:danger . --egaf-danger)
    (:danger-soft . --egaf-danger-soft)
    (:info . --egaf-info)
    (:info-soft . --egaf-info-soft)
    (:important . --egaf-important)
    (:important-soft . --egaf-important-soft)
    (:select . --egaf-select)
    (:hover . --egaf-hover)
    (:track . --egaf-track))
  "Mapping from semantic palette keys to `--egaf-*' ECSS custom properties.")

(defun egaf-host-theme--on-theme-change (&rest _)
  "Clear cached palettes and notify reactive theme consumers."
  (clrhash egaf-host-theme--cache)
  (when (egaf-ref-p egaf-host-theme--epoch)
    (ignore-errors
      (egaf-batch
       (setf (egaf-value egaf-host-theme--epoch)
             (cl-incf egaf-host-theme--epoch-counter))))))

(add-hook 'enable-theme-functions #'egaf-host-theme--on-theme-change)
(add-hook 'disable-theme-functions #'egaf-host-theme--on-theme-change)

;;; Color normalization & OKLab / OKLCH math

(defun egaf-host-theme--hex (color)
  "Normalize COLOR to `#RRGGBB', or return nil when unspecified or invalid.
Resolves `#RRGGBB', `#RGB' and X11 names directly from `color-name-rgb-alist'
before consulting the frame palette so batch and GUI sessions agree."
  (when (and (stringp color)
             (not (equal color "unspecified"))
             (not (string-prefix-p "unspecified-" color)))
    (cond
     ((string-match
       "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'"
       color)
      color)
     ((string-match
       "\\`#\\([[:xdigit:]]\\)\\([[:xdigit:]]\\)\\([[:xdigit:]]\\)\\'"
       color)
      (let ((r (match-string 1 color))
            (g (match-string 2 color))
            (b (match-string 3 color)))
        (format "#%s%s%s%s%s%s" r r g g b b)))
     ((when-let* ((entry (assoc-string color color-name-rgb-alist t)))
        (cl-destructuring-bind (r g b) (cdr entry)
          (format "#%02X%02X%02X" (ash r -8) (ash g -8) (ash b -8)))))
     (t (egaf--color-hex color)))))

(defun egaf-host-theme--srgb-to-linear (c)
  "Convert sRGB channel C in [0, 1] to linear light."
  (if (<= c 0.04045)
      (/ c 12.92)
    (expt (/ (+ c 0.055) 1.055) 2.4)))

(defun egaf-host-theme--linear-to-srgb (c)
  "Convert linear light C to sRGB channel clamped to [0, 1]."
  (let ((x (max 0.0 (min 1.0 c))))
    (if (<= x 0.0031308)
        (* 12.92 x)
      (- (* 1.055 (expt x (/ 1.0 2.4))) 0.055))))

(defun egaf-host-theme--cbrt (x)
  "Return the real cube root of X."
  (cond ((= x 0.0) 0.0)
        ((< x 0.0) (- (expt (- x) (/ 1.0 3.0))))
        (t (expt x (/ 1.0 3.0)))))

(defun egaf-host-theme--hex-to-oklch (hex)
  "Return (L C H) in OKLCH space for `#RRGGBB' string HEX, or nil."
  (when-let* ((channels (egaf--color-channels hex)))
    (let* ((r (egaf-host-theme--srgb-to-linear (/ (nth 0 channels) 255.0)))
           (g (egaf-host-theme--srgb-to-linear (/ (nth 1 channels) 255.0)))
           (b (egaf-host-theme--srgb-to-linear (/ (nth 2 channels) 255.0)))
           (l (egaf-host-theme--cbrt (+ (* 0.4122214708 r)
                                           (* 0.5363325363 g)
                                           (* 0.0514459929 b))))
           (m (egaf-host-theme--cbrt (+ (* 0.2119034982 r)
                                           (* 0.6806995451 g)
                                           (* 0.1073969566 b))))
           (s (egaf-host-theme--cbrt (+ (* 0.0883024619 r)
                                           (* 0.2817188376 g)
                                           (* 0.6299787005 b))))
           (L (+ (* 0.2104542553 l) (* 0.7936177850 m) (* -0.0040720468 s)))
           (a (+ (* 1.9779984951 l) (* -2.4285922050 m) (* 0.4505937099 s)))
           (bk (+ (* 0.0259040371 l) (* 0.7827717662 m) (* -0.8086757660 s)))
           (C (sqrt (+ (* a a) (* bk bk))))
           (H (atan bk a)))
      (list L C H))))

(defun egaf-host-theme--oklch-to-hex (L C H)
  "Convert OKLCH (L C H) back to `#RRGGBB', clamping to the sRGB gamut."
  (let* ((a (* C (cos H)))
         (bk (* C (sin H)))
         (l (+ L (* 0.3963377774 a) (* 0.2158037573 bk)))
         (m (+ L (* -0.1055613458 a) (* -0.0638541728 bk)))
         (s (+ L (* -0.0894841775 a) (* -1.2914855480 bk)))
         (l3 (* l l l))
         (m3 (* m m m))
         (s3 (* s s s))
         (r (egaf-host-theme--linear-to-srgb
             (+ (* 4.0767416621 l3) (* -3.3077115913 m3) (* 0.2309699292 s3))))
         (g (egaf-host-theme--linear-to-srgb
             (+ (* -1.2684380046 l3) (* 2.6097574011 m3) (* -0.3413193965 s3))))
         (b (egaf-host-theme--linear-to-srgb
             (+ (* -0.0041960863 l3) (* -0.7034186147 m3) (* 1.7076147010 s3)))))
    (format "#%02X%02X%02X"
            (max 0 (min 255 (round (* r 255.0))))
            (max 0 (min 255 (round (* g 255.0))))
            (max 0 (min 255 (round (* b 255.0)))))))

(defun egaf-host-theme--oklch-step (hex delta-l &optional chroma-scale)
  "Step `#RRGGBB' HEX by perceptual DELTA-L in OKLCH while locking its Hue.
Scales Chroma by CHROMA-SCALE (default 1.0) and reflects gently near OLED black
or pure white extremes so derived surfaces never crush or shift hue."
  (let ((ok (and (stringp hex) (egaf-host-theme--hex-to-oklch hex))))
    (if (not ok)
        hex
      (cl-destructuring-bind (L0 C0 H0) ok
        (let* ((eff-dl (cond
                        ((and (< delta-l 0.0) (< (+ L0 delta-l) 0.13))
                         (* -0.85 delta-l))
                        ((and (> delta-l 0.0) (> (+ L0 delta-l) 0.985))
                         (* -0.75 delta-l))
                        (t delta-l)))
               (L1 (max 0.08 (min 0.992 (+ L0 eff-dl))))
               (C1 (if (< C0 0.004)
                       0.0
                     (max 0.0 (min 0.09 (* C0 (or chroma-scale 1.0)))))))
          (egaf-host-theme--oklch-to-hex L1 C1 H0))))))

(defun egaf-host-theme--harmonious-bg (candidate anchor-hex min-dl max-dl)
  "Return CANDIDATE hex when its OKLCH hue and chroma match ANCHOR-HEX."
  (let ((c-hex (egaf-host-theme--hex candidate))
        (a-hex (egaf-host-theme--hex anchor-hex)))
    (when (and c-hex a-hex)
      (let ((ok-c (egaf-host-theme--hex-to-oklch c-hex))
            (ok-a (egaf-host-theme--hex-to-oklch a-hex)))
        (when (and ok-c ok-a)
          (cl-destructuring-bind (Lc Cc Hc) ok-c
            (cl-destructuring-bind (La Ca Ha) ok-a
              (let* ((dl (abs (- Lc La)))
                     (dc (abs (- Cc Ca)))
                     (raw-dh (abs (- Hc Ha)))
                     (dh (min raw-dh (abs (- (* 2.0 float-pi) raw-dh)))))
                (when (and (>= dl min-dl)
                           (<= dl max-dl)
                           (<= dc 0.032)
                           (or (< Cc 0.010) (< Ca 0.010) (<= dh 0.45)))
                  c-hex)))))))))

(defun egaf-host-theme--calm (color surface dark-p &optional min-ratio)
  "Calm overly saturated dark-mode COLOR in OKLCH and enforce WCAG legibility.
Preserves hue while capping chroma and lightness on dark surfaces so neon
theme faces become comfortable accents that still pass MIN-RATIO over SURFACE."
  (let* ((hex (egaf-host-theme--hex color))
         (bg (egaf-host-theme--hex surface))
         (ratio (or min-ratio (if dark-p 4.5 4.8))))
    (if (not (and hex bg))
        (or hex color)
      (let ((calmed
             (if (and dark-p (egaf-host-theme--hex-to-oklch hex))
                 (cl-destructuring-bind (L C H) (egaf-host-theme--hex-to-oklch hex)
                   (if (or (> C 0.165) (> L 0.80))
                       (egaf-host-theme--oklch-to-hex (min L 0.80) (min C 0.165) H)
                     hex))
               hex)))
        (egaf-color-legible calmed bg ratio)))))

(defun egaf-host-theme--legible-on (color surfaces ratio)
  "Tighten COLOR so it reaches RATIO contrast against every surface in SURFACES."
  (let ((c (or (egaf-host-theme--hex color) color)))
    (dolist (s surfaces c)
      (when-let* ((bg (egaf-host-theme--hex s)))
        (setq c (egaf-color-legible c bg ratio))))))

(defun egaf-host-theme--best-fg (bg)
  "Return high-contrast text color (`#FFFFFF' or `#0F172A') for fill BG."
  (let ((white-c (egaf-color-contrast "#FFFFFF" bg))
        (dark-c (egaf-color-contrast "#0F172A" bg)))
    (if (>= white-c dark-c) "#FFFFFF" "#0F172A")))

;;; Frame-safe face sampling

(defun egaf-host-theme--frame (&optional frame)
  "Return FRAME, or the frame showing the current buffer, or `selected-frame'."
  (or (and (frame-live-p frame) frame)
      (let ((win (get-buffer-window (current-buffer) t)))
        (and win (window-frame win)))
      (selected-frame)))

(defun egaf-host-theme--face (face attr frame &optional fallback)
  "Return FACE's ATTR color on FRAME as `#RRGGBB', or FALLBACK."
  (let ((val (and (facep face)
                  (ignore-errors (face-attribute face attr frame t)))))
    (or (egaf-host-theme--hex val) fallback)))

(defun egaf-host-theme--signature (frame)
  "Return the cache key for FRAME's current theme and sampled faces."
  (list (frame-parameter frame 'background-mode)
        (frame-parameter frame 'background-color)
        (frame-parameter frame 'foreground-color)
        custom-enabled-themes
        (mapcar (lambda (spec)
                  (and (facep (car spec))
                       (ignore-errors
                         (face-attribute (car spec) (cdr spec) frame t))))
                '((default . :background)
                  (default . :foreground)
                  (shadow . :foreground)
                  (link . :foreground)
                  (button . :foreground)
                  (hl-line . :background)
                  (success . :foreground)
                  (warning . :foreground)
                  (error . :foreground)
                  (font-lock-function-name-face . :foreground)
                  (font-lock-keyword-face . :foreground)
                  (font-lock-type-face . :foreground)
                  (font-lock-builtin-face . :foreground)
                  (font-lock-string-face . :foreground)))))

(defun egaf-host-theme--validate-plist (plist allowed fn-name)
  "Validate PLIST is an even keyword plist whose keys are in ALLOWED."
  (unless (and (proper-list-p plist) (cl-evenp (length plist)))
    (signal 'wrong-type-argument (list 'plistp plist)))
  (cl-loop for (k _v) on plist by #'cddr
           do (unless (and (keywordp k) (memq k allowed))
                (signal 'wrong-type-argument
                        (list (cons 'member allowed) k fn-name)))))

(defun egaf-host-theme--rgb-distance (c1 c2)
  "Return normalized Euclidean sRGB distance between hex colors C1 and C2."
  (let ((a (egaf--color-channels c1))
        (b (egaf--color-channels c2)))
    (if (and a b)
        (sqrt (+ (expt (/ (- (nth 0 a) (nth 0 b)) 255.0) 2)
                 (expt (/ (- (nth 1 a) (nth 1 b)) 255.0) 2)
                 (expt (/ (- (nth 2 a) (nth 2 b)) 255.0) 2)))
      1.0)))

(defun egaf-host-theme--warm-yellow-p (hex)
  "Return non-nil when HEX has a warm yellow or ochre hue."
  (when-let* ((ch (egaf--color-channels hex)))
    (let ((r (/ (nth 0 ch) 255.0))
          (g (/ (nth 1 ch) 255.0))
          (b (/ (nth 2 ch) 255.0)))
      (and (> r 0.40) (> g 0.30)
           (>= r (* 0.85 g))
           (> (- (min r g) b) 0.16)))))

(defun egaf-host-theme--disallowed-ui-accent-p (hex)
  "Return non-nil when HEX is achromatic or falls in yellow/green/teal hues.
Prevents Emacs syntax faces (`#84ffff', `#22c55e', `#a7c080', `#fff59d', etc.)
from turning EGAF primary buttons, selection pills, or headers swampy green."
  (let ((norm (egaf-host-theme--hex hex)))
    (or (not norm)
        (when-let* ((ch (egaf--color-channels norm)))
          (let* ((r (/ (nth 0 ch) 255.0))
                 (g (/ (nth 1 ch) 255.0))
                 (b (/ (nth 2 ch) 255.0))
                 (hsl (color-rgb-to-hsl r g b))
                 (h (nth 0 hsl))
                 (s (nth 1 hsl)))
            (or (< s 0.18)
                (and (>= h 0.105) (<= h 0.536))))))))

(defun egaf-host-theme--pick-accent-seed (frame dark-p)
  "Pick a clean UI accent color from FRAME, rejecting green/teal/yellow faces."
  (let ((cands (list (egaf-host-theme--face 'link :foreground frame)
                     (egaf-host-theme--face 'button :foreground frame))))
    (or (cl-find-if-not #'egaf-host-theme--disallowed-ui-accent-p cands)
        (if dark-p "#4C8DFF" "#2563EB"))))

(defvar egaf-host-theme--solid-btn-cache (make-hash-table :test #'equal :size 64)
  "Bounded cache for `egaf-host-theme--solid-button-bg'.")

(defun egaf-host-theme--solid-button-bg (accent dark-p)
  "Derive a calm, rich solid button fill from ACCENT guaranteeing `#FFFFFF' fg."
  (let ((ckey (cons accent (and dark-p t))))
    (or (gethash ckey egaf-host-theme--solid-btn-cache)
        (let* ((hex (or (egaf-host-theme--hex accent) "#2563EB"))
               (ok (egaf-host-theme--hex-to-oklch hex))
               (stepped (if ok
                            (cl-destructuring-bind (L C H) ok
                              (egaf-host-theme--oklch-to-hex
                               (min L (if dark-p 0.56 0.54))
                               (min (max C 0.12) 0.18)
                               H))
                          hex))
               (res (if (>= (egaf-color-contrast "#FFFFFF" stepped) 4.5)
                        stepped
                      (egaf-color-legible stepped "#FFFFFF" 4.5))))
          (when (> (hash-table-count egaf-host-theme--solid-btn-cache) 512)
            (clrhash egaf-host-theme--solid-btn-cache))
          (puthash ckey res egaf-host-theme--solid-btn-cache)))))

(defun egaf-host-theme--pick-info-seed (frame dark-p accent warn)
  "Pick a cool blue info color from FRAME distinct from WARN and never green."
  (let* ((type-c (egaf-host-theme--face 'font-lock-type-face :foreground frame))
         (built-c (egaf-host-theme--face 'font-lock-builtin-face :foreground frame))
         (fallback (if dark-p "#60A5FA" "#2563EB"))
         (bad-p (lambda (c)
                  (or (not c)
                      (egaf-host-theme--disallowed-ui-accent-p c)
                      (and (not dark-p) (egaf-host-theme--warm-yellow-p c))
                      (< (egaf-host-theme--rgb-distance c warn) 0.22)))))
    (cond
     ((not (funcall bad-p type-c)) type-c)
     ((and (not (funcall bad-p built-c))
           (>= (egaf-host-theme--rgb-distance built-c accent) 0.12))
      built-c)
     (t fallback))))

(defun egaf-host-theme--derive (frame mode options)
  "Derive a complete semantic palette plist for FRAME, MODE and OPTIONS."
  (let* ((curated (plist-get options :curated))
         (opt (lambda (k) (plist-get options k)))
         (opt-hex (lambda (k)
                    (when-let* ((v (plist-get options k)))
                      (or (egaf-host-theme--hex v)
                          (signal 'wrong-type-argument (list 'stringp k v))))))
         (sample-host (and (not curated) (eq mode 'auto)))
         (raw-host-bg (when sample-host
                        (egaf-host-theme--face 'default :background frame)))
         (raw-bg (or (funcall opt-hex :bg) raw-host-bg))
         (dark-p
          (cond
           ((eq mode 'dark) t)
           ((eq mode 'light) nil)
           (raw-bg (< (or (egaf--color-luminance raw-bg) 0.5) 0.45))
           (t (eq (frame-parameter frame 'background-mode) 'dark))))
         (resolved-mode (if dark-p 'dark 'light))
         (calm-dark (if (plist-member options :calm-dark)
                        (plist-get options :calm-dark)
                      (not curated)))
         (surface-0 (or raw-bg (if dark-p "#191A1C" "#FFFFFF")))
         (raw-fg (or (funcall opt-hex :fg)
                     (and sample-host
                          (egaf-host-theme--face 'default :foreground frame))
                     (if dark-p "#E6EDF3" "#1F2328")))
         ;; Single-hue OKLCH surface ladder locked to `surface-0' (`default :background')
         ;; so chromatic Emacs themes (Material blue-grey, Nord, Solarized, Gruvbox,
         ;; Everforest, warm paper light themes) stay 100% pure with zero hue drift.
         (surface-1 (or (funcall opt-hex :surface-1)
                        (egaf-host-theme--oklch-step
                         surface-0 (if dark-p -0.016 -0.020) 0.98)))
         (surface-chrome (egaf-host-theme--oklch-step
                          surface-0 (if dark-p -0.024 -0.016) 0.96))
         (surface-2 (or (funcall opt-hex :surface-2)
                        (egaf-host-theme--oklch-step
                         surface-0 (if dark-p 0.036 -0.038) 0.96)))
         (surface-3 (or (funcall opt-hex :surface-3)
                        (egaf-host-theme--oklch-step
                         surface-0 (if dark-p 0.062 -0.060) 0.94)))
         (sunken (or (funcall opt-hex :sunken)
                     (egaf-host-theme--oklch-step
                      surface-0 (if dark-p 0.024 -0.028) 0.96)))
         ;; Borders & interactive surfaces (same OKLCH hue family, zero chalky wash)
         (border (or (funcall opt-hex :border)
                     (egaf-host-theme--oklch-step
                      surface-0 (if dark-p 0.088 -0.092) 0.86)))
         (border-subtle (or (funcall opt-hex :border-subtle)
                            (egaf-host-theme--oklch-step
                             surface-0 (if dark-p 0.052 -0.055) 0.88)))
         (border-strong (or (funcall opt-hex :border-strong)
                            (egaf-host-theme--oklch-step
                             surface-0 (if dark-p 0.150 -0.160) 0.84)))
         (select (or (funcall opt-hex :select)
                     (when sample-host
                       (egaf-host-theme--harmonious-bg
                        (egaf-host-theme--face 'hl-line :background frame)
                        surface-0 0.020 0.110))
                     (egaf-host-theme--oklch-step
                      surface-0 (if dark-p 0.058 -0.056) 0.95)))
         (hover (or (funcall opt-hex :hover)
                    (egaf-host-theme--oklch-step
                     surface-0 (if dark-p 0.042 -0.038) 0.95)))
         (track (or (funcall opt-hex :track)
                    (egaf-host-theme--oklch-step
                     surface-0 (if dark-p 0.095 -0.095) 0.88)))
         ;; Text hierarchy with WCAG AA floors
         (ink-1 (if curated
                    raw-fg
                  (egaf-host-theme--legible-on raw-fg (list surface-0 surface-1) 6.0)))
         (raw-ink-2
          (or (funcall opt-hex :ink-2)
              (when sample-host
                (let ((sh (egaf-host-theme--face 'shadow :foreground frame)))
                  (and sh (>= (egaf-color-contrast sh surface-0)
                              (if dark-p 4.4 5.4))
                       sh)))
              (egaf-theme--color-mix surface-0 ink-1 (if dark-p 0.62 0.68))))
         (ink-2 (if (and curated (funcall opt :ink-2))
                    raw-ink-2
                  (egaf-host-theme--legible-on
                   raw-ink-2 (list surface-0 surface-1) (if dark-p 4.5 5.4))))
         (raw-ink-3 (or (funcall opt-hex :ink-3)
                        (egaf-theme--color-mix surface-0 ink-1 (if dark-p 0.44 0.58))))
         (ink-3 (if (and curated (funcall opt :ink-3))
                    raw-ink-3
                  (egaf-host-theme--legible-on
                   raw-ink-3 (list surface-0 surface-1) (if dark-p 3.2 4.5))))
         ;; Semantic roles
         (soft-ratio (if dark-p 0.16 0.11))
         (bdr-ratio (if dark-p 0.38 0.35))
         (sem-floor (if dark-p 4.5 4.8))
         (pill-floor (if dark-p 4.5 4.5))
         (derive-role
          (lambda (key soft-key bdr-key raw-seed)
            (let* ((explicit (funcall opt-hex key))
                   (base (cond
                          ((and curated explicit) explicit)
                          (calm-dark
                           (egaf-host-theme--calm
                            (or explicit raw-seed) surface-0 dark-p sem-floor))
                          (t (egaf-color-legible
                              (or explicit raw-seed) surface-0 sem-floor))))
                   (soft (or (funcall opt-hex soft-key)
                             (egaf-theme--color-mix surface-0 base soft-ratio)))
                   (bdr (or (funcall opt-hex bdr-key)
                            (egaf-theme--color-mix surface-0 base bdr-ratio)))
                   (final (if (and curated explicit)
                              base
                            (egaf-host-theme--legible-on
                             base (list surface-0 surface-1 soft) pill-floor))))
              (list final soft bdr))))
         (accent-seed (or (funcall opt-hex :accent)
                          (if sample-host
                              (egaf-host-theme--pick-accent-seed frame dark-p)
                            (if dark-p "#4C8DFF" "#2563EB"))))
         (accent-trio (funcall derive-role :accent :accent-soft :accent-border accent-seed))
         (accent (nth 0 accent-trio))
         (accent-fg (or (funcall opt-hex :accent-fg)
                        (egaf-host-theme--best-fg accent)))
         (ok-seed (or (funcall opt-hex :ok)
                      (and sample-host
                           (or (egaf-host-theme--face 'success :foreground frame)
                               (egaf-host-theme--face
                                'font-lock-string-face :foreground frame)))
                      (if dark-p "#3FB950" "#1A7F37")))
         (ok-trio (funcall derive-role :ok :ok-soft :ok-border ok-seed))
         (warn-seed (or (funcall opt-hex :warn)
                        (and sample-host
                             (egaf-host-theme--face 'warning :foreground frame))
                        (if dark-p "#D29922" "#9A6700")))
         (warn-trio (funcall derive-role :warn :warn-soft :warn-border warn-seed))
         (danger-seed (or (funcall opt-hex :danger)
                          (and sample-host
                               (egaf-host-theme--face 'error :foreground frame))
                          (if dark-p "#F85149" "#D1242F")))
         (danger-trio (funcall derive-role :danger :danger-soft :danger-border danger-seed))
         (info-seed (or (funcall opt-hex :info)
                        (and sample-host
                             (egaf-host-theme--pick-info-seed
                              frame dark-p accent (nth 0 warn-trio)))
                        accent))
         (info-trio (funcall derive-role :info :info-soft :info-border info-seed))
         (imp-seed (or (funcall opt-hex :important)
                       (and sample-host
                            (egaf-host-theme--face
                             'font-lock-keyword-face :foreground frame))
                       (if dark-p "#A371F7" "#8250DF")))
         (imp-trio (funcall derive-role :important :important-soft :important-border imp-seed))
         (palette
          (list :mode resolved-mode
                :dark-p dark-p
                :surface-0 surface-0
                :surface-1 surface-1
                :surface-2 surface-2
                :surface-3 surface-3
                :surface-chrome surface-chrome
                :sunken sunken
                :ink-1 ink-1
                :ink-2 ink-2
                :ink-3 ink-3
                :border border
                :border-subtle border-subtle
                :border-strong border-strong
                :select select
                :hover hover
                :track track
                :accent accent
                :accent-fg accent-fg
                :accent-soft (nth 1 accent-trio)
                :accent-border (nth 2 accent-trio)
                :ok (nth 0 ok-trio)
                :ok-soft (nth 1 ok-trio)
                :ok-border (nth 2 ok-trio)
                :warn (nth 0 warn-trio)
                :warn-soft (nth 1 warn-trio)
                :warn-border (nth 2 warn-trio)
                :danger (nth 0 danger-trio)
                :danger-soft (nth 1 danger-trio)
                :danger-border (nth 2 danger-trio)
                :info (nth 0 info-trio)
                :info-soft (nth 1 info-trio)
                :info-border (nth 2 info-trio)
                :important (nth 0 imp-trio)
                :important-soft (nth 1 imp-trio)
                :important-border (nth 2 imp-trio)))
         (aliases
          (when (funcall opt :aliases)
            (list :dark dark-p :bg surface-0 :ink ink-1 :muted ink-2 :dim ink-3 :faint ink-3
                  :panel surface-1 :surface surface-1 :panel2 surface-2 :surface2 surface-2
                  :panel3 surface-3 :line border :line-soft border-subtle :hairline border-subtle
                  :line-strong border-strong :selected select :warning (nth 0 warn-trio)
                  :warning-soft (nth 1 warn-trio) :ok-bg (nth 1 ok-trio) :success-bg (nth 1 ok-trio)
                  :warn-bg (nth 1 warn-trio) :danger-bg (nth 1 danger-trio)))))
    (append (funcall opt :extras) palette aliases)))

;;; Public API

(defun egaf-host-theme-palette (&rest options)
  "Return a semantic color palette derived from the active Emacs frame or seeds.

OPTIONS is a keyword plist:
- `:mode': `auto' (default, follow Emacs frame faces), `appearance' (follow
  `egaf-appearance'), `dark', or `light'.
- `:frame': frame to sample faces from (default current buffer's frame or
  `selected-frame').
- `:bg', `:fg', `:accent', `:surface-1', `:surface-2', `:surface-3', `:sunken',
  `:ink-2', `:ink-3', `:border', `:border-subtle', `:border-strong', `:select',
  `:hover', `:track', `:accent-fg', `:accent-soft', `:accent-border', and
  status seeds `:ok', `:warn', `:danger', `:info', `:important' (plus `-soft'
  and `-border' variants): explicit `#RRGGBB' or X11 color overrides.
- `:curated': when non-nil, keep explicit color seeds verbatim instead of
  re-sampling frame faces or adjusting calibrated brand hues, while still
  deriving every omitted surface, border, soft tint and contrast role.
- `:calm-dark': when non-nil (default when `:curated' is nil), calm overly
  saturated dark-mode accents in OKLCH space while keeping WCAG AA contrast.
- `:aliases': when non-nil, include common short role aliases (`:bg', `:ink',
  `:muted', `:dim', `:panel', `:surface', `:panel2', `:panel3', `:line',
  `:line-soft', `:selected', `:danger-bg', etc.) for direct app lookups.
- `:extras': optional plist of extra application keys prepended to the result.

Returns a plist containing `:mode', `:dark-p', `:surface-0', `:surface-1',
`:surface-2', `:surface-3', `:sunken', `:ink-1', `:ink-2', `:ink-3', `:border',
`:border-subtle', `:border-strong', `:select', `:hover', `:track', `:accent',
`:accent-fg', `:accent-soft', `:accent-border', `:ok', `:ok-soft', `:ok-border',
`:warn', `:warn-soft', `:warn-border', `:danger', `:danger-soft',
`:danger-border', `:info', `:info-soft', `:info-border', `:important',
`:important-soft', and `:important-border'."
  (egaf-host-theme--validate-plist
   options egaf-host-theme--palette-options 'egaf-host-theme-palette)
  (let* ((raw-mode (or (plist-get options :mode) 'auto))
         (mode (pcase raw-mode
                 ('auto
                  (egaf-theme-current-mode)
                  (egaf-value egaf-host-theme--epoch)
                  'auto)
                 ('appearance
                  (egaf-value egaf-host-theme--epoch)
                  (egaf-appearance))
                 ((or 'dark 'light) raw-mode)
                 (_ (signal 'wrong-type-argument
                            (list '(member auto appearance dark light)
                                  raw-mode)))))
         (frame (egaf-host-theme--frame (plist-get options :frame)))
         (cache-key (list mode
                          (when (and (eq mode 'auto)
                                     (not (plist-get options :curated)))
                            (egaf-host-theme--signature frame))
                          options)))
    (or (gethash cache-key egaf-host-theme--cache)
        (progn
          (when (>= (hash-table-count egaf-host-theme--cache)
                    egaf-host-theme--cache-limit)
            (clrhash egaf-host-theme--cache))
          (puthash cache-key
                   (egaf-host-theme--derive frame mode options)
                   egaf-host-theme--cache)))))

(defun egaf-host-theme-tokens (&rest options)
  "Return a complete `egaf-ui' Theme token plist from host theme or seeds.

Accepts all keyword OPTIONS of `egaf-host-theme-palette', plus:
- `:palette': a precomputed palette plist from `egaf-host-theme-palette'.
- `:overrides': a Theme plist placed before the derived catalog tokens so
  application-specific keys and overrides take precedence.

The returned plist is ready to pass directly to `egaf-theme-provide'."
  (let* ((palette (plist-get options :palette))
         (overrides (plist-get options :overrides))
         (pal-opts (let (out (tail options))
                     (while tail
                       (let ((k (pop tail)) (v (pop tail)))
                         (unless (memq k '(:palette :overrides))
                           (push k out)
                           (push v out))))
                     (nreverse out)))
         (p (or palette (apply #'egaf-host-theme-palette pal-opts)))
         (alist-p (consp (car-safe p)))
         (get (lambda (&rest keys)
                (cl-some (lambda (k)
                           (let ((v (if alist-p (cdr (assq k p)) (plist-get p k))))
                             (and (stringp v) (or (egaf-host-theme--hex v) v))))
                         keys)))
         (roles nil)
         (put (lambda (role &rest keys)
                (when-let* ((v (apply get keys)))
                  (setq roles (plist-put roles role v))))))
    (funcall put :bg :surface-0 :bg)
    (funcall put :fg :ink-1 :ink :fg)
    (funcall put :panel :surface-1 :panel :surface)
    (funcall put :track :track :surface-2 :panel2 :surface-3 :panel3)
    (funcall put :border :border :line)
    (funcall put :muted :ink-2 :muted)
    (funcall put :dim :ink-3 :dim :faint)
    (funcall put :accent :accent)
    (funcall put :accent-fg :accent-fg)
    (funcall put :accent-soft :accent-soft)
    (funcall put :success :ok :success)
    (funcall put :success-bg :ok-soft :ok-bg :success-bg)
    (funcall put :success-border :ok-border :success-border)
    (funcall put :warning :warn :warning)
    (funcall put :warning-bg :warn-soft :warn-bg :warning-soft)
    (funcall put :warning-border :warn-border :warning-border)
    (funcall put :danger :danger)
    (funcall put :danger-bg :danger-soft :danger-bg)
    (funcall put :danger-border :danger-border)
    (funcall put :info :info :accent)
    (funcall put :info-bg :info-soft :info-bg :accent-soft)
    (funcall put :info-border :info-border :border :line)
    (funcall put :important :important)
    (funcall put :important-bg :important-soft :important-bg)
    (funcall put :important-border :important-border)
    (let ((base (egaf-theme-tokens roles)))
      (if overrides (append overrides base) base))))

(defun egaf-host-theme-css-vars (&rest options)
  "Return an ECSS `--egaf-*' custom-property declaration plist.

Accepts `:palette' (a palette plist from `egaf-host-theme-palette') or any
option accepted by `egaf-host-theme-palette'.  The returned plist uses
`--egaf-*' custom-property symbols suitable for `egaf-css-compute-style'
`:declarations' or root Component `:styles' rules."
  (let* ((palette (plist-get options :palette))
         (pal-opts (let (out (tail options))
                     (while tail
                       (let ((k (pop tail)) (v (pop tail)))
                         (unless (eq k :palette)
                           (push k out)
                           (push v out))))
                     (nreverse out)))
         (p (or palette (apply #'egaf-host-theme-palette pal-opts)))
         (out nil))
    (dolist (entry egaf-host-theme--css-var-map (nreverse out))
      (when-let* ((val (plist-get p (car entry))))
        (push (cdr entry) out)
        (push val out)))))

(defun egaf-host-theme-ref (&rest options)
  "Return a reactive `egaf-computed' holding host-adaptive Theme tokens.

Accepts all keyword OPTIONS of `egaf-host-theme-tokens', plus:
- `:mode-ref': optional ref or computed supplying the live `:mode' symbol.
- `:transform': optional function `(palette tokens)' returning the final Theme
  plist provided to `egaf-theme-provide'.
- `:name': optional debug name symbol for the returned computed.

Subscribes automatically to Emacs theme switches and `:mode-ref', recomputing
the Theme plist in place without duplicating theme hooks in applications."
  (let* ((mode-ref (plist-get options :mode-ref))
         (transform (plist-get options :transform))
         (name (or (plist-get options :name) 'egaf-host-theme))
         (overrides (plist-get options :overrides))
         (pal-opts (let (out (tail options))
                     (while tail
                       (let ((k (pop tail)) (v (pop tail)))
                         (unless (memq k '(:mode-ref :transform :name :overrides :palette))
                           (push k out)
                           (push v out))))
                     (nreverse out))))
    (when (and transform (not (functionp transform)))
      (signal 'wrong-type-argument (list 'functionp transform)))
    (egaf-computed
     (lambda ()
       (let* ((live-mode (when mode-ref (egaf-value mode-ref)))
              (opts (if live-mode
                        (plist-put (copy-sequence pal-opts) :mode live-mode)
                      pal-opts))
              (palette (apply #'egaf-host-theme-palette opts))
              (tokens (egaf-host-theme-tokens
                       :palette palette :overrides overrides)))
         (if transform
             (funcall transform palette tokens)
           tokens)))
     :test #'equal
     :name name)))


(provide 'egaf-theme)
;;; egaf-theme.el ends here
