;;; egaf-style.el --- L2 Stylesheet, $var cascade, classes & design tokens for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Universal L2 styling and cascade engine for EGAF:
;; 1. Scoped Design Variables (`($ :var)' / `($ :var fallback)') resolved across
;;    colors, gradients, borders, shadows, radii, dimensions, and typography.
;; 2. Reusable Style Classes & Recipes (`egaf-defstyle', `egaf-register-class',
;;    `:class') supporting universal pseudo-states (`:hover', `:active',
;;    `:focus', `:focus-visible', `:disabled', `:selected', `:checked'),
;;    container width queries (`:container'), and declarative `:transition'.
;; 3. RGBA color math (`egaf-color-alpha', `egaf-color-mix', `egaf-color-lerp').
;; 4. Built-in Color Palettes (`dark', `light', `emacs' live face sync) x
;;    Aesthetic Presets (`modern', `editorial', `brutalist', `terminal') and
;;    custom style registration (`egaf-register-style').

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'egaf-theme)
(require 'egaf-css)

(defgroup egaf nil
  "Emacs Graphical Application Framework built on `egfx'."
  :group 'applications
  :prefix "egaf-")

(defcustom egaf-default-palette 'emacs
  "Default color palette preset for EGAF applications.
Defaults to `emacs' so every EGAF application adapts automatically to the
active Emacs theme on startup.  Valid values are `emacs' (derive live from
Emacs faces), `dark', `light', or a custom color token plist."
  :type '(choice (const :tag "Sync with Emacs Theme" emacs)
                 (const :tag "Dark" dark)
                 (const :tag "Light" light)
                 (plist :tag "Custom Color Plist"))
  :group 'egaf)

(defcustom egaf-default-aesthetic 'modern
  "Default visual aesthetic preset for EGAF applications.
Built-in aesthetics are `modern', `editorial', `brutalist', and `terminal';
custom styles registered via `egaf-register-style' are also accepted."
  :type '(choice (const :tag "Modern (Linear / Raycast)" modern)
                 (const :tag "Editorial (Warm Paper & Ink)" editorial)
                 (const :tag "Brutalist (Hard Borders & Offset Shadows)" brutalist)
                 (const :tag "Terminal (Monospace Wireframe)" terminal)
                 (symbol :tag "Custom Registered Style"))
  :group 'egaf)

(defcustom egaf-font-family nil
  "Optional default proportional/UI font family stack for EGAF text."
  :type '(choice (const :tag "Platform Default" nil)
                 (string :tag "Font Family Stack"))
  :group 'egaf)

(defcustom egaf-mono-font-family nil
  "Optional monospace font family stack for EGAF code and terminal UI."
  :type '(choice (const :tag "Auto / Emacs Default" nil)
                 (string :tag "Monospace Font Family"))
  :group 'egaf)

(defconst egaf-cjk-optical-scale-alist
  '(("LXGW WenKai Mono" . 1.04)
    ("霞鹜文楷等宽"     . 1.04)
    ("LXGW WenKai"      . 1.05)
    ("霞鹜文楷"         . 1.05)
    ("聚珍新仿"         . 1.05)
    ("JuZhenXinFang"    . 1.05)
    ("Source Han Serif" . 1.02)
    ("Noto Serif CJK"   . 1.02)
    ("思源宋体"         . 1.02)
    ("Source Han Sans"  . 1.0)
    ("Noto Sans CJK"    . 1.0)
    ("思源黑体"         . 1.0)
    ("Sarasa"           . 1.0)
    ("更纱黑体"         . 1.0)
    ("Cascadia Next"    . 1.0)
    ("CascadiaNext"     . 1.0)
    ("PingFang"         . 1.0)
    ("HarmonyOS Sans"   . 1.0))
  "Optical scale factors equalizing CJK glyph face size against modern Latin.")

(defun egaf-cjk-optical-scale (family)
  "Return optical `@scale' factor for CJK font FAMILY (default 1.0)."
  (if (not (stringp family))
      1.0
    (let ((clean (car (split-string (string-trim family) "@"))))
      (or (cdr (cl-assoc clean egaf-cjk-optical-scale-alist
                         :test (lambda (needle prefix)
                                 (string-prefix-p (downcase prefix)
                                                  (downcase needle)))))
          1.0))))

(defun egaf--format-scaled-font (family &optional scale)
  "Format font FAMILY with explicit `@SCALE' suffix when differing from 1.0."
  (let* ((clean (string-trim (car (split-string (or family "") "@"))))
         (sc (float (or scale (egaf-cjk-optical-scale clean) 1.0))))
    (if (or (string-empty-p clean) (<= (abs (- sc 1.0)) 0.009))
        clean
      (format "%s@%.2f" clean sc))))

(defconst egaf-latin-font-catalog
  '(("PragmataPro"
     :label "PragmataPro"
     :hint "极客紧凑"
     :fallback "JetBrains Mono"
     :num "PragmataPro, JetBrains Mono"
     :mono "PragmataPro, JetBrains Mono, Menlo, Consolas")
    ("Inter"
     :label "Inter"
     :hint "现代无衬线"
     :fallback "SF Pro Text, Segoe UI Variable, Segoe UI"
     :num "Inter, SF Pro Text, Segoe UI Variable"
     :mono "JetBrains Mono, SF Mono, Menlo, Consolas")
    ("JetBrains Mono"
     :label "JetBrains Mono"
     :hint "现代编程"
     :fallback "PragmataPro, Menlo, Consolas"
     :num "JetBrains Mono, PragmataPro, Menlo, Consolas"
     :mono "JetBrains Mono, PragmataPro, Menlo, Consolas")
    ("Charter"
     :label "Charter"
     :hint "屏显厚衬线"
     :fallback "Bookerly, Source Serif 4, Georgia"
     :num "Charter, Bookerly, JetBrains Mono"
     :mono "PragmataPro, JetBrains Mono, SF Mono, Menlo")
    ("Bookerly"
     :label "Bookerly"
     :hint "人文阅读衬线"
     :fallback "Charter, Iowan Old Style, Georgia"
     :num "Bookerly, Charter, JetBrains Mono"
     :mono "PragmataPro, JetBrains Mono, SF Mono, Menlo")
    ("Avenir Next"
     :label "Avenir Next"
     :hint "清朗几何"
     :fallback "Inter, SF Pro Text, Segoe UI Variable"
     :num "Avenir Next, Inter, SF Pro Text"
     :mono "SF Mono, JetBrains Mono, Menlo, Consolas")
    ("SF Pro Text"
     :label "系统西文"
     :hint "平台现代 UI"
     :fallback "-apple-system, Segoe UI Variable, Inter"
     :num "tabular"
     :mono "SF Mono, JetBrains Mono, Menlo, Consolas"))
  "Curated Latin font catalog for custom Latin x CJK typography pairing.")

(defconst egaf-cjk-font-catalog
  '(("LXGW WenKai"
     :label "霞鹜文楷"
     :aliases ("霞鹜文楷")
     :mono "LXGW WenKai Mono, 霞鹜文楷等宽"
     :scale 1.05)
    ("Source Han Sans SC"
     :label "思源黑体"
     :aliases ("Source Han Sans SC VF" "思源黑体" "Noto Sans CJK SC")
     :mono "Sarasa Mono SC"
     :scale 1.0)
    ("Source Han Serif SC"
     :label "思源宋体"
     :aliases ("思源宋体" "Noto Serif CJK SC")
     :mono "Sarasa Mono Slab SC"
     :scale 1.02)
    ("Sarasa UI SC"
     :label "更纱黑体"
     :aliases ("Sarasa Gothic SC" "更纱黑体 UI SC" "Sarasa Mono SC")
     :mono "Sarasa Mono SC"
     :scale 1.0)
    ("聚珍新仿"
     :label "聚珍新仿"
     :aliases ("JuZhenXinFang")
     :mono "LXGW WenKai Mono"
     :scale 1.05)
    ("Cascadia Next SC"
     :label "Cascadia Next"
     :aliases ("CascadiaNextSC")
     :mono "Cascadia Next SC"
     :scale 1.0)
    ("PingFang SC"
     :label "系统中文"
     :aliases ("HarmonyOS Sans SC" "Microsoft YaHei UI" "Noto Sans CJK SC")
     :mono nil
     :scale 1.0))
  "Curated screen-grade CJK font catalog (excluding legacy print/bitmap fonts).")

