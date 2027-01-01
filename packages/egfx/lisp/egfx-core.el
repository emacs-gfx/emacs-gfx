;;; egfx-core.el --- Internal L0 state, native module loader and capabilities -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal L0 foundation for `egfx': dynamic module loading, capability
;; probing, input policy mapping, color parsing, and internal surface state.
;; Upper-layer applications never interact with this module directly; they use
;; the pure-Elisp `egfx-canvas' API exported by `egfx.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function egfx--native-version "egfx-core" ())
(declare-function egfx--native-gpu-available-p "egfx-core" ())
(declare-function egfx--native-container-available-p "egfx-core" ())
(declare-function egfx--native-platform-info "egfx-core" ())
(declare-function egfx--native-gamepads "egfx-core" ())
(declare-function egfx--native-abi-handle "egfx-core" ())
(declare-function egfx--native-providers "egfx-core" ())
(declare-function egfx--native-set-event-channel "egfx-core" (pipe-process))
(declare-function egfx--native-consume-tooltip-dismiss "egfx-core" ())
(declare-function egfx--native-surface-create "egfx-core"
                  (provider &optional transparent opacity corner z-index
                            pointer-mode keyboard-mode pacing fps
                            bg-r bg-g bg-b bg-a init-args
                            fit-mode filter-mode))
(declare-function egfx--native-offscreen-create "egfx-core"
                  (provider &optional init-args))
(declare-function egfx--native-surface-configure "egfx-core"
                  (handle window-id title outer-x outer-y content-w content-h is-child
                          x y w h clip-x clip-y clip-w clip-h visible
                          &optional transparent opacity corner z-index
                          pointer-mode keyboard-mode pacing fps
                          bg-r bg-g bg-b bg-a holes fit-mode filter-mode
                          right-hit-inset gamepad-enabled target-vec))
(declare-function egfx--native-surface-set-provider "egfx-core"
                  (handle provider &optional init-args))
(declare-function egfx--native-surface-call "egfx-core"
                  (handle method &rest args))
(declare-function egfx--native-surface-invalidate "egfx-core" (handle))
(declare-function egfx--native-surface-poll-events "egfx-core" (handle))
(declare-function egfx--native-surface-grab-rgba "egfx-core" (handle width height))
(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))
(declare-function egfx--native-surface-frame-count "egfx-core" (handle))
(declare-function egfx--native-surface-set-ime-spot "egfx-core"
                  (handle active &optional x y w h))
(declare-function egfx--native-notify-frame-focus "egfx-core" (handle &optional focused))
(declare-function egfx--native-host-fsm-selftest "egfx-core" ())
(declare-function egfx--native-surface-destroy "egfx-core" (handle))
(declare-function egfx--native-canvas-blit "egfx-core" (canvas rgba width height))
(declare-function egfx--native-encode-tiff "egfx-core" (rgba width height))
(declare-function egfx-install--maybe-auto-native "egfx-install" (package &optional existing-file))