(defvar egaf--font-installed-cache (make-hash-table :test #'equal :size 64)
  "Memoized cache for `egaf-font-installed-p'.")

(defun egaf-font-installed-p (family)
  "Return non-nil when font FAMILY (or any catalog alias) is installed.
Returns t in non-graphic headless/batch sessions for deterministic testing."
  (if (not (and (stringp family) (not (string-empty-p family))))
      nil
    (if (not (display-graphic-p))
        t
      (let ((clean (car (split-string (string-trim family) "@"))))
        (if (not (eq (gethash clean egaf--font-installed-cache 'miss) 'miss))
            (gethash clean egaf--font-installed-cache)
          (let* ((cjk-entry (assoc clean egaf-cjk-font-catalog))
                 (cands (cons clean (plist-get (cdr cjk-entry) :aliases)))
                 (hit (cl-some (lambda (nm)
                                 (if (fboundp 'egfx-font-available-p)
                                     (egfx-font-available-p nm)
                                   (and (fboundp 'find-font) (fboundp 'font-spec)
                                        (ignore-errors
                                          (not (null (find-font (font-spec :family nm))))))))
                               cands)))
            (puthash clean (not (null hit)) egaf--font-installed-cache)))))))

(defun egaf-available-font-choices (axis)
  "Return curated `(FAMILY :label STR :installed BOOL ...)' list for AXIS.
AXIS is `'latin' or `'cjk'."
  (let ((cat (if (eq axis 'cjk) egaf-cjk-font-catalog egaf-latin-font-catalog)))
    (mapcar (lambda (entry)
              (let ((fam (car entry))
                    (pl (cdr entry)))
                (append (list fam :installed (egaf-font-installed-p fam)) pl)))
            cat)))

(defun egaf-typography-pair (latin cjk)
  "Build an optically balanced `:typography' plist pairing LATIN and CJK."
  (let* ((lat (string-trim (or latin "PragmataPro")))
         (han (string-trim (or cjk "LXGW WenKai")))
         (lat-pl (cdr (assoc lat egaf-latin-font-catalog)))
         (cjk-pl (cdr (assoc han egaf-cjk-font-catalog)))
         (lat-lbl (or (plist-get lat-pl :label) lat))
         (cjk-lbl (or (plist-get cjk-pl :label) han))
         (sc (or (plist-get cjk-pl :scale) (egaf-cjk-optical-scale han)))
         (cjk-chain
          (mapconcat (lambda (nm) (egaf--format-scaled-font nm sc))
                     (cons han (plist-get cjk-pl :aliases))
                     ", "))
         (ui-fallback "PingFang SC, HarmonyOS Sans SC, Microsoft YaHei UI, Noto Sans CJK SC")
         (lat-fb (plist-get lat-pl :fallback))
         (lat-head (if (and lat-fb (not (string-empty-p lat-fb)))
                       (concat lat ", " lat-fb)
                     lat))
         (lat-num (or (plist-get lat-pl :num) lat-head))
         (lat-mono (or (plist-get lat-pl :mono) "PragmataPro, JetBrains Mono, Menlo, Consolas"))
         (cjk-mono (plist-get cjk-pl :mono))
         (sans-stack (concat lat-head ", " cjk-chain ", " ui-fallback))
         (num-stack (if (equal lat-num "tabular")
                        "tabular"
                      (concat lat-num ", " cjk-chain ", " ui-fallback)))
         (mono-stack (if (and cjk-mono (not (string-empty-p cjk-mono)))
                         (concat lat-mono ", " cjk-mono)
                       lat-mono)))
    (list :typography 'custom
          :latin lat
          :cjk han
          :label (format "%s" cjk-lbl)
          :hint (format "%s × %s" lat-lbl cjk-lbl)
          :font-sans sans-stack
          :font-num num-stack
          :font-mono mono-stack)))

(defun egaf--emacs-frame-typography-plist ()
  "Derive `:font-sans', `:font-num', and `:font-mono' from active Emacs frame."
  (let* ((lat-raw (and (facep 'default)
                       (ignore-errors (face-attribute 'default :family nil t))))
         (lat (if (and (stringp lat-raw)
                       (not (string-empty-p lat-raw))
                       (not (member lat-raw '("unspecified" "default"))))
                  lat-raw
                "PragmataPro, JetBrains Mono, Menlo"))
         (cjk-raw (when (display-graphic-p)
                    (or (when (fboundp 'internal-char-font)
                          (let* ((pair (ignore-errors (internal-char-font nil ?永)))
                                 (fobj (if (consp pair) (car pair) pair))
                                 (fam (and fobj (fboundp 'font-get)
                                           (ignore-errors (font-get fobj :family)))))
                            (and fam (format "%s" fam))))
                        (when (fboundp 'fontset-font)
                          (let ((spec (ignore-errors
                                        (fontset-font (frame-parameter nil 'font) ?永))))
                            (cond
                             ((and (consp spec) (stringp (car spec))
                                   (not (string-empty-p (car spec))))
                              (car spec))
                             ((and (fboundp 'font-get)
                                   (ignore-errors (font-get spec :family)))
                              (format "%s" (font-get spec :family)))
                             (t nil)))))))
         (cjk (if (and (stringp cjk-raw) (not (string-empty-p cjk-raw)))
                  cjk-raw
                "LXGW WenKai"))
         (cjk-scaled (egaf--format-scaled-font cjk))
         (ui-fb "PingFang SC, HarmonyOS Sans SC, Microsoft YaHei UI, Noto Sans CJK SC")
         (stack (concat lat ", " cjk-scaled ", " ui-fb)))
    (list :typography 'emacs
          :label "跟随 Emacs"
          :hint (format "%s × %s"
                        (car (split-string lat ","))
                        cjk)
          :font-sans stack
          :font-num stack
          :font-mono (concat lat ", " cjk ", Menlo, Consolas"))))

(defcustom egaf-typography-presets
  '((wenkai
     :label "霞鹜文楷"
     :hint "PragmataPro × 霞鹜文楷"
     :latin "PragmataPro"
     :cjk "LXGW WenKai"
     :font-sans "PragmataPro, JetBrains Mono, LXGW WenKai@1.05, 霞鹜文楷@1.05, PingFang SC, HarmonyOS Sans SC, Microsoft YaHei UI, Noto Sans CJK SC"
     :font-num "PragmataPro, JetBrains Mono, LXGW WenKai Mono@1.04, 霞鹜文楷等宽@1.04, LXGW WenKai@1.05, PingFang SC"
     :font-mono "PragmataPro, LXGW WenKai Mono, 霞鹜文楷等宽, JetBrains Mono, SF Mono, Menlo, Consolas")
    (source-sans
     :label "思源黑体"
     :hint "Inter × 思源黑体"
     :latin "Inter"
     :cjk "Source Han Sans SC"
     :font-sans "Inter, SF Pro Text, Segoe UI Variable, Segoe UI, Source Han Sans SC VF, Source Han Sans SC, 思源黑体, Noto Sans CJK SC, PingFang SC, Microsoft YaHei UI"
     :font-num "Inter, SF Pro Text, Segoe UI Variable, Source Han Sans SC VF, Source Han Sans SC, Noto Sans CJK SC, PingFang SC"
     :font-mono "JetBrains Mono, PragmataPro, Sarasa Mono SC, SF Mono, Menlo, Consolas")
    (source-serif
     :label "思源宋体"
     :hint "Charter × 思源宋体"
     :latin "Charter"
     :cjk "Source Han Serif SC"
     :font-sans "Charter, Bookerly, Source Serif 4, Iowan Old Style, Noto Serif, Georgia, Source Han Serif SC@1.02, 思源宋体@1.02, Noto Serif CJK SC@1.02, PingFang SC, Microsoft YaHei UI"
     :font-num "Charter, Bookerly, JetBrains Mono, Source Han Serif SC@1.02, Noto Serif CJK SC@1.02, PingFang SC"
     :font-mono "PragmataPro, JetBrains Mono, Sarasa Mono Slab SC, SF Mono, Menlo, Consolas")
    (sarasa
     :label "更纱黑体"
     :hint "JetBrains Mono × 更纱黑体"
     :latin "JetBrains Mono"
     :cjk "Sarasa UI SC"
     :font-sans "JetBrains Mono, PragmataPro, Cascadia Next SC, Sarasa UI SC, Sarasa Gothic SC, 更纱黑体 UI SC, Noto Sans CJK SC, PingFang SC, Microsoft YaHei UI"
     :font-num "JetBrains Mono, PragmataPro, Sarasa Mono SC, Menlo, Consolas"
     :font-mono "JetBrains Mono, Sarasa Mono SC, PragmataPro, Cascadia Mono, Menlo, Consolas")
    (emacs
     :label "跟随 Emacs"
     :hint "同步当前 Emacs 西文与中文字体"
     :dynamic emacs)
    (system
     :label "系统原生"
     :hint "系统现代 UI × 原生中文"
     :latin "SF Pro Text"
     :cjk "PingFang SC"
     :font-sans nil
     :font-num "tabular"
     :font-mono nil))
  "Curated CJK x Latin typography presets available across all EGAF apps.
Each entry is `(ID :label STR :hint STR :font-sans STACK :font-num STACK
:font-mono STACK)'.  Native CoreText, DirectWrite, and Pango backends cascade
across comma-separated font families per glyph with `@scale' optical sizing."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf)

(defconst egaf-typography-aliases
  '((editorial    . source-serif)
    (modern-round . source-sans)
    (classic-kai  . wenkai)
    (modern-kai   . wenkai)
    (sarasa-geek  . sarasa))
  "Compatibility aliases mapping legacy preset symbols to canonical IDs.")

(defun egaf-normalize-typography-id (spec)
  "Normalize symbol SPEC across `egaf-typography-aliases' when needed."
  (if (and (symbolp spec)
           (not (assq spec egaf-typography-presets))
           (assq spec egaf-typography-aliases))
      (cdr (assq spec egaf-typography-aliases))
    spec))

(defcustom egaf-default-typography 'system
  "Default typography preset for EGAF applications.
May be a symbol key from `egaf-typography-presets' (default `system'), a font
family stack string, or a plist with `:font-sans', `:font-num', `:font-mono'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 (string :tag "Custom Font Family Stack")
                 (plist :tag "Custom Typography Plist"))
  :group 'egaf)

(defcustom egaf-appearance-file
  (locate-user-emacs-file "egaf/appearance.eld")
  "File persisting user-saved global EGAF appearance preferences (`0600')."
  :type 'file
  :group 'egaf)

(defvar egaf-scale)

(defun egaf-save-global-appearance (&rest prefs)
  "Persist global EGAF appearance PREFS (`:palette', `:typography', `:scale').
Updates `egaf-default-palette', `egaf-default-typography', and optionally
`egaf-scale' in memory, writing atomically (`0600') to `egaf-appearance-file'."
  (when (plist-member prefs :palette)
    (setq egaf-default-palette (plist-get prefs :palette)))
  (when (plist-member prefs :typography)
    (setq egaf-default-typography (plist-get prefs :typography)))
  (when (plist-member prefs :scale)
    (setq egaf-scale (plist-get prefs :scale))
    (when (fboundp 'egaf--refresh-all-scales)
      (egaf--refresh-all-scales))
    (run-hooks 'egaf-scale-change-hook))
  (when (and (stringp egaf-appearance-file)
             (or (not noninteractive)
                 (plist-get prefs :force-write)))
    (let* ((dir (file-name-directory egaf-appearance-file))
           (tmp (format "%s.tmp.%d" egaf-appearance-file (emacs-pid)))
           (payload (list :palette egaf-default-palette
                          :typography egaf-default-typography
                          :scale egaf-scale)))
      (make-directory dir t)
      (let ((coding-system-for-write 'utf-8-unix))
        (with-temp-file tmp
          (insert ";; EGAF global appearance preferences -*- mode: lisp-data -*-\n")
          (prin1 payload (current-buffer))
          (insert "\n")))
      (ignore-errors (set-file-modes tmp #o600))
      (rename-file tmp egaf-appearance-file t)))
  (list :palette egaf-default-palette
        :typography egaf-default-typography
        :scale egaf-scale))

(defun egaf-load-global-appearance (&optional file)
  "Load saved global EGAF appearance defaults from FILE (`egaf-appearance-file')."
  (let ((target (or file egaf-appearance-file)))
    (when (and (stringp target) (file-readable-p target))
      (condition-case nil
          (let ((pl (with-temp-buffer
                      (insert-file-contents target)
                      (read (current-buffer)))))
            (when (and (consp pl) (keywordp (car pl)))
              (when (plist-member pl :palette)
                (setq egaf-default-palette (plist-get pl :palette)))
              (when (plist-member pl :typography)
                (setq egaf-default-typography (plist-get pl :typography)))
              (when (plist-member pl :scale)
                (setq egaf-scale (plist-get pl :scale)))
              pl))
        (error nil)))))

(unless noninteractive
  (egaf-load-global-appearance))

(defcustom egaf-scrim-opacity 0.22
  "Backdrop scrim opacity (`0.0' to `1.0') behind modal popups and dialogs.
Defaults to `0.22' so underlying charts and workspace content stay legible
while giving floating modal panels clean visual separation.  Set to `0.0' for
a completely transparent backdrop."
  :type 'number
  :group 'egaf)

(defcustom egaf-tooltip-style 'echo
  "How EGAF presents `:tooltip' hints on hovered UI elements.
- `echo' (default): route full hover hints unobtrusively to the active app's
  `egaf-ui-statusbar' (or Emacs echo area without logging to `*Messages*'),
  and show a concise `<= 8'-character micro-label only on unlabeled icon or
  single-glyph buttons (dismissed immediately on scroll, click, drag, or key).
- `statusbar': display hover hints exclusively in `egaf-ui-statusbar' or the
  Emacs echo area, never rendering floating tooltip pills over the canvas.
- `floating': render compact floating tooltip pills near hovered elements
  (dismissed immediately on scroll, click, drag, or key).
- `nil': disable hover tooltips."
  :type '(choice (const :tag "Statusbar / Echo Area + Icon Micro-Tags" echo)
                 (const :tag "Statusbar / Echo Area Only (Zero Floating Boxes)" statusbar)
                 (const :tag "Compact Floating Pills" floating)
                 (const :tag "Disabled" nil))
  :group 'egaf)

(defun egaf-typography-preset (spec)
  "Resolve typography SPEC (preset symbol, stack string, or plist) to a plist."
  (cond
   ((and (stringp spec) (not (string-empty-p spec)))
    (list :typography 'custom
          :label spec
          :hint "自定义字体栈"
          :font-sans spec
          :font-num spec
          :font-mono nil))
   ((and (consp spec) (keywordp (car spec)))
    (if (and (plist-get spec :latin)
             (plist-get spec :cjk)
             (not (plist-get spec :font-sans)))
        (egaf--merge-plists
         (egaf-typography-pair (plist-get spec :latin) (plist-get spec :cjk))
         spec)
      (append (list :typography (or (plist-get spec :typography) 'custom)
                    :label (or (plist-get spec :label) "自定义排版"))
              spec)))
   (t
    (let* ((raw-sym (if (symbolp spec) spec egaf-default-typography))
           (sym (if (symbolp raw-sym)
                    (egaf-normalize-typography-id raw-sym)
                  'system))
           (hit (or (and (symbolp sym) (assq sym egaf-typography-presets))
                    (assq 'system egaf-typography-presets))))
      (cond
       ((and hit (eq (plist-get (cdr hit) :dynamic) 'emacs))
        (egaf--emacs-frame-typography-plist))
       (hit
        (append (list :typography (car hit)) (cdr hit)))
       ((and (consp raw-sym) (keywordp (car raw-sym)))
        (egaf-typography-preset raw-sym))
       (t
        (list :typography 'system :label "系统原生"
              :font-sans nil :font-num "tabular" :font-mono nil)))))))

(defcustom egaf-motion-enabled t
  "When non-nil, enable smooth 60 FPS spring and declarative transitions."
  :type 'boolean
  :group 'egaf)

;;;; RGBA Color Math & Smooth Color Interpolation

(defvar egaf--hex-rgba-cache (make-hash-table :test #'equal :size 256)
  "Bounded cache mapping color strings to `(R G B A)' float lists.")

(defvar egaf--color-alpha-cache (make-hash-table :test #'equal :size 256)
  "Bounded cache mapping `(COLOR . ALPHA-Q)' to `#RRGGBBAA' strings.")

(defvar egaf--color-mix-cache (make-hash-table :test #'equal :size 256)
  "Bounded cache mapping `(COLOR-A COLOR-B RATIO-Q)' to `#RRGGBB' strings.")

(defun egaf--parse-hex-rgba (color)
  "Convert COLOR (hex `#RGB', `#RRGGBB', `#RRGGBBAA', or name) to `(R G B A)'."
  (if (not (stringp color))
      '(0.5 0.5 0.5 1.0)
    (or (gethash color egaf--hex-rgba-cache)
        (let ((res
               (cond
                ((string-match
                  "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\'"
                  color)
                 (list (/ (float (string-to-number (match-string 1 color) 16)) 255.0)
                       (/ (float (string-to-number (match-string 2 color) 16)) 255.0)
                       (/ (float (string-to-number (match-string 3 color) 16)) 255.0)
                       (/ (float (string-to-number (match-string 4 color) 16)) 255.0)))
                ((string-match
                  "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\'"
                  color)
                 (list (/ (float (string-to-number (match-string 1 color) 16)) 255.0)
                       (/ (float (string-to-number (match-string 2 color) 16)) 255.0)
                       (/ (float (string-to-number (match-string 3 color) 16)) 255.0)
                       1.0))
                ((string-match
                  "\\`#\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\'"
                  color)
                 (list (/ (float (string-to-number (match-string 1 color) 16)) 15.0)
                       (/ (float (string-to-number (match-string 2 color) 16)) 15.0)
                       (/ (float (string-to-number (match-string 3 color) 16)) 15.0)
                       1.0))
                (t
                 (let ((rgb (or (ignore-errors (color-name-to-rgb color))
                                '(0.5 0.5 0.5))))
                   (list (nth 0 rgb) (nth 1 rgb) (nth 2 rgb) 1.0))))))
          (when (> (hash-table-count egaf--hex-rgba-cache) 4096)
            (clrhash egaf--hex-rgba-cache))
          (puthash color res egaf--hex-rgba-cache)))))

(defun egaf--rgb-to-hex (r g b &optional alpha)
  "Format R, G, B (and optional ALPHA) in 0..1 as `#RRGGBB' or `#RRGGBBAA'."
  (let ((ri (round (* (max 0.0 (min 1.0 (float r))) 255.0)))
        (gi (round (* (max 0.0 (min 1.0 (float g))) 255.0)))
        (bi (round (* (max 0.0 (min 1.0 (float b))) 255.0))))
    (if (and alpha (< (float alpha) 0.999))
        (let ((ai (round (* (max 0.0 (min 1.0 (float alpha))) 255.0))))
          (format "#%02x%02x%02x%02x" ri gi bi ai))
      (if alpha
          (let ((ai (round (* (max 0.0 (min 1.0 (float alpha))) 255.0))))
            (format "#%02x%02x%02x%02x" ri gi bi ai))
        (format "#%02x%02x%02x" ri gi bi)))))

(defun egaf-color-alpha (color alpha)
  "Return COLOR with opacity ALPHA (0.0..1.0) encoded as `#RRGGBBAA'."
  (let* ((ai (round (* (max 0.0 (min 1.0 (float alpha))) 255.0)))
         (ckey (and (stringp color) (cons color ai))))
    (or (and ckey (gethash ckey egaf--color-alpha-cache))
        (let* ((rgba (egaf--parse-hex-rgba color))
               (res (egaf--rgb-to-hex (nth 0 rgba) (nth 1 rgba) (nth 2 rgba) alpha)))
          (when ckey
            (when (> (hash-table-count egaf--color-alpha-cache) 4096)
              (clrhash egaf--color-alpha-cache))
            (puthash ckey res egaf--color-alpha-cache))
          res))))

(defun egaf-color-mix (color-a color-b ratio)
  "Linearly interpolate RGB between COLOR-A and COLOR-B by RATIO (0.0..1.0)."
  (let* ((t0 (max 0.0 (min 1.0 (float ratio))))
         (rq (round (* t0 1000.0)))
         (ckey (and (stringp color-a) (stringp color-b)
                    (list color-a color-b rq))))
    (or (and ckey (gethash ckey egaf--color-mix-cache))
        (let* ((a (egaf--parse-hex-rgba color-a))
               (b (egaf--parse-hex-rgba color-b))
               (res (egaf--rgb-to-hex
                     (+ (* (nth 0 a) (- 1.0 t0)) (* (nth 0 b) t0))
                     (+ (* (nth 1 a) (- 1.0 t0)) (* (nth 1 b) t0))
                     (+ (* (nth 2 a) (- 1.0 t0)) (* (nth 2 b) t0)))))
          (when ckey
            (when (> (hash-table-count egaf--color-mix-cache) 4096)
              (clrhash egaf--color-mix-cache))
            (puthash ckey res egaf--color-mix-cache))
          res))))

(defun egaf-color-lerp (color-a color-b ratio)
  "Interpolate RGBA (including alpha) between COLOR-A and COLOR-B by RATIO."
  (let* ((t0 (max 0.0 (min 1.0 (float ratio))))
         (a (if (stringp color-a) (egaf--parse-hex-rgba color-a) '(0.0 0.0 0.0 0.0)))
         (b (if (stringp color-b) (egaf--parse-hex-rgba color-b) '(0.0 0.0 0.0 0.0)))
         (ra (+ (* (nth 0 a) (- 1.0 t0)) (* (nth 0 b) t0)))
         (ga (+ (* (nth 1 a) (- 1.0 t0)) (* (nth 1 b) t0)))
         (ba (+ (* (nth 2 a) (- 1.0 t0)) (* (nth 2 b) t0)))
         (aa (+ (* (nth 3 a) (- 1.0 t0)) (* (nth 3 b) t0))))
    (if (>= aa 0.999)
        (egaf--rgb-to-hex ra ga ba)
      (egaf--rgb-to-hex ra ga ba aa))))

(defun egaf-color-ambient-gradient (color &optional angle)
  "Build a calm, WCAG-safe dark ambient gradient from dominant COLOR.
Returns `(:linear ANGLE TOP-HEX BOT-HEX)' tuned so pure `#ffffff' text
always achieves at least 7.0:1 WCAG 2.1 contrast over the upper stop
while keeping COLOR's rich chromatic identity."
  (let* ((rgba (egaf--parse-hex-rgba (or color "#1e4968")))
         (hsl (color-rgb-to-hsl (nth 0 rgba) (nth 1 rgba) (nth 2 rgba)))
         (raw-h (nth 0 hsl))
         (raw-s (nth 1 hsl))
         (mono-p (< raw-s 0.08))
         (h1 (if mono-p 0.60 raw-h))
         (s1 (if mono-p 0.14 (max 0.34 (min 0.58 (* raw-s 0.92)))))
         (l1 0.26)
         (h2 (mod (+ h1 0.03) 1.0))
         (s2 (if mono-p 0.16 (min 0.62 (* s1 1.06))))
         (l2 0.13)
         (top-rgb (color-hsl-to-rgb h1 s1 l1))
         (top-hex (egaf--rgb-to-hex (nth 0 top-rgb) (nth 1 top-rgb) (nth 2 top-rgb)))
         (bot-rgb (color-hsl-to-rgb h2 s2 l2))
         (bot-hex (egaf--rgb-to-hex (nth 0 bot-rgb) (nth 1 bot-rgb) (nth 2 bot-rgb))))
    (dotimes (_ 16)
      (when (< (egaf-color-contrast "#ffffff" top-hex) 7.2)
        (setq l1 (* l1 0.88)
              top-rgb (color-hsl-to-rgb h1 s1 l1)
              top-hex (egaf--rgb-to-hex (nth 0 top-rgb) (nth 1 top-rgb) (nth 2 top-rgb)))))
    (dotimes (_ 12)
      (when (< (egaf-color-contrast "#ffffff" bot-hex) 10.5)
        (setq l2 (* l2 0.86)
              bot-rgb (color-hsl-to-rgb h2 s2 l2)
              bot-hex (egaf--rgb-to-hex (nth 0 bot-rgb) (nth 1 bot-rgb) (nth 2 bot-rgb)))))
    (list :linear (float (or angle 155.0)) top-hex bot-hex)))

(defun egaf--merge-plists (base overrides)
  "Return a new plist combining BASE with OVERRIDES."
  (if (null base)
      (copy-sequence overrides)
    (if (null overrides)
        (copy-sequence base)
      (let ((out (copy-sequence base))
            (p overrides))
        (while p
          (setq out (plist-put out (car p) (cadr p))
                p (cddr p)))
        out))))

;;;; Universal Stylesheet Class Registry & `$var` Cascade

(defvar egaf--class-registry (make-hash-table :test #'eq)
  "Registry of reusable CSS-equivalent style class plists.")

(defun egaf-register-class (name style-plist)
  "Register or update reusable style class NAME with STYLE-PLIST."
  (puthash name style-plist egaf--class-registry)
  name)

(defmacro egaf-defstyle (name &rest style-plist)
  "Define a reusable declarative style class NAME with STYLE-PLIST.
STYLE-PLIST supports all box/text layout & paint attributes, `($ :var)'
references, `:hover', `:active', `:focus', `:focus-visible', `:disabled',
`:selected', `:checked', `:container' queries, and `:transition'."
  (declare (indent 1))
  `(cl-flet (($ (key &optional fallback) (list '$ key fallback)))
     (ignore #'$)
     (egaf-register-class ',name (list ,@style-plist))))

(defun egaf-class-get (name)
  "Return registered style plist for class NAME, or nil."
  (gethash name egaf--class-registry))

(defun egaf-var (key &optional fallback)
  "Construct a scoped design variable reference `($ KEY FALLBACK)'."
  (list '$ key fallback))

(defun egaf-resolve-vars (form vars)
  "Recursively resolve `($ :key &optional default)' forms in FORM against VARS."
  (cond
   ((or (null vars) (not (consp form))) form)
   ((eq (car form) '$)
    (let* ((k (cadr form))
           (fallback (nth 2 form))
           (kw (if (keywordp k) k (intern (concat ":" (symbol-name k))))))
      (if (plist-member vars kw)
          (plist-get vars kw)
        fallback)))
   ;; Do not traverse into closures/functions or structs.
   ((functionp form) form)
   (t
    (let ((changed nil)
          (out nil)
          (cur form))
      (while (consp cur)
        (let* ((item (car cur))
               (res (egaf-resolve-vars item vars)))
          (unless (eq res item) (setq changed t))
          (push res out))
        (setq cur (cdr cur)))
      (if (and (not changed) (null cur))
          form
        (let ((rebuilt (nreverse out)))
          (if cur (nconc rebuilt cur) rebuilt)))))))

(defconst egaf--pseudo-keys
  '(:hover :hover-style :active :active-style :focus :focus-style
    :focus-visible :disabled-style :selected-style :checked-style)
  "Pseudo-state plist keys merged (rather than overwritten) across classes.")

(defvar egaf--tracking-viewport-read nil
  "Dynamically set non-nil when render/style expansion reads viewport size.")

(defconst egaf--non-var-prop-keys
  '(:on-click :on-double-click :on-context-menu
    :on-pointer-down :on-pointer-up :on-hover
    :on-pointer-move :on-drag :on-wheel :on-key
    :on-click-capture :on-change :on-submit
    :draw :render :render-item :keymap :model :bind
    :dom :dom-item :virtual-items :items :data :columns :rows :groups)
  "Node property keys skipped during `($ :var)' style token resolution.")

(defun egaf--contains-var-ref-p (form)
  "Return non-nil if FORM contains any `($ ...)' variable reference.
Zero heap allocations."
  (and (consp form)
       (not (functionp form))
       (or (eq (car form) '$)
           (let ((cur form)
                 (hit nil))
             (while (and (consp cur) (not hit))
               (when (consp (car cur))
                 (setq hit (egaf--contains-var-ref-p (car cur))))
               (setq cur (cdr cur)))
             hit))))

(defun egaf--eval-container-rules (rules avail-w)
  "Evaluate `:container' breakpoint RULES against width AVAIL-W."
  (setq egaf--tracking-viewport-read t)
  (let ((acc nil)
        (w (float (or avail-w 1000.0))))
    (dolist (rule rules)
      (let* ((head (car-safe rule))
             (min-w (if (numberp head) head (and (listp head) (plist-get head :min-width))))
             (max-w (and (listp head) (plist-get head :max-width)))
             (body-pl (if (numberp head) (cdr rule) (cadr rule)))
             (ok (and (or (null min-w) (>= w (float min-w)))
                      (or (null max-w) (<= w (float max-w))))))
        (when (and ok (listp body-pl) body-pl)
          (setq acc (egaf--merge-plists acc body-pl)))))
    acc))

(defun egaf-expand-node-style (props vars &optional avail-w)
  "Expand `:class', `:container' queries, and `($ :var)' in node PROPS."
  (let* ((cls-spec (plist-get props :class))
         (classes (cond ((null cls-spec) nil)
                        ((symbolp cls-spec) (list cls-spec))
                        ((listp cls-spec) cls-spec)))
         (merged nil))
    (when classes
      (dolist (c classes)
        (when-let* ((cpl (and c (gethash c egaf--class-registry))))
          ;; Merge nested pseudo-state blocks cleanly across multiple classes.
          (let ((next (egaf--merge-plists merged cpl)))
            (dolist (pk '(:hover :active :focus :focus-visible))
              (let ((old-p (plist-get merged pk))
                    (new-p (plist-get cpl pk)))
                (when (and old-p new-p (listp old-p) (listp new-p))
                  (setq next (plist-put next pk (egaf--merge-plists old-p new-p))))))
            (setq merged next)))))
    ;; Overlay inline props over class rules (merging pseudo-state sub-plists).
    (let ((eff (if merged
                   (let ((res (egaf--merge-plists merged props)))
                     (dolist (pk '(:hover :active :focus :focus-visible))
                       (let ((old-p (plist-get merged pk))
                             (new-p (plist-get props pk)))
                         (when (and old-p new-p (listp old-p) (listp new-p))
                           (setq res (plist-put res pk (egaf--merge-plists old-p new-p))))))
                     res)
                 props)))
      ;; Evaluate `:container' responsive width breakpoints if present.
      (when-let* ((crules (plist-get eff :container)))
        (when-let* ((cmatched (egaf--eval-container-rules crules avail-w)))
          (setq eff (egaf--merge-plists eff cmatched))))
      ;; Resolve scoped `($ :var)' references across non-callback attributes.
      ;; Fast-path the >99.9% of nodes without `($ :var)' with zero allocations.
      (if (not vars)
          eff
        (let ((p eff)
              (has-var nil))
          (while (and p (not has-var))
            (let ((v (cadr p)))
              (when (and (consp v)
                         (not (memq (car p) egaf--non-var-prop-keys))
                         (egaf--contains-var-ref-p v))
                (setq has-var t)))
            (setq p (cddr p)))
          (if (not has-var)
              eff
            (let ((out nil)
                  (cur eff)
                  (any-changed nil))
              (while cur
                (let* ((k (car cur))
                       (v (cadr cur))
                       (rv (if (or (not (consp v))
                                   (memq k egaf--non-var-prop-keys))
                               v
                             (egaf-resolve-vars v vars))))
                  (unless (eq rv v) (setq any-changed t))
                  (setq out (cons rv (cons k out))))
                (setq cur (cddr cur)))
              (if any-changed (nreverse out) eff))))))))

;;;; Built-in Palettes, Aesthetics & Custom Style Presets

(defconst egaf--dark-palette
  (list
   :palette 'dark
   :dark t
   :bg                "#12161f"
   :bg-subtle         "#151a24"
   :surface           "#161b26"
   :surface-2         "#1e2636"
   :surface-hover     "#242e40"
   :surface-active    "#2b374c"
   :surface-elevated  "#1b2230"
   :surface-chrome    "#0f131a"
   :border-chrome     "#1d2433"
   :track             "#222b3b"
   :input-bg          "#0e1118"
   :scrim             "#08090c38"
   :border            "#252f42"
   :border-subtle     "#1d2433"
   :border-strong     "#37455e"
   :border-focus      "#4c8dff"
   :text              "#e6ecf5"
   :text-secondary    "#a8b3c7"
   :text-muted        "#758199"
   :text-subtle       "#556075"
   :text-inverse      "#12161f"
   :accent            "#4c8dff"
   :accent-hover      "#6ba3ff"
   :accent-soft       "#182844"
   :accent-border     "#2b4c80"
   :accent-text       "#ffffff"
   :cta-bg            "#e6ecf5"
   :cta-hover         "#ffffff"
   :cta-active        "#cbd5e1"
   :cta-text          "#12161f"
   :success           "#34c759"
   :success-soft      "#162c1e"
   :warning           "#f59e0b"
   :warning-soft      "#2d2212"
   :danger            "#ef4444"
   :danger-soft       "#30181b"
   :gold              "#eab308"
   :shadow-sm         "#00000038"
   :shadow-md         "#00000060"
   :shadow-lg         "#0000008c")
  "Calm desktop obsidian-slate dark color palette for EGAF.")

(defconst egaf--light-palette
  (list
   :palette 'light
   :dark nil
   :bg                "#f6f7f9"
   :bg-subtle         "#eef0f4"
   :surface           "#ffffff"
   :surface-2         "#eef0f4"
   :surface-hover     "#e4e7ed"
   :surface-active    "#d6dae2"
   :surface-elevated  "#ffffff"
   :surface-chrome    "#f3f5f8"
   :border-chrome     "#e5e8ef"
   :track             "#dfe3ea"
   :input-bg          "#ffffff"
   :scrim             "#0f172a33"
   :border            "#dfe3ea"
   :border-subtle     "#eceff4"
   :border-strong     "#b8c0cc"
   :border-focus      "#2563eb"
   :text              "#14171f"
   :text-secondary    "#374151"
   :text-muted        "#6b7280"
   :text-subtle       "#9ca3af"
   :text-inverse      "#ffffff"
   :accent            "#2563eb"
   :accent-hover      "#1d4ed8"
   :accent-soft       "#e6effe"
   :accent-border     "#93c5fd"
   :accent-text       "#ffffff"
   :cta-bg            "#14171f"
   :cta-hover         "#272d3a"
   :cta-active        "#374151"
   :cta-text          "#ffffff"
   :success           "#16a34a"
   :success-soft      "#dcfce7"
   :warning           "#d97706"
   :warning-soft      "#fef3c7"
   :danger            "#dc2626"
   :danger-soft       "#fee2e2"
   :gold              "#ca8a04"
   :shadow-sm         "#0f172a0f"
   :shadow-md         "#0f172a1c"
   :shadow-lg         "#0f172a2e")
  "Clean desktop daylight color palette for EGAF.")

(defconst egaf--base-scale
  (list
   :radius-xs     4.0
   :radius-sm     6.0
   :radius-md     8.0
   :radius-lg     12.0
   :radius-xl     16.0
   :radius-control 8.0
   :radius-card   12.0
   :radius-badge  999.0
   :radius-toggle 999.0
   :border-width  1.0
   :card-border-width 1.0
   :selected-border-width 2.0
   :shadow-card   nil
   :shadow-modal  'lg
   :shadow-popover 'md
   :shadow-button nil
   :density       1.0
   :space-1       4.0
   :space-2       8.0
   :space-3       12.0
   :space-4       16.0
   :space-5       20.0
   :space-6       24.0
   :space-8       32.0
   :font-xs       11.0
   :font-sm       12.0
   :font-md       13.0
   :font-lg       15.0
   :font-xl       18.0
   :font-2xl      24.0)
  "Base geometric, elevation, and typographic scale tokens.")

(defun egaf--face-hex (face attr &optional fallback)
  "Read ATTR (`:foreground' or `:background') from FACE as `#RRGGBB', or FALLBACK."
  (let ((raw (and (facep face) (face-attribute face attr nil t))))
    (if (and (stringp raw)
             (not (member raw '("unspecified" "unspecified-fg" "unspecified-bg"))))
        (let ((rgba (egaf--parse-hex-rgba raw)))
          (egaf--rgb-to-hex (nth 0 rgba) (nth 1 rgba) (nth 2 rgba)))
      fallback)))

(defun egaf--derive-emacs-palette ()
  "Derive a pure OKLCH single-hue WCAG-legible palette from Emacs faces."
  (let* ((hp (egaf-untracked (egaf-host-theme-palette :mode 'auto)))
         (dark-p (plist-get hp :dark-p))
         (base (if dark-p egaf--dark-palette egaf--light-palette))
         (bg (or (plist-get hp :surface-0) (plist-get base :bg)))
         (fg (or (plist-get hp :ink-1) (plist-get base :text)))
         (accent (or (plist-get hp :accent) (plist-get base :accent)))
         (btn-bg (egaf-host-theme--solid-button-bg accent dark-p)))
    (egaf--merge-plists
     base
     (append
      hp
      (list :palette 'emacs
            :dark dark-p
            :bg bg
            :bg-subtle (or (plist-get hp :surface-1) bg)
            :surface (or (plist-get hp :surface-1) bg)
            :surface-2 (plist-get hp :surface-2)
            :surface-hover (or (plist-get hp :hover) (plist-get hp :surface-2))
            :surface-active (or (plist-get hp :select) (plist-get hp :surface-3))
            :surface-elevated (or (plist-get hp :surface-2) bg)
            :surface-chrome (or (plist-get hp :surface-chrome)
                                (plist-get hp :surface-1)
                                bg)
            :border-chrome (plist-get hp :border-subtle)
            :track (or (plist-get hp :track) (plist-get hp :border))
            :input-bg (or (plist-get hp :sunken) (plist-get hp :surface-1) bg)
            :border (plist-get hp :border)
            :border-subtle (plist-get hp :border-subtle)
            :border-strong (plist-get hp :border-strong)
            :border-focus accent
            :text fg
            :text-secondary (egaf-color-mix fg bg 0.22)
            :text-muted (plist-get hp :ink-2)
            :text-subtle (plist-get hp :ink-3)
            :text-inverse bg
            :accent accent
            :accent-hover (egaf-color-mix accent (if dark-p "#ffffff" "#000000") 0.14)
            :accent-soft (egaf-color-alpha accent (if dark-p 0.14 0.10))
            :accent-border (egaf-color-alpha accent (if dark-p 0.32 0.24))
            :accent-text "#FFFFFF"
            :cta-bg btn-bg
            :cta-hover (egaf-color-mix btn-bg "#ffffff" 0.12)
            :cta-active (egaf-color-mix btn-bg "#000000" 0.16)
            :cta-text "#FFFFFF"
            :success (plist-get hp :ok)
            :success-soft (plist-get hp :ok-soft)
            :warning (plist-get hp :warn)
            :warning-soft (plist-get hp :warn-soft)
            :danger (plist-get hp :danger)
            :danger-soft (plist-get hp :danger-soft))))))

(defvar egaf--style-registry (make-hash-table :test #'eq)
  "Registry of user-defined EGAF style presets (`NAME -> SPEC-PLIST').")

(defun egaf--aesthetic-tokens (aesthetic dark-p mono-font)
  "Return structural & material tokens for AESTHETIC under DARK-P."
  (pcase aesthetic
    ('editorial
     (if dark-p
         (list :aesthetic 'editorial
               :font-sans "Georgia"
               :bg "#161412" :bg-subtle "#1d1a17"
               :surface "#211e1a" :surface-2 "#2b2621"
               :surface-hover "#352f29" :surface-active "#403830"
               :surface-elevated "#28231e" :input-bg "#141210"
               :border "#38312a" :border-subtle "#2c2620" :border-strong "#574c41"
               :text "#f5efe6" :text-secondary "#d6cbbd"
               :text-muted "#9c8f80" :text-subtle "#73685c"
               :accent "#e07a5f" :accent-hover "#eb947d"
               :accent-soft "#36221d" :accent-border "#784133"
               :cta-bg "#f5efe6" :cta-hover "#ffffff" :cta-text "#161412"
               :radius-xs 2.0 :radius-sm 3.0 :radius-md 4.0 :radius-lg 6.0 :radius-xl 8.0
               :radius-control 4.0 :radius-card 6.0 :radius-badge 4.0 :radius-toggle 999.0
               :border-width 1.0 :card-border-width 1.0
               :shadow-card nil :shadow-modal 'md :density 1.08)
       (list :aesthetic 'editorial
             :font-sans "Georgia"
             :bg "#fbf8f1" :bg-subtle "#f3eee3"
             :surface "#fffdf9" :surface-2 "#efe9dc"
             :surface-hover "#e5decb" :surface-active "#d8cfb8"
             :surface-elevated "#fffdf9" :input-bg "#fffdf9"
             :border "#ded6c6" :border-subtle "#ebe5d8" :border-strong "#a89d89"
             :text "#1c1917" :text-secondary "#44403c"
             :text-muted "#78716c" :text-subtle "#a8a29e"
             :accent "#b84a27" :accent-hover "#96391b"
             :accent-soft "#f9e6de" :accent-border "#dfa08a"
             :cta-bg "#1c1917" :cta-hover "#292524" :cta-text "#fbf8f1"
             :radius-xs 2.0 :radius-sm 3.0 :radius-md 4.0 :radius-lg 6.0 :radius-xl 8.0
             :radius-control 4.0 :radius-card 6.0 :radius-badge 4.0 :radius-toggle 999.0
             :border-width 1.0 :card-border-width 1.0
             :shadow-card nil :shadow-modal 'md :density 1.08)))
    ('brutalist
     (if dark-p
         (list :aesthetic 'brutalist
               :bg "#121212" :bg-subtle "#1a1a1a"
               :surface "#1e1e1e" :surface-2 "#2a2a2a"
               :surface-hover "#333333" :surface-active "#404040"
               :surface-elevated "#242424" :input-bg "#0a0a0a"
               :border "#f4f4f0" :border-subtle "#525252" :border-strong "#ffffff"
               :border-focus "#facc15"
               :text "#ffffff" :text-secondary "#e5e5e5"
               :text-muted "#a3a3a3" :text-subtle "#737373"
               :accent "#facc15" :accent-hover "#fde047"
               :accent-soft "#3b3208" :accent-border "#facc15" :accent-text "#0a0a0a"
               :cta-bg "#facc15" :cta-hover "#fde047" :cta-active "#eab308" :cta-text "#0a0a0a"
               :radius-xs 0.0 :radius-sm 0.0 :radius-md 0.0 :radius-lg 0.0 :radius-xl 0.0
               :radius-control 0.0 :radius-card 0.0 :radius-badge 0.0 :radius-toggle 0.0
               :border-width 2.0 :card-border-width 2.0 :selected-border-width 3.0
               :shadow-card '(:blur 0.0 :dx 4.0 :dy 4.0 :color "#facc15")
               :shadow-button '(:blur 0.0 :dx 2.0 :dy 2.0 :color "#f4f4f0")
               :shadow-popover '(:blur 0.0 :dx 4.0 :dy 4.0 :color "#facc15")
               :shadow-modal '(:blur 0.0 :dx 6.0 :dy 6.0 :color "#facc15")
               :density 1.0)
       (list :aesthetic 'brutalist
             :bg "#f4f0e6" :bg-subtle "#eae4d3"
             :surface "#ffffff" :surface-2 "#e8e2d2"
             :surface-hover "#fde047" :surface-active "#facc15"
             :surface-elevated "#ffffff" :input-bg "#ffffff"
             :border "#09090b" :border-subtle "#3f3f46" :border-strong "#09090b"
             :border-focus "#ea580c"
             :text "#09090b" :text-secondary "#18181b"
             :text-muted "#52525b" :text-subtle "#71717a"
             :accent "#ea580c" :accent-hover "#c2410c"
             :accent-soft "#ffedd5" :accent-border "#09090b" :accent-text "#ffffff"
             :cta-bg "#facc15" :cta-hover "#fde047" :cta-active "#eab308" :cta-text "#09090b"
             :radius-xs 0.0 :radius-sm 0.0 :radius-md 0.0 :radius-lg 0.0 :radius-xl 0.0
             :radius-control 0.0 :radius-card 0.0 :radius-badge 0.0 :radius-toggle 0.0
             :border-width 2.0 :card-border-width 2.0 :selected-border-width 3.0
             :shadow-card '(:blur 0.0 :dx 4.0 :dy 4.0 :color "#09090b")
             :shadow-button '(:blur 0.0 :dx 2.0 :dy 2.0 :color "#09090b")
             :shadow-popover '(:blur 0.0 :dx 4.0 :dy 4.0 :color "#09090b")
             :shadow-modal '(:blur 0.0 :dx 6.0 :dy 6.0 :color "#09090b")
             :density 1.0)))
    ('terminal
     (let ((mfont (or mono-font "Menlo")))
       (list :aesthetic 'terminal
             :font-sans mfont :font-mono mfont :mono-all t
             :bg (if dark-p "#0b0e14" "#f4f6f9")
             :bg-subtle (if dark-p "#10151f" "#ebeef4")
             :surface (if dark-p "#131924" "#ffffff")
             :surface-2 (if dark-p "#1b2332" "#e2e7f0")
             :surface-hover (if dark-p "#232d40" "#d5dce8")
             :surface-active (if dark-p "#2c384f" "#c5cfdf")
             :surface-elevated (if dark-p "#171e2b" "#ffffff")
             :input-bg (if dark-p "#080b10" "#ffffff")
             :border (if dark-p "#263246" "#cbd5e1")
             :border-subtle (if dark-p "#1b2434" "#e2e8f0")
             :border-strong (if dark-p "#475569" "#64748b")
             :border-focus (if dark-p "#4c8dff" "#2563eb")
             :text (if dark-p "#e2e8f0" "#0f172a")
             :text-secondary (if dark-p "#cbd5e1" "#334155")
             :text-muted (if dark-p "#94a3b8" "#64748b")
             :text-subtle (if dark-p "#64748b" "#94a3b8")
             :accent (if dark-p "#4c8dff" "#2563eb")
             :accent-hover (if dark-p "#669eff" "#1d4ed8")
             :accent-soft (if dark-p "#4c8dff22" "#2563eb16")
             :accent-border (if dark-p "#4c8dff52" "#2563eb45")
             :accent-text "#ffffff"
             :cta-bg (if dark-p "#2563eb" "#1e293b")
             :cta-hover (if dark-p "#3b82f6" "#334155")
             :cta-active (if dark-p "#1d4ed8" "#0f172a")
             :cta-text "#ffffff"
             :radius-xs 0.0 :radius-sm 0.0 :radius-md 0.0 :radius-lg 0.0 :radius-xl 0.0
             :radius-control 0.0 :radius-card 0.0 :radius-badge 0.0 :radius-toggle 0.0
             :border-width 1.0 :card-border-width 1.0
             :shadow-card nil :shadow-modal nil :shadow-button nil :density 0.88)))
    (_
     (list :aesthetic 'modern))))

(cl-defun egaf-register-style (name &key (extends 'modern) palette tokens render-overrides)
  "Register a custom reusable style preset NAME in `egaf'.
EXTENDS names a parent aesthetic (`modern', `editorial', `brutalist',
`terminal', or another registered style).  PALETTE optionally overrides the
default color mode.  TOKENS is a plist of color/geometry overrides.
RENDER-OVERRIDES is a plist of widget render override functions (e.g.
`:render-button', `:render-card')."
  (puthash name
           (list :name name
                 :extends extends
                 :palette palette
                 :tokens tokens
                 :render-overrides render-overrides)
           egaf--style-registry)
  name)

(defun egaf--resolve-scrim (base-scrim dark-p)
  "Apply `egaf-scrim-opacity' onto BASE-SCRIM (falling back to DARK-P tint)."
  (let ((op (max 0.0 (min 1.0 (float (if (numberp egaf-scrim-opacity)
                                         egaf-scrim-opacity
                                       0.22)))))
        (rgb (if (and (stringp base-scrim) (>= (length base-scrim) 7))
                 (substring base-scrim 0 7)
               (if dark-p "#08090c" "#0f172a"))))
    (egaf-color-alpha rgb op)))

(defun egaf-style-resolve (&optional palette aesthetic overrides typography)
  "Resolve PALETTE x AESTHETIC x TYPOGRAPHY x OVERRIDES into a style plist.
PALETTE is `dark', `light', `emacs', or a color plist.
AESTHETIC is `modern', `editorial', `brutalist', `terminal', or registered.
TYPOGRAPHY is a preset symbol from `egaf-typography-presets', a font stack
string, or a plist with `:font-sans', `:font-num', and `:font-mono'."
  (let* ((aes-spec (or aesthetic egaf-default-aesthetic 'modern))
         (custom-reg (and (symbolp aes-spec) (gethash aes-spec egaf--style-registry)))
         (base-aes (if custom-reg (or (plist-get custom-reg :extends) 'modern) aes-spec))
         (pal-spec (or palette
                       (and custom-reg (plist-get custom-reg :palette))
                       egaf-default-palette
                       'emacs))
         (typo-explicit-p (not (null typography)))
         (typo-pl (egaf-typography-preset (or typography egaf-default-typography 'system)))
         (typo-id (plist-get typo-pl :typography))
         (pal-pl
          (cond
           ((eq pal-spec 'light) egaf--light-palette)
           ((eq pal-spec 'emacs) (egaf--derive-emacs-palette))
           ((and (listp pal-spec) (keywordp (car pal-spec)))
            (let* ((dark-p-p (not (and (plist-member pal-spec :dark)
                                       (null (plist-get pal-spec :dark)))))
                   (base (if dark-p-p egaf--dark-palette egaf--light-palette))
                   (res (egaf--merge-plists base pal-spec)))
              ;; Auto-derive harmonized interactive tokens when custom palettes
              ;; override `:cta-bg' or `:accent' without listing every derived shade.
              (when (and (plist-member pal-spec :cta-bg)
                         (stringp (plist-get pal-spec :cta-bg)))
                (let ((cbg (plist-get pal-spec :cta-bg)))
                  (unless (plist-member pal-spec :cta-hover)
                    (setq res (plist-put res :cta-hover
                                         (egaf-color-mix cbg (if dark-p-p "#ffffff" "#000000") 0.10))))
                  (unless (plist-member pal-spec :cta-active)
                    (setq res (plist-put res :cta-active
                                         (egaf-color-mix cbg "#000000" 0.18))))))
              (when (and (plist-member pal-spec :accent)
                         (stringp (plist-get pal-spec :accent)))
                (let ((acc (plist-get pal-spec :accent)))
                  (unless (plist-member pal-spec :accent-hover)
                    (setq res (plist-put res :accent-hover
                                         (egaf-color-mix acc (if dark-p-p "#ffffff" "#000000") 0.12))))
                  (unless (plist-member pal-spec :border-focus)
                    (setq res (plist-put res :border-focus acc)))))
              res))
           (t egaf--dark-palette)))
         (dark-p (plist-get pal-pl :dark))
         (mono (or egaf-mono-font-family
                   (let ((f (and (facep 'default)
                                 (face-attribute 'default :family nil t))))
                     (and (stringp f) (not (string-empty-p f)) f))))
         (merged (egaf--merge-plists
                  (append egaf--base-scale
                          (list :typography typo-id
                                :typography-label (plist-get typo-pl :label)
                                :font-sans egaf-font-family
                                :font-num "tabular"
                                :font-mono mono))
                  pal-pl))
         (aes-toks (egaf--aesthetic-tokens base-aes dark-p mono)))
    (if (eq pal-spec 'emacs)
        (let ((geom-only nil)
              (p aes-toks))
          (while p
            (let ((k (car p)) (v (cadr p)))
              (when (memq k '(:aesthetic :radius-xs :radius-sm :radius-md :radius-lg
                              :radius-xl :radius-control :radius-card :radius-badge
                              :radius-toggle :border-width :card-border-width
                              :selected-border-width :shadow-card :shadow-modal
                              :shadow-button :density :font-sans :mono-all))
                (setq geom-only (plist-put geom-only k v))))
            (setq p (cddr p)))
          (setq merged (egaf--merge-plists merged geom-only)))
      (setq merged (egaf--merge-plists merged aes-toks)))
    (when custom-reg
      (setq merged (plist-put merged :aesthetic (plist-get custom-reg :name)))
      (when-let* ((ct (plist-get custom-reg :tokens)))
        (setq merged (egaf--merge-plists merged ct)))
      (when-let* ((ro (plist-get custom-reg :render-overrides)))
        (setq merged (plist-put merged :render-overrides
                                (egaf--merge-plists
                                 (plist-get merged :render-overrides) ro)))))
    ;; Apply typography axis (`system' explicitly clears non-terminal sans to OS default
    ;; when requested directly; named CJKxLatin presets supply `:font-sans'/`:font-num'/`:font-mono').
    (setq merged (plist-put merged :typography typo-id)
          merged (plist-put merged :typography-label (plist-get typo-pl :label))
          merged (plist-put merged :typography-hint (plist-get typo-pl :hint))
          merged (plist-put merged :typography-latin (plist-get typo-pl :latin))
          merged (plist-put merged :typography-cjk (plist-get typo-pl :cjk)))
    (cond
     ((not (eq typo-id 'system))
      (when-let* ((fs (plist-get typo-pl :font-sans)))
        (setq merged (plist-put merged :font-sans fs)))
      (when-let* ((fnm (plist-get typo-pl :font-num)))
        (setq merged (plist-put merged :font-num fnm)))
      (when-let* ((fm (plist-get typo-pl :font-mono)))
        (setq merged (plist-put merged :font-mono fm))))
     (typo-explicit-p
      (unless (plist-get merged :mono-all)
        (setq merged (plist-put merged :font-sans egaf-font-family)))
      (setq merged (plist-put merged :font-num "tabular")
            merged (plist-put merged :font-mono mono))))
    (let ((explicit-scrim (or (and (listp pal-spec)
                                   (keywordp (car pal-spec))
                                   (plist-member pal-spec :scrim))
                              (and custom-reg
                                   (plist-member (plist-get custom-reg :tokens) :scrim))
                              (and overrides
                                   (plist-member overrides :scrim)))))
      (when overrides
        (setq merged (egaf--merge-plists merged overrides)))
      (unless explicit-scrim
        (setq merged (plist-put merged :scrim
                                (egaf--resolve-scrim (plist-get merged :scrim) dark-p))))
      merged)))

(defun egaf-style-get (style key &optional default)
  "Return token KEY from resolved STYLE plist, or DEFAULT if absent."
  (let ((val (plist-get style key)))
    (if (or val (plist-member style key)) val default)))

(defun egaf-style-override (style slot)
  "Return widget render override function for SLOT in STYLE, or nil."
  (when-let* ((ov (plist-get style :render-overrides)))
    (plist-get ov slot)))

;;;; Mobile-to-Desktop Responsive Breakpoints

(defconst egaf--breakpoint-order '(xs sm md lg xl)
  "Ordered mobile-first responsive width breakpoint tiers.")

(defun egaf-breakpoint (&optional width)
  "Return responsive tier symbol (`xs', `sm', `md', `lg', or `xl') for WIDTH.
When WIDTH is nil, reads the active render context viewport width.
Tier thresholds:
  `xs' < 480 px (mobile / narrow split)
  `sm' 480..639 px (large mobile / compact split)
  `md' 640..899 px (tablet / half split)
  `lg' 900..1199 px (desktop)
  `xl' >= 1200 px (wide desktop)."
  (unless width
    (setq egaf--tracking-viewport-read t))
  (let ((w (float (or width
                      (and (boundp 'egaf--current-context)
                           (plist-get egaf--current-context :vw))
                      1000.0))))
    (cond
     ((< w 480.0)  'xs)
     ((< w 640.0)  'sm)
     ((< w 900.0)  'md)
     ((< w 1200.0) 'lg)
     (t            'xl))))

(defun egaf-responsive (spec &optional width)
  "Resolve mobile-first responsive value from plist SPEC for WIDTH.
SPEC maps breakpoint keywords `:xs', `:sm', `:md', `:lg', `:xl' (or `:base'
as alias for `:xs') to values.  Returns the value at the active tier or the
nearest smaller defined tier, falling back to the first defined tier."
  (let* ((bp (egaf-breakpoint width))
         (idx (or (cl-position bp egaf--breakpoint-order) 0))
         (found nil)
         (val nil))
    (cl-loop for i from idx downto 0 until found do
             (let* ((sym (nth i egaf--breakpoint-order))
                    (kw (intern (format ":%s" sym))))
               (cond
                ((plist-member spec kw)
                 (setq val (plist-get spec kw) found t))
                ((and (= i 0) (plist-member spec :base))
                 (setq val (plist-get spec :base) found t)))))
    (unless found
      (cl-loop for sym in egaf--breakpoint-order until found do
               (let ((kw (intern (format ":%s" sym))))
                 (when (plist-member spec kw)
                   (setq val (plist-get spec kw) found t)))))
    val))

;;;; Cross-Platform UI Scaling & Emacs-Idiomatic Dimension Resolution

(defvar egaf-scale-change-hook nil
  "Normal hook run after `egaf-scale' changes via `setopt' / Customize.")

(defcustom egaf-scale 'auto
  "Global UI density & HiDPI scale for all EGAF applications.
- `auto' (or nil, default): Automatically scale to match the host Emacs frame's
  OS DPI and base font height (16 px `1rem' baseline = 1.0x), harmonizing macOS
  Retina, Windows 150%/200% DPI-aware frames, Linux Wayland/X11 `Xft.dpi', and
  custom Emacs font sizes with zero manual tuning.
- Positive number (e.g. 0.9, 1.25, 1.5): Multiply the automatic OS/font scale
  by this relative density preference across all EGAF apps and popups.
- `(:fixed . N)' or `(fixed . N)': Lock exact raw scale factor N (0.5-3.5)
  ignoring automatic font/DPI scaling."
  :type '(choice (const :tag "Automatic (match frame DPI & font)" auto)
                 (number :tag "Relative scale multiplier (e.g. 0.9, 1.25)")
                 (cons :tag "Fixed raw scale" (const :fixed) (number :tag "Scale")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egaf--refresh-all-scales)
           (egaf--refresh-all-scales))
         (run-hooks 'egaf-scale-change-hook))
  :group 'egaf)

(defun egaf--frame-em-px (&optional frame)
  "Return base font glyph height in FRAME coordinates, ignoring `line-spacing'.
Unwraps child-frames to their parent frame.  Returns 16.0 on TTY/batch frames
for deterministic 1.0x headless layout and tests."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (graphic-p (and f (display-graphic-p f)))
         (raw-h (and graphic-p
                     (ignore-errors
                       (let ((sp (frame-parameter f 'line-spacing))
                             (fch (frame-char-height f)))
                         (cond
                          ((integerp sp) (max 8 (- fch sp)))
                          ((floatp sp)
                           (max 8 (round (/ (float fch) (+ 1.0 (max 0.0 sp))))))
                          (t fch)))))))
    (if (and (numberp raw-h) (>= raw-h 8))
        (float raw-h)
      16.0)))

(defun egaf--resolve-scale-spec (spec &optional frame)
  "Resolve UI scale SPEC (`auto', number multiplier, or `(:fixed . N)') on FRAME."
  (let* ((em (egaf--frame-em-px frame))
         (auto-sc (max 0.75 (min 3.0 (/ em 16.0)))))
    (cond
     ((or (null spec) (eq spec 'auto) (eq spec 'inherit))
      auto-sc)
     ((and (consp spec) (memq (car spec) '(:fixed fixed))
           (numberp (cdr spec)) (> (cdr spec) 0))
      (max 0.5 (min 3.5 (float (cdr spec)))))
     ((and (numberp spec) (> spec 0))
      (max 0.5 (min 3.5 (* auto-sc (float spec)))))
     (t auto-sc))))

(defun egaf-scale (&optional frame override)
  "Return effective UI scale factor for FRAME (1.0 at standard 16 px baseline).
When OVERRIDE is provided (and not nil/`inherit'), composes it on top of
`egaf-scale': a positive number multiplies the global scale, `(:fixed . N)'
locks an exact raw scale, and `auto' uses pure frame DPI/font scaling."
  (let ((global-sc (egaf--resolve-scale-spec egaf-scale frame)))
    (cond
     ((or (null override) (eq override 'inherit))
      global-sc)
     ((eq override 'auto)
      (egaf--resolve-scale-spec 'auto frame))
     ((and (consp override) (memq (car override) '(:fixed fixed))
           (numberp (cdr override)) (> (cdr override) 0))
      (max 0.5 (min 3.5 (float (cdr override)))))
     ((and (numberp override) (> override 0))
      (max 0.5 (min 3.5 (* global-sc (float override)))))
     (t global-sc))))

(defun egaf-dp->px (dp &optional frame override)
  "Convert density-independent logical pixels DP to FRAME pixels."
  (* (float dp) (egaf-scale frame override)))

(defun egaf--frame-char-w (&optional frame override)
  "Return effective character column width in FRAME coordinate pixels."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (sc (egaf-scale f override)))
    (if (and f (display-graphic-p f))
        (float (max 4 (or (ignore-errors (frame-char-width f)) 9)))
      (* 9.0 sc))))

(defun egaf--frame-char-h (&optional frame override)
  "Return effective text line height in FRAME coordinate pixels."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (sc (egaf-scale f override)))
    (if (and f (display-graphic-p f))
        (float (max 8 (or (ignore-errors (frame-char-height f)) 16)))
      (* 16.0 sc))))

(cl-defun egaf-resolve-dim
    (spec &key (axis 'x) default-dp container-px min-dp max-dp frame scale-override)
  "Resolve Emacs-idiomatic dimension SPEC into FRAME coordinate pixels.
SPEC may be:
- `auto' or nil: DEFAULT-DP scaled by `egaf-scale'.
- integer N (> 0): Emacs character columns (AXIS `x') or text lines (AXIS `y').
- float F (0.0 < F < 1.0): fraction of CONTAINER-PX (or FRAME pixel dimension).
- float F (>= 1.0): multiple of frame base font height (`em').
- `(dp . N)': density-independent logical pixels (scaled by `egaf-scale').
- `(px . N)' or `(text-pixels . N)': raw unscaled frame pixels.
Clamps to `[MIN-DP * scale, MAX-DP * scale]' when bounds are provided."
  (let* ((f (or (and (framep frame) (frame-live-p frame)
                     (or (frame-parent frame) frame))
                (let ((sf (selected-frame)))
                  (and (frame-live-p sf) (or (frame-parent sf) sf)))))
         (sc (egaf-scale f scale-override))
         (fallback-box
          (float
           (or container-px
               (and f (display-graphic-p f)
                    (if (eq axis 'x) (frame-pixel-width f) (frame-pixel-height f)))
               (if (eq axis 'x) (* 1280.0 sc) (* 800.0 sc)))))
         (raw
          (cond
           ((or (null spec) (eq spec 'auto))
            (* (float (or default-dp 0.0)) sc))
           ((and (consp spec) (eq (car spec) 'dp)
                 (numberp (cdr spec)) (> (cdr spec) 0))
            (* (float (cdr spec)) sc))
           ((and (consp spec)
                 (memq (car spec) '(px text-pixels))
                 (numberp (cdr spec)) (> (cdr spec) 0))
            (float (cdr spec)))
           ((and (integerp spec) (> spec 0))
            (* (float spec)
               (if (eq axis 'x)
                   (egaf--frame-char-w f scale-override)
                 (egaf--frame-char-h f scale-override))))
           ((and (floatp spec) (> spec 0.0) (< spec 1.0))
            (* spec fallback-box))
           ((and (floatp spec) (>= spec 1.0))
            (* spec 16.0 sc))
           (t (* (float (or default-dp 0.0)) sc))))
         (val (if min-dp (max (* (float min-dp) sc) raw) raw))
         (val (if max-dp (min (* (float max-dp) sc) val) val)))
    (float val)))

(provide 'egaf-style)
;;; egaf-style.el ends here