(define-error 'egfx-error "EGFX error")

(defgroup egfx nil
  "Pure-Elisp hardware-accelerated canvas and graphics engine for Emacs."
  :group 'multimedia
  :prefix "egfx-")

(defcustom egfx-default-backend 'auto
  "Default rendering backend for newly created `egfx' canvases.
Supported symbols are `auto', `native-gpu', `native-container',
`emacs-canvas', `image', `kitty', `halfblock', `ascii', `remote', and `mock'."
  :type '(choice (const auto) (const native-gpu) (const native-container)
                 (const emacs-canvas) (const image) (const kitty)
                 (const halfblock) (const ascii) (const remote) (const mock))
  :group 'egfx)

(defcustom egfx-occlusion-strategy 'auto
  "Default occlusion handling policy when floating panels overlap a canvas.
`auto' punches real-time holes for floating child frames and falls back to
in-memory snapshots for full occlusion.  `mask', `snapshot', and `hide'
force a single strategy."
  :type '(choice (const auto) (const mask) (const snapshot) (const hide))
  :group 'egfx)

(defvar egfx-occlusion-detectors nil
  "Hook functions queried to detect floating UI occluding a native canvas.
Each function receives `(SURFACE FRAME)' and returns nil, t (fully occluded),
or a list of `(X Y W H)' frame-relative logical pixel rectangles.")

(defvar egfx--default-fallback '(emacs-canvas image kitty halfblock ascii)
  "Ordered internal fallback backends tried when GPU acceleration is unavailable.")

(defvar egfx--event-poll-interval 0.016
  "Internal fallback polling interval when OS pipe wakeup is unavailable.")

(defvar egfx--ascii-ramp " .:-=+*#%@"
  "Luminance ramp from dark to light used by the `ascii' fallback backend.")

(defvar egfx--native-module-file nil
  "Explicit path to the compiled `egfx-core' dynamic module, or nil to auto-detect.")

(defconst egfx--native-abi-version "3"
  "Native ABI directory version for cached prebuilt `egfx-core' binaries.")

(defvar egfx--loaded-module-file nil
  "Loaded path of the `egfx-core' dynamic module, or nil.")

(defvar egfx--module-failed nil
  "Cons of (FILE . MTIME) when loading that module file previously failed.")

(defvar egfx--module-last-error nil
  "Human-readable error string from the last native module load failure, or nil.")

(defconst egfx--text-flag-bold      1)
(defconst egfx--text-flag-italic    2)
(defconst egfx--text-flag-underline 4)
(defconst egfx--text-flag-strike    8)
(defconst egfx--text-flag-semibold  16)

(defun egfx--encode-text-flags (weight italic underline strike)
  "Pack text style attributes into C `EGFX_TEXT_*' bitmask."
  (logior
   (pcase weight
     ((or 'bold 'extra-bold 'ultra-bold) egfx--text-flag-bold)
     ((or 'semi-bold 'semibold 'demibold 'medium) egfx--text-flag-semibold)
     (_ 0))
   (if italic egfx--text-flag-italic 0)
   (if underline egfx--text-flag-underline 0)
   (if strike egfx--text-flag-strike 0)))

(defvar egfx--surfaces nil
  "List of currently live internal `egfx-surface' instances.")

(defvar egfx--canvases nil
  "List of currently live `egfx-canvas' instances.")

(defvar egfx--id-counter 0
  "Monotonic counter for unique surface identifiers.")

(cl-defstruct (egfx-surface (:constructor egfx--surface-make))
  "Internal low-level graphics surface managed behind `egfx-canvas'."
  id
  live-p
  backend
  provider
  native-handle
  anchor
  width
  height
  scale
  transparent
  opacity
  corner-radius
  background
  z-index
  pointer-mode
  keyboard-mode
  gamepad-enabled
  pacing
  fps
  fit-mode
  filter-mode
  occlusion-mode
  multi-window
  on-event
  on-resize
  on-error
  on-destroy
  visible
  occluded-p
  occlusion-holes
  occlusion-image
  last-geometry
  last-configure-key
  ime-rect
  ime-pushed-rect
  last-pixels
  last-pixels-w
  last-pixels-h
  canvas-spec
  fallback-overlay
  owned-overlay
  mirror-overlays
  mirror-last-time
  kitty-id
  frames)

(defun egfx--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-native-cache-dir ()
  "Return user cache root for prebuilt `emacs-gfx' native modules."
  (let ((xdg (getenv "XDG_CACHE_HOME")))
    (expand-file-name
     "emacs-gfx/native"
     (if (and xdg (not (string-empty-p xdg))) xdg (expand-file-name "~/.cache")))))

(defun egfx--cache-module-paths ()
  "Return candidate user-cache paths for a prebuilt `egfx-core' dynamic module."
  (list (expand-file-name
         (format "egfx/%s/egfx-core.%s"
                 egfx--native-abi-version
                 (egfx--module-extension))
         (egfx-native-cache-dir))))

(defun egfx--discover-module-path ()
  "Locate the compiled `egfx-core' dynamic module on disk, or return nil."
  (let* ((root (or (let ((lib (ignore-errors (locate-library "egfx"))))
                     (and lib (not (string-suffix-p ".eln" lib))
                          (file-name-directory lib)))
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        (expand-file-name ".." (file-name-directory load-file-name)))))
         (ext (egfx--module-extension))
         (candidates
          (append
           (delq nil
                 (list egfx--native-module-file
                       (and root (expand-file-name (format "native/egfx-core.%s" ext) root))))
           (egfx--cache-module-paths))))
    (cl-find-if #'file-exists-p candidates)))

(defun egfx--load-module ()
  "Load the optional `egfx-core' native dynamic module once, returning path or nil."
  (let ((want-abi (string-to-number egfx--native-abi-version)))
    (cond
     (egfx--loaded-module-file egfx--loaded-module-file)
     ((fboundp 'egfx--native-version)
      (let ((ver (ignore-errors (egfx--native-version))))
        (if (eql ver want-abi)
            (setq egfx--module-last-error nil
                  egfx--loaded-module-file (or (egfx--discover-module-path) t))
          (setq egfx--module-last-error
                (format "ABI mismatch: loaded %S, expected %d" ver want-abi))
          nil)))
     ((not (fboundp 'module-load))
      (setq egfx--module-last-error "Emacs built without dynamic module support")
      nil)
     (t
      (let* ((found (egfx--discover-module-path))
             (file (if (and (null egfx--native-module-file)
                            (fboundp 'egfx-install--maybe-auto-native))
                       (or (egfx-install--maybe-auto-native 'egfx found) found)
                     found)))
        (if (not file)
            (progn
              (setq egfx--module-last-error
                    (format "egfx-core.%s not found (run M-x egfx-install-native RET egfx or build from source)"
                            (egfx--module-extension)))
              nil)
          (let* ((attrs (file-attributes file))
                 (mtime (and attrs (file-attribute-modification-time attrs))))
            (unless (and (consp egfx--module-failed)
                         (equal (car egfx--module-failed) file)
                         (equal (cdr egfx--module-failed) mtime))
              (let ((load-err nil))
                (if (condition-case err
                        (progn (module-load file) t)
                      (error
                       (setq load-err (error-message-string err))
                       nil))
                    (let ((ver (and (fboundp 'egfx--native-version)
                                    (ignore-errors (egfx--native-version)))))
                      (if (eql ver want-abi)
                          (setq egfx--module-failed nil
                                egfx--module-last-error nil
                                egfx--loaded-module-file file)
                        (setq egfx--module-failed (cons file mtime)
                              egfx--module-last-error
                              (format "ABI mismatch in %s: loaded %S, expected %d"
                                      file ver want-abi))
                        nil))
                  (setq egfx--module-failed (cons file mtime)
                        egfx--module-last-error
                        (format "Failed to load %s: %s" file (or load-err "unknown error")))
                  nil))))))))))

(defvar egfx--w32-gpu-verified nil
  "Non-nil once Win32 D3D11 GPU availability has been verified in this process.
Preserves `native-gpu' readiness while all `w32' frames are minimized (`icon'),
even on pre-0.2.14 `egfx-core.dll' binaries whose `GetClientRect' returned 0x0.")

(defvar egfx--w32-container-verified nil
  "Non-nil once Win32 native child-HWND hosting has been verified.")

(defun egfx--w32-all-frames-iconic-p (frame)
  "Return non-nil on Windows when FRAME is `w32' and no `w32' frame is `t'-visible."
  (and (eq system-type 'windows-nt)
       (eq (window-system frame) 'w32)
       (not (cl-some (lambda (fr)
                       (and (frame-live-p fr)
                            (eq (window-system fr) 'w32)
                            (eq (frame-visible-p fr) t)))
                     (frame-list)))))

(defun egfx--native-gpu-ready-p (&optional frame)
  "Return non-nil when hardware GPU rendering is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx--load-module)
         (fboundp 'egfx--native-gpu-available-p)
         (or (when (egfx--native-gpu-available-p)
               (when (eq system-type 'windows-nt)
                 (setq egfx--w32-gpu-verified t))
               t)
             (and egfx--w32-gpu-verified
                  (egfx--w32-all-frames-iconic-p f)))
         (let ((pinfo (and (fboundp 'egfx--native-platform-info)
                           (egfx--native-platform-info))))
           (or (not (eq (plist-get pinfo :display) 'wayland))
               (plist-get pinfo :subsurface)))
         t)))

(defun egfx--native-container-ready-p (&optional frame)
  "Return non-nil when pure OS native child-view hosting is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx--load-module)
         (fboundp 'egfx--native-container-available-p)
         (or (when (egfx--native-container-available-p)
               (when (eq system-type 'windows-nt)
                 (setq egfx--w32-container-verified t))
               t)
             (and egfx--w32-container-verified
                  (egfx--w32-all-frames-iconic-p f)))
         t)))

(defun egfx--native-backend-p (backend)
  "Return non-nil when BACKEND is hosted by the `egfx-core' native module."
  (memq backend '(native-gpu native-container)))

(defun egfx--emacs-canvas-ready-p (&optional frame)
  "Return non-nil when Emacs 32 native `:type canvas' images are usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (image-type-available-p 'canvas)
         (fboundp 'canvas-refresh)
         (egfx--load-module)
         (fboundp 'egfx--native-platform-info)
         (plist-get (egfx--native-platform-info) :canvas-blit)
         t)))

(defun egfx--image-ready-p (&optional frame)
  "Return non-nil when Emacs image display is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (display-graphic-p f)
         (or (image-type-available-p 'tiff)
             (image-type-available-p 'pbm))
         t)))

(defun egfx--kitty-ready-p (&optional frame)
  "Return non-nil when Kitty terminal graphics look available on FRAME."
  (let* ((f (or frame (selected-frame)))
         (prog (downcase (or (getenv "TERM_PROGRAM") "")))
         (ver (or (getenv "TERM_PROGRAM_VERSION") "")))
    (and (not (display-graphic-p f))
         (or (getenv "KITTY_WINDOW_ID")
             (member prog '("wezterm" "ghostty" "kitty"))
             (and (string= prog "iterm.app")
                  (string-match "\\`\\([0-9]+\\)\\.\\([0-9]+\\)" ver)
                  (let ((maj (string-to-number (match-string 1 ver)))
                        (min (string-to-number (match-string 2 ver))))
                    (or (> maj 3) (and (= maj 3) (>= min 6))))))
         t)))

(defvar egfx--color-cache (make-hash-table :test 'equal :size 128)
  "Current-generation cache mapping normalized color keys to `(R G B A)' floats.")

(defvar egfx--color-cache-prev (make-hash-table :test 'equal :size 128)
  "Previous-generation color RGBA cache rotated on overflow.")

(defvar egfx--color-u32-cache (make-hash-table :test 'equal :size 128)
  "Current-generation cache mapping color strings to packed RGBA8 `u32'.")

(defvar egfx--color-u32-cache-prev (make-hash-table :test 'equal :size 128)
  "Previous-generation packed color cache rotated on overflow.")

(defun egfx--color-u32-lookup (color)
  "Look up or compute packed RGBA8 `u32' for string COLOR using two-gen cache."
  (or (gethash color egfx--color-u32-cache)
      (let ((prev (gethash color egfx--color-u32-cache-prev)))
        (if prev
            (puthash color prev egfx--color-u32-cache)
          (let ((packed (egfx--rgba-list-to-u32
                         (egfx--parse-color-rgba color 1.0) 1.0)))
            (when (>= (hash-table-count egfx--color-u32-cache) 1024)
              (setq egfx--color-u32-cache-prev egfx--color-u32-cache
                    egfx--color-u32-cache (make-hash-table :test 'equal :size 128)))
            (puthash color packed egfx--color-u32-cache))))))

(defun egfx--rgba-list-to-u32 (rgba &optional opacity)
  "Pack `(R G B A)' 0..1 float list RGBA (scaled by OPACITY) into RGBA8 `u32'."
  (if (null rgba)
      0
    (let* ((op (if opacity (float opacity) 1.0))
           (r (min 255 (max 0 (round (* 255.0 (nth 0 rgba))))))
           (g (min 255 (max 0 (round (* 255.0 (nth 1 rgba))))))
           (b (min 255 (max 0 (round (* 255.0 (nth 2 rgba))))))
           (a (min 255 (max 0 (round (* 255.0 (* (nth 3 rgba) op)))))))
      (logior r (ash g 8) (ash b 16) (ash a 24)))))

(defun egfx--parse-color-u32 (color &optional opacity)
  "Parse COLOR into packed RGBA8 `u32' (`R | G<<8 | B<<16 | A<<24') with OPACITY."
  (if (and (stringp color) (or (null opacity) (= opacity 1.0)))
      (egfx--color-u32-lookup color)
    (let* ((op (if opacity (float opacity) 1.0))
           (base
            (cond
             ((null color) 0)
             ((stringp color) (egfx--color-u32-lookup color))
             (t
              (egfx--rgba-list-to-u32 (egfx--parse-color-rgba color 1.0) 1.0)))))
      (if (= op 1.0)
          base
        (let ((a (min 255 (max 0 (round (* (float (logand (ash base -24) #xff)) op))))))
          (logior (logand base #xffffff) (ash a 24)))))))

(defsubst egfx--write-u32 (buf pos v)
  "Write 32-bit integer V in little-endian order into unibyte BUF at POS."
  (let ((n (logand (truncate v) #xffffffff)))
    (aset buf pos (logand n #xff))
    (aset buf (+ pos 1) (logand (ash n -8) #xff))
    (aset buf (+ pos 2) (logand (ash n -16) #xff))
    (aset buf (+ pos 3) (logand (ash n -24) #xff))))

(defvar w32-ansi-code-page)

(defconst egfx--unibyte-hi-re (unibyte-string ?\[ #x80 ?- #xff ?\])
  "Regexp matching any non-ASCII byte (`0x80..0xFF') in a unibyte string.")

(defconst egfx--surrogate-char-re "[\xd800-\xdfff]"
  "Regexp matching UTF-16 surrogate codepoints (`#xD800..#xDFFF').
Kept to 2,048 codepoints so Emacs `search.c' compiles it in microseconds even
when the 20-slot regexp cache turns over.")

(defconst egfx--non-utf8-char-re "[^\x00-\xd7ff\xe000-\x10ffff]"
  "Regexp matching Emacs chars rejected or shrunk by UTF-8 FFI encoding.
Used only on the slow replacement path after `egfx--has-non-utf8-char-p' hits.")

(defsubst egfx--has-non-utf8-char-p (str)
  "Return non-nil when multibyte STR has surrogates, non-Unicode, or raw bytes.
Short-circuits pure 7-bit ASCII in O(1) via `string-bytes' and scans multibyte
strings in C via `unencodable-char-position' plus `egfx--surrogate-char-re'."
  (and (> (string-bytes str) (length str))
       (or (unencodable-char-position 0 (length str) 'utf-8 nil str)
           (save-match-data
             (string-match-p egfx--surrogate-char-re str)))))

(defconst egfx--eight-bit-run-re (format "[%c-%c]+" #x3fff80 #x3fffff)
  "Regexp matching contiguous raw eight-bit byte runs in a multibyte string.")

(defun egfx--decode-unibyte-utf8 (bytes)
  "Decode unibyte BYTES into a strict valid-Unicode multibyte string.
Tries UTF-8 first, then the platform ANSI / locale coding systems (e.g.
Windows `w32-ansi-code-page' `cp936' for `w32font' CJK family names), and
replaces any undecodable bytes with U+FFFD so `(string-bytes RESULT)' always
equals the exact byte length copied across FFI by `copy_string_contents'."
  (save-match-data
    (let ((utf8 (decode-coding-string bytes 'utf-8-unix)))
      (if (not (egfx--has-non-utf8-char-p utf8))
          (substring-no-properties utf8)
        (let* ((w32-cp (let ((cp (bound-and-true-p w32-ansi-code-page)))
                         (and (integerp cp) (> cp 0)
                              (intern (format "cp%d" cp)))))
               (cands (list w32-cp
                            (bound-and-true-p locale-coding-system)
                            (bound-and-true-p default-file-name-coding-system)))
               (decoded nil))
          (while (and cands (null decoded))
            (let ((cs (pop cands)))
              (when (and cs (coding-system-p cs))
                (let ((base (coding-system-base cs)))
                  (unless (memq base '(utf-8 utf-8-emacs utf-8-auto
                                             raw-text no-conversion
                                             binary undecided))
                    (let* ((cs-unix (or (ignore-errors
                                          (coding-system-change-eol-conversion
                                           base 'unix))
                                        cs))
                           (cand (ignore-errors
                                   (decode-coding-string bytes cs-unix))))
                      (when (and (stringp cand)
                                 (not (egfx--has-non-utf8-char-p cand)))
                        (setq decoded (substring-no-properties cand)))))))))
          (or decoded
              (substring-no-properties
               (replace-regexp-in-string
                egfx--non-utf8-char-re "\ufffd" utf8 t t))))))))

(defun egfx--sanitize-utf8-str (str)
  "Sanitize multibyte STR so every character is a valid Unicode scalar value.
Recovers contiguous raw eight-bit byte runs (such as Windows `w32' ANSI font
names concatenated into a multibyte string) via `egfx--decode-unibyte-utf8',
then replaces any remaining surrogates or non-Unicode chars with U+FFFD."
  (save-match-data
    (let ((s (if (and (unencodable-char-position 0 (length str) 'utf-8 nil str)
                      (string-match-p egfx--eight-bit-run-re str))
                 (replace-regexp-in-string
                  egfx--eight-bit-run-re
                  (lambda (run)
                    (egfx--decode-unibyte-utf8
                     (apply #'unibyte-string
                            (mapcar (lambda (c) (logand c #xff)) run))))
                  str t t)
               str)))
      (if (egfx--has-non-utf8-char-p s)
          (substring-no-properties
           (replace-regexp-in-string egfx--non-utf8-char-re "\ufffd" s t t))
        (substring-no-properties s)))))

(defsubst egfx--to-utf8-str (raw)
  "Return RAW as a valid-Unicode string whose `string-bytes' equals UTF-8 bytes.
Zero-copy on the fast path for pure ASCII unibyte and valid Unicode multibyte
strings; decodes locale-encoded unibyte or raw eight-bit bytes safely so
`scene-apply' / `submit-frame' offsets never mismatch C `copy_string_contents'."
  (let ((s (cond ((null raw) "")
                 ((stringp raw) raw)
                 (t (format "%s" raw)))))
    (cond
     ((= (length s) 0) "")
     ((multibyte-string-p s)
      (if (egfx--has-non-utf8-char-p s)
          (egfx--sanitize-utf8-str s)
        s))
     ((string-match-p egfx--unibyte-hi-re s)
      (egfx--decode-unibyte-utf8 s))
     (t s))))

(defun egfx--parse-color-rgba (color &optional alpha-default)
  "Parse COLOR (hex string or Emacs color name) to `(R G B A)' floats in 0..1."
  (let ((a (float (or alpha-default 1.0))))
    (cond
     ((stringp color)
      (let* ((key (if (= a 1.0) color (cons color a)))
             (cached (or (gethash key egfx--color-cache)
                         (when-let* ((prev (gethash key egfx--color-cache-prev)))
                           (puthash key prev egfx--color-cache)))))
        (or cached
            (let ((res
                   (cond
                    ((string-match
                      "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)?\\'"
                      color)
                     (list (/ (string-to-number (match-string 1 color) 16) 255.0)
                           (/ (string-to-number (match-string 2 color) 16) 255.0)
                           (/ (string-to-number (match-string 3 color) 16) 255.0)
                           (if (match-string 4 color)
                               (/ (string-to-number (match-string 4 color) 16) 255.0)
                             a)))
                    ((string-match
                      "\\`#\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\'"
                      color)
                     (list (/ (string-to-number (match-string 1 color) 16) 15.0)
                           (/ (string-to-number (match-string 2 color) 16) 15.0)
                           (/ (string-to-number (match-string 3 color) 16) 15.0)
                           a))
                    ((fboundp 'color-name-to-rgb)
                     (if-let* ((rgb (ignore-errors (color-name-to-rgb color))))
                         (list (float (nth 0 rgb)) (float (nth 1 rgb))
                               (float (nth 2 rgb)) a)
                       (list 0.0 0.0 0.0 a)))
                    (t (list 0.0 0.0 0.0 a)))))
              (when (>= (hash-table-count egfx--color-cache) 1024)
                (setq egfx--color-cache-prev egfx--color-cache
                      egfx--color-cache (make-hash-table :test 'equal :size 128)))
              (puthash key res egfx--color-cache)))))
     ((and (listp color) (= (length color) 4) (cl-every #'numberp color))
      (mapcar #'float color))
     ((null color)
      '(0.0 0.0 0.0 0.0))
     (t
      (list 0.0 0.0 0.0 a)))))

(defun egfx--format-code (format)
  "Map pixel FORMAT symbol to internal C integer."
  (pcase format
    ('rgba8 1)
    ('bgra8 2)
    ('rgb24 3)
    ('gray8 4)
    (_ (user-error "Unsupported egfx pixel format: %S" format))))

(defun egfx--pointer-mode-code (mode)
  "Map pointer policy MODE to internal C integer."
  (pcase mode
    ('pass-through 0)
    ('hover 1)
    ('capture 2)
    ('lock 3)
    (_ (user-error "Unsupported egfx pointer mode: %S" mode))))

(defun egfx--keyboard-mode-code (mode)
  "Map keyboard policy MODE to internal C integer."
  (pcase mode
    ('emacs 0)
    ('raw 1)
    ('ime 2)
    (_ (user-error "Unsupported egfx keyboard mode: %S" mode))))

(defun egfx--resolve-input-modes (pointer keyboard)
  "Validate and return `(POINTER KEYBOARD)' with defaults applied."
  (let ((pm (or pointer 'pass-through))
        (km (or keyboard 'emacs)))
    (egfx--pointer-mode-code pm)
    (egfx--keyboard-mode-code km)
    (list pm km)))

(defun egfx--pacing-code (pacing)
  "Map internal PACING symbol to C integer."
  (pcase pacing
    ('on-demand 0)
    ('vsync 1)
    ('manual 2)
    (_ (user-error "Unsupported egfx pacing mode: %S" pacing))))

(defun egfx--fit-mode-code (fit)
  "Map pixel blitter FIT policy symbol to C integer."
  (pcase fit
    ('fill 0)
    ('contain 1)
    ('integer 2)
    (_ (user-error "Unsupported egfx fit mode: %S" fit))))

(defun egfx--filter-mode-code (filter)
  "Map pixel blitter FILTER sampling symbol to C integer."
  (pcase filter
    ('linear 0)
    ('nearest 1)
    (_ (user-error "Unsupported egfx pixel filter: %S" filter))))

(defun egfx-available-p (&optional backend frame)
  "Return non-nil when BACKEND is available on FRAME.
When BACKEND is nil or `auto', return non-nil if any graphical or fallback
backend is usable.  Recognized values: `gpu' (or `native-gpu'),
`native-container', `metal', `d3d11', `vulkan', `emacs-canvas', `image',
`kitty', `halfblock', `ascii', `remote', and `mock'."
  (let ((f (or frame (selected-frame))))
    (pcase backend
      ((or 'nil 'auto) t)
      ((or 'gpu 'native-gpu) (egfx--native-gpu-ready-p f))
      ('native-container (egfx--native-container-ready-p f))
      ((or 'metal 'd3d11 'vulkan)
       (and (egfx--native-gpu-ready-p f)
            (fboundp 'egfx--native-platform-info)
            (eq (plist-get (egfx--native-platform-info) :gpu-api) backend)))
      ('emacs-canvas (egfx--emacs-canvas-ready-p f))
      ('image (egfx--image-ready-p f))
      ('kitty (egfx--kitty-ready-p f))
      ((or 'halfblock 'ascii 'remote 'mock) t)
      (_ nil))))

(defun egfx-capabilities (&optional frame)
  "Return a detached capability plist describing `egfx' on FRAME."
  (let* ((f (or frame (selected-frame)))
         (mod-loaded (and (egfx--load-module) t))
         (pinfo (and mod-loaded (fboundp 'egfx--native-platform-info)
                     (egfx--native-platform-info)))
         (gpu-ok (egfx--native-gpu-ready-p f))
         (container-ok (egfx--native-container-ready-p f))
         (canvas-ok (egfx--emacs-canvas-ready-p f))
         (img-ok (egfx--image-ready-p f))
         (kitty-ok (egfx--kitty-ready-p f))
         (backends (delq nil
                         (list (and gpu-ok 'native-gpu)
                               (and container-ok 'native-container)
                               (and canvas-ok 'emacs-canvas)
                               (and img-ok 'image)
                               (and kitty-ok 'kitty)
                               'halfblock
                               'ascii
                               'remote
                               'mock)))
         (scale (or (ignore-errors (frame-scale-factor f)) 1.0))
         (renderers (and mod-loaded (fboundp 'egfx--native-providers)
                         (egfx--native-providers))))
    (list :platform (or (plist-get pinfo :platform) system-type)
          :display (or (plist-get pinfo :display)
                       (if (display-graphic-p f) (window-system f) 'tty))
          :gpu (and gpu-ok t)
          :gpu-api (and gpu-ok (plist-get pinfo :gpu-api))
          :native-container (and container-ok t)
          :native-module-loaded mod-loaded
          :native-module-path (and (stringp egfx--loaded-module-file)
                                   egfx--loaded-module-file)
          :native-module-error (and (not mod-loaded) egfx--module-last-error)
          :pipe-events (and mod-loaded
                            (fboundp 'make-pipe-process)
                            (fboundp 'egfx--native-set-event-channel)
                            t)
          :backends backends
          :transparent (and gpu-ok (plist-get pinfo :transparent) t)
          :subsurface (and mod-loaded (plist-get pinfo :subsurface) t)
          :region-mask (and gpu-ok (plist-get pinfo :region-mask) t)
          :gestures (and gpu-ok (plist-get pinfo :gestures) t)
          :capture-keys (and gpu-ok (plist-get pinfo :capture-keys) t)
          :pointer-lock (and gpu-ok (plist-get pinfo :pointer-lock) t)
          :gamepad (and mod-loaded (plist-get pinfo :gamepad) t)
          :emacs-canvas canvas-ok
          :scale-factor (float scale)
          :native-renderers renderers)))

(defconst egfx--gamepad-button-names
  '((0 . south) (1 . east) (2 . west) (3 . north)
    (4 . l1) (5 . r1) (6 . l2) (7 . r2)
    (8 . select) (9 . start) (10 . l3) (11 . r3)
    (12 . dpad-up) (13 . dpad-down) (14 . dpad-left) (15 . dpad-right)
    (16 . home))
  "Canonical cross-platform gamepad button codes to symbols.")

(defconst egfx--gamepad-axis-names
  '((0 . left-x) (1 . left-y) (2 . right-x) (3 . right-y)
    (4 . l2) (5 . r2))
  "Canonical cross-platform gamepad axis codes to symbols.")

(defun egfx--decode-gamepad-button (code)
  "Decode canonical gamepad button CODE to a symbol, or nil."
  (cdr (assq code egfx--gamepad-button-names)))

(defun egfx--decode-gamepad-axis (code)
  "Decode canonical gamepad axis CODE to a symbol, or nil."
  (cdr (assq code egfx--gamepad-axis-names)))

(defun egfx-gamepads ()
  "Return a list of currently connected native gamepads.
Each element is a plist `(:id N :name STR :buttons SYMS :axes PLIST)' where
`:buttons' lists pressed canonical symbols (`south', `east', `dpad-up', ...)
and `:axes' maps `:left-x', `:left-y', `:right-x', `:right-y', `:l2', `:r2'."
  (when (and (egfx--load-module) (fboundp 'egfx--native-gamepads))
    (mapcar
     (lambda (raw)
       (let* ((mask (or (plist-get raw :buttons) 0))
              (pressed nil)
              (axes (plist-get raw :axes)))
         (dolist (pair egfx--gamepad-button-names)
           (when (/= (logand mask (ash 1 (car pair))) 0)
             (push (cdr pair) pressed)))
         (list :id (plist-get raw :id)
               :name (plist-get raw :name)
               :buttons (nreverse pressed)
               :axes (list :left-x  (or (nth 0 axes) 0.0)
                           :left-y  (or (nth 1 axes) 0.0)
                           :right-x (or (nth 2 axes) 0.0)
                           :right-y (or (nth 3 axes) 0.0)
                           :l2      (or (nth 4 axes) 0.0)
                           :r2      (or (nth 5 axes) 0.0)))))
     (egfx--native-gamepads))))

(defun egfx-register-native-module (init-fn)
  "Register a sibling native rendering module with `egfx' via INIT-FN.
Loads the internal `egfx-core' module if needed and invokes INIT-FN with
`egfx''s opaque native registration handle.  Return non-nil on success."
  (unless (functionp init-fn)
    (user-error "Expected a registration function: %S" init-fn))
  (when (and (egfx--load-module) (fboundp 'egfx--native-abi-handle))
    (when-let* ((handle (egfx--native-abi-handle)))
      (and (funcall init-fn handle) t))))

(defun egfx--linux-toolkit-hint (&optional features)
  "Return a Linux GTK3 toolkit diagnostic hint string when incompatible, or nil.
Optional FEATURES overrides `system-configuration-features' for testing."
  (when (memq system-type '(gnu/linux berkeley-unix))
    (let ((feat (or features
                    (and (boundp 'system-configuration-features)
                         (stringp system-configuration-features)
                         system-configuration-features)
                    "")))
      (cond
       ((string-match-p "\\<LUCID\\>" feat)
        "Emacs built with Lucid toolkit; native-container requires GTK3 (--with-x-toolkit=gtk3, without --with-x-toolkit=lucid)")
       ((string-match-p "\\<MOTIF\\>" feat)
        "Emacs built with Motif toolkit; native-container requires GTK3 (--with-x-toolkit=gtk3)")
       ((and (not (string-empty-p feat))
             (not (string-match-p "\\<\\(GTK3\\|PGTK\\)\\>" feat)))
        "Emacs built without GTK3 toolkit; native-container requires GTK3 (--with-x-toolkit=gtk3)")
       (t nil)))))

(defun egfx-doctor ()
  "Display an interactive diagnostic report for `egfx' capabilities."
  (interactive)
  (let* ((caps (egfx-capabilities))
         (toolkit-hint (and (not (plist-get caps :native-container))
                            (egfx--linux-toolkit-hint)))
         (emacs-has-canvas (and (image-type-available-p 'canvas)
                                (fboundp 'canvas-refresh)))
         (lines
          (list
           "egfx Capability Doctor"
           "======================"
           (format "Emacs version:      %s" emacs-version)
           (format "Platform / Display: %s / %s"
                   (plist-get caps :platform) (plist-get caps :display))
           (format "Hardware GPU:       %s%s"
                   (if (plist-get caps :gpu) "ready" "fallback only")
                   (if-let* ((api (plist-get caps :gpu-api)))
                       (format " (%s)" api)
                     ""))
           (format "Native module:      %s"
                   (cond
                    ((plist-get caps :native-module-path)
                     (plist-get caps :native-module-path))
                    ((plist-get caps :native-module-loaded)
                     "loaded (preloaded)")
                    ((plist-get caps :native-module-error)
                     (format "unavailable (%s)" (plist-get caps :native-module-error)))
                    (t "unavailable")))
           (format "Native container:   %s%s"
                   (if (plist-get caps :native-container) "ready" "unavailable")
                   (if toolkit-hint (format " (%s)" toolkit-hint) ""))
           (format "Event delivery:     %s"
                   (if (plist-get caps :pipe-events) "<1ms OS pipe" "timer fallback"))
           (format "Available backends: %S" (plist-get caps :backends))
           (format "Emacs 32 canvas:    %s"
                   (cond
                    ((plist-get caps :emacs-canvas) "yes")
                    (emacs-has-canvas
                     "no (Emacs supports canvas, but loaded egfx-core lacks canvas-blit; optional pixel-blit only, not required by egfx-browser; rebuild locally with make -C packages/egfx/native to enable)")
                    (t "no (optional pixel-blit only)")))
           (format "Transparent / Mask: %s / %s"
                   (if (plist-get caps :transparent) "yes" "no")
                   (if (plist-get caps :region-mask) "yes" "no"))
           (format "Gestures / Keys:    %s / %s"
                   (if (plist-get caps :gestures) "yes" "no")
                   (if (plist-get caps :capture-keys) "yes" "no"))
           (format "Lock / Gamepad:     %s / %s (%d connected)"
                   (if (plist-get caps :pointer-lock) "yes" "no")
                   (if (plist-get caps :gamepad) "yes" "no")
                   (length (egfx-gamepads)))
           (format "Scale factor:       %gx" (plist-get caps :scale-factor))
           (format "Live canvases:      %d" (length egfx--canvases)))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (display-buffer (current-buffer)))))
    caps))

(provide 'egfx-core)
;;; egfx-core.el ends here
