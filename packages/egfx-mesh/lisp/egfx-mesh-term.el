;;; egfx-mesh-term.el --- 120 FPS EGFX GPU & OS-IME persistent Mesh terminal -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Native 120 FPS GPU persistent terminal frontend (`egfx-term') backed by
;; `egfx-meshd' local and remote PTYs:
;;   - Direct C background socket streaming (`pty.frame_b64', 0% Elisp polling)
;;   - Native OS IME (`NSTextInputClient' on macOS: cursor-anchored candidate
;;     popup & live inline underlined Pinyin preedit) + full Unicode fallback
;;   - 120 Hz sub-pixel smooth trackpad scrollback (10,000 styled lines)
;;   - Direct mouse drag selection (`Cmd+C' / `M-w' -> `kill-ring' & clipboard)
;;   - `Cmd+Click' on URLs (`egfx-browser') and `file:line' (`/mesh:host:path')
;;   - `C-c C-s' one-key read-only history snapshot for Emacs `isearch' / regex
;;   - Live `default-directory' sync to `/mesh:<node>:<cwd>/' so `C-x C-f' and
;;     `M-x dired' open in the terminal's current remote working directory.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'face-remap)
(require 'subr-x)
(require 'egfx)
(require 'egfx-mesh-client)

(declare-function egfx-mesh "egfx-mesh-hub" ())
(declare-function egfx-mesh-find-file "egfx-mesh-fs" (node path &optional line col))
(declare-function egfx-mesh-dired "egfx-mesh-fs" (&optional node dir))
(declare-function egfx-mesh-remote-path "egfx-mesh-fs" (node path))
(declare-function egaf-buffer-app "egaf" (&optional buffer))
(declare-function egaf-live-p "egaf" (app))
(declare-function egaf-refresh "egaf" (app))

(defvar server-name)
(defvar server-process)

(defcustom egfx-mesh-predictive-echo t
  "Compatibility option for text-fallback mode on non-GPU TTY sessions."
  :type 'boolean
  :group 'egfx-mesh)

(defcustom egfx-mesh-term-poll-interval 0.05
  "Fallback refresh interval in seconds used only in non-GPU TTY/batch mode."
  :type 'number
  :group 'egfx-mesh)

(defvar-local egfx-mesh-term--node "local")
(defvar-local egfx-mesh-term--pty-id nil)
(defvar-local egfx-mesh-term--label "shell")
(defvar-local egfx-mesh-term--cwd "~")
(defvar-local egfx-mesh-term--title "")
(defvar-local egfx-mesh-term--is-agent nil)
(defvar-local egfx-mesh-term--alive t)
(defvar-local egfx-mesh-term--canvas nil)
(defvar-local egfx-mesh-term--gpu-p nil)
(defvar-local egfx-mesh-term--oauth-url nil)
(defvar-local egfx-mesh-term--attention nil)
(defvar-local egfx-mesh-term--face-cookie nil)
(defvar-local egfx-mesh-term--connected-key nil)

;; Fallback text-mode state (used strictly in `-nw' TTY or `--batch' mock ERT)
(defvar-local egfx-mesh-term--gen 0)
(defvar-local egfx-mesh-term--sb-seq 0)
(defvar-local egfx-mesh-term--sb-count 0)
(defvar-local egfx-mesh-term--alt-screen nil)
(defvar-local egfx-mesh-term--grid-marker nil)
(defvar-local egfx-mesh-term--scroll-locked nil)
(defvar-local egfx-mesh-term--rows 28)
(defvar-local egfx-mesh-term--cols 100)
(defvar-local egfx-mesh-term--grid-lines nil)
(defvar-local egfx-mesh-term--cursor-row 0)
(defvar-local egfx-mesh-term--cursor-col 0)
(defvar-local egfx-mesh-term--copy-active nil)
(defvar-local egfx-mesh-term--poll-in-flight nil)

(defvar egfx-mesh-term--global-timer nil
  "Fallback timer active only when non-GPU TTY/mock terminal buffers exist.")

(defvar egfx-mesh-term--last-active-buffer nil
  "Most recently focused `egfx-mesh-term-mode' buffer for `C-c @' context send.")

;; ---------------------------------------------------------------------------
;; Theme & Font Synchronization with Active Emacs Frame
;; ---------------------------------------------------------------------------

(defun egfx-mesh-term--color-hex (raw fallback)
  "Normalize Emacs color RAW into `#RRGGBB', or FALLBACK."
  (if (and (stringp raw)
           (not (member raw '("unspecified" "unspecified-bg" "unspecified-fg"))))
      (cond
       ((string-match "\\`#[0-9a-fA-F]\\{6\\}\\'" raw)
        (upcase raw))
       (t
        (or (when-let* ((rgb (ignore-errors (color-name-to-rgb raw))))
              (when (cl-every #'numberp rgb)
                (apply #'format "#%02X%02X%02X"
                       (mapcar (lambda (c)
                                 (max 0 (min 255 (round (* (if (> c 1.0) (/ c 65535.0) c) 255.0)))))
                               rgb))))
            fallback)))
    fallback))

(defun egfx-mesh-term--gpu-available-p ()
  "Return non-nil when the native 120 FPS `egfx-term' GPU provider is ready."
  (and (not noninteractive)
       (display-graphic-p)
       (not (eq (bound-and-true-p egfx-default-backend) 'mock))
       (let ((caps (ignore-errors (egfx-capabilities))))
         (and (plist-get caps :gpu)
              (memq 'egfx-term (plist-get caps :native-renderers))))))

(defun egfx-mesh-term--emacs-cursor-style ()
  "Map user's default Emacs `cursor-type' to `egfx-term' style string."
  (let* ((ct (default-value 'cursor-type))
         (kind (if (consp ct) (car ct) ct)))
    (pcase kind
      ('bar  "bar")
      ('hbar "hbar")
      (_     "box"))))

(defun egfx-mesh-term--font-rescale (family)
  "Return scale multiplier for FAMILY from `face-font-rescale-alist', or nil."
  (when (and (stringp family) (not (string-empty-p family))
             (boundp 'face-font-rescale-alist)
             (listp face-font-rescale-alist))
    (cl-loop for (pat . val) in face-font-rescale-alist
             when (and (numberp val) (> val 0.25) (<= val 4.0)
                       (cond
                        ((stringp pat) (string-match-p pat family))
                        ((fontp pat)
                         (let ((pf (font-get pat :family)))
                           (and pf (string-equal-ignore-case (format "%s" pf) family))))
                        (t nil)))
             return (float val))))

(defun egfx-mesh-term--format-font-entry (family)
  "Format FAMILY with optional `@scale' suffix from `face-font-rescale-alist'."
  (let ((sc (egfx-mesh-term--font-rescale family)))
    (if (and sc (> (abs (- sc 1.0)) 0.005))
        (format "%s@%.3f" family sc)
      family)))

(defun egfx-mesh-term--probe-font-family (sample)
  "Return Emacs fontset family for SAMPLE string on current frame, or nil."
  (when (fboundp 'font-at)
    (let* ((fn (ignore-errors (font-at 0 nil sample)))
           (cf (and fn (font-get fn :family)))
           (s (and cf (format "%s" cf))))
      (when (and (stringp s) (not (string-empty-p s))
                 (not (member s '("unspecified" ""))))
        (substring-no-properties s)))))

(defun egfx-mesh-term--font-stack (&optional frame)
  "Build `Primary, CJK@s1, Symbol@s2, Emoji@s3' font stack string for FRAME.
Forwards Emacs fontset fallbacks and `face-font-rescale-alist' to `egfx-term'."
  (let* ((f (or frame (selected-frame)))
         (fam-base (let ((fm (face-attribute 'default :family f t)))
                     (if (and (stringp fm) (not (member fm '("unspecified" ""))))
                         fm
                       "Menlo")))
         (seen (list fam-base))
         (entries (list (egfx-mesh-term--format-font-entry fam-base))))
    (when (display-graphic-p f)
      (dolist (samples '(("中") ("✦" "●" "❯" "★") ("🚀")))
        (let ((picked nil))
          (dolist (sample samples)
            (unless picked
              (let ((cand (egfx-mesh-term--probe-font-family sample)))
                (when (and cand (not (member cand seen)))
                  (setq picked cand)))))
          (when picked
            (push picked seen)
            (push (egfx-mesh-term--format-font-entry picked) entries)))))
    (mapconcat #'identity (nreverse entries) ",")))

(defun egfx-mesh-term--sync-theme (&optional buf)
  "Synchronize terminal GPU palette and buffer background to active Emacs theme.
Returns resolved background `#RRGGBB' hex string."
  (let ((b (or buf (current-buffer)))
        (resolved-bg nil))
    (when (buffer-live-p b)
      (with-current-buffer b
        (let* ((f (selected-frame))
               (dark-p (not (eq (frame-parameter f 'background-mode) 'light)))
               (bg (egfx-mesh-term--color-hex
                    (or (face-attribute 'default :background f t)
                        (frame-parameter f 'background-color))
                    (if dark-p "#1D2026" "#FFFFFF")))
               (fg (egfx-mesh-term--color-hex
                    (or (face-attribute 'default :foreground f t)
                        (frame-parameter f 'foreground-color))
                    (if dark-p "#E6EDF3" "#1F2328")))
               (ac (egfx-mesh-term--color-hex
                    (or (and (facep 'cursor) (face-attribute 'cursor :background f t))
                        (and (facep 'link) (face-attribute 'link :foreground f t)))
                    (if dark-p "#5B8AF5" "#0969DA")))
               (fam (egfx-mesh-term--font-stack f))
               (cstyle (egfx-mesh-term--emacs-cursor-style))
               (ht (face-attribute 'default :height f t))
               (px (cond
                    ((and (integerp ht) (> ht 40)) (max 11.0 (min 28.0 (/ (float ht) 10.0))))
                    (t 13.5))))
          (setq resolved-bg bg)
          (when egfx-mesh-term--face-cookie
            (ignore-errors (face-remap-remove-relative egfx-mesh-term--face-cookie)))
          ;; Mask placeholder foreground to bg in GPU mode so fast resizes or
          ;; switches never flash stray characters (`aw-leading-char-face' sets
          ;; its own explicit bg/fg so `ace-window' shines through cleanly).
          (setq egfx-mesh-term--face-cookie
                (if egfx-mesh-term--gpu-p
                    (face-remap-add-relative 'default :background bg :foreground bg)
                  (face-remap-add-relative 'default :background bg :foreground fg)))
          (when (and egfx-mesh-term--canvas (egfx-live-p egfx-mesh-term--canvas))
            (egfx-configure egfx-mesh-term--canvas :background bg)
            (ignore-errors
              (egfx-native-call egfx-mesh-term--canvas 'configure
                                fam (float px) bg fg ac (if dark-p t nil) cstyle))))))
    resolved-bg))

(defun egfx-mesh-term--on-emacs-theme-change (&rest _)
  "Live-recolor all open 120 FPS Mesh terminals when Emacs switches themes."
  (run-at-time
   0 nil
   (lambda ()
     (dolist (b (buffer-list))
       (when (buffer-live-p b)
         (with-current-buffer b
           (when (derived-mode-p 'egfx-mesh-term-mode)
             (egfx-mesh-term--sync-theme b))))))))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'egfx-mesh-term--on-emacs-theme-change))
(when (boundp 'disable-theme-functions)
  (add-hook 'disable-theme-functions #'egfx-mesh-term--on-emacs-theme-change))

;; ---------------------------------------------------------------------------
;; Live Working Directory, Header Bar & Native Event Handling
;; ---------------------------------------------------------------------------

(defun egfx-mesh-term--sync-default-directory ()
  "Keep buffer `default-directory' aligned with the PTY's live `cwd'.
Pressing `C-x C-f' or `M-x dired' inside a remote terminal automatically
opens in `/mesh:<node>:<cwd>/'."
  (let ((nd (or egfx-mesh-term--node "local"))
        (cwd (if (and (stringp egfx-mesh-term--cwd)
                      (not (string-empty-p egfx-mesh-term--cwd)))
                 egfx-mesh-term--cwd
               "~")))
    (setq default-directory
          (file-name-as-directory
           (if (equal nd "local")
               (expand-file-name cwd)
             (if (fboundp 'egfx-mesh-remote-path)
                 (egfx-mesh-remote-path nd cwd)
               (format "/mesh:%s:%s" nd cwd)))))))

(defun egfx-mesh-term--header-btn (label cmd face help)
  "Build clickable `header-line' button LABEL with FACE invoking CMD."
  (let ((km (make-sparse-keymap)))
    (define-key km [header-line down-mouse-1] #'ignore)
    (define-key km [header-line mouse-1] cmd)
    (propertize label
                'face face
                'mouse-face 'highlight
                'help-echo help
                'local-map km)))

(defun egfx-mesh-term--short-dir (path)
  "Abbreviate `/Users/<user>' and `/home/<user>' in PATH to `~'."
  (let ((s (or path "~")))
    (cond
     ((string-match "\\`/\\(?:Users\\|home\\)/[^/]+\\(/.*\\)\\'" s)
      (concat "~" (match-string 1 s)))
     ((string-match-p "\\`/\\(?:Users\\|home\\)/[^/]+/?\\'" s)
      "~")
     ((equal s "/root") "~")
     ((string-prefix-p "/root/" s) (concat "~/" (substring s 6)))
     (t s))))

(defun egfx-mesh-term--refresh-header ()
  "Update clean minimal `header-line' for `egfx-mesh-term-mode'."
  (let* ((nd (if (equal egfx-mesh-term--node "local") "This Mac" egfx-mesh-term--node))
         (st-pill
          (if (not egfx-mesh-term--alive)
              (propertize "  Exited " 'face 'error)
            ""))
         (sep (propertize " · " 'face 'shadow))
         (dired-btn
          (egfx-mesh-term--header-btn
           "Dired"
           #'egfx-mesh-term-open-dired
           'shadow
           "Open current terminal directory in native Emacs Dired (C-c C-d)"))
         (search-btn
          (egfx-mesh-term--header-btn
           "History"
           #'egfx-mesh-term-search-history
           'shadow
           "Search 10,000-line terminal history in Emacs (Cmd+F / C-c C-s)"))
         (oauth-btn
          (when (and (stringp egfx-mesh-term--oauth-url)
                     (not (string-empty-p egfx-mesh-term--oauth-url)))
            (concat
             sep
             (egfx-mesh-term--header-btn
              "Open Login"
              #'egfx-mesh-term-open-oauth
              'font-lock-constant-face
              "Open detected login URL in 120 FPS in-Emacs browser (C-c C-o)")))))
    (setq header-line-format
          (concat
           (propertize (format "  %s · %s  " nd egfx-mesh-term--label) 'face 'bold)
           (propertize (egfx-mesh-term--short-dir egfx-mesh-term--cwd) 'face 'shadow)
           st-pill
           "    "
           dired-btn
           sep
           search-btn
           (or oauth-btn "")))))

(defun egfx-mesh-term--activate-token (tok node cwd)
  "Open URL or `file:line[:col]' token TOK belonging to NODE and CWD."
  (let ((clean (string-trim (or tok "") "[ \t\n\"'(<\\[]+" "[ \t\n\"').,;>\\]]+")))
    (cond
     ((string-empty-p clean) nil)
     ((string-match-p "\\`https?://" clean)
      (funcall egfx-mesh-open-url-function clean node))
     ((string-match "\\`\\([^:\n\t ]+\\):\\([0-9]+\\)\\(?::\\([0-9]+\\)\\)?\\'" clean)
      (let* ((raw-f (match-string 1 clean))
             (ln (string-to-number (match-string 2 clean)))
             (col (and (match-string 3 clean) (string-to-number (match-string 3 clean))))
             (full-p (if (or (string-prefix-p "/" raw-f) (string-prefix-p "~/" raw-f))
                         raw-f
                       (concat (file-name-as-directory (or cwd "~")) raw-f))))
        (egfx-mesh-find-file node full-p ln col)))
     ((or (string-prefix-p "/" clean)
          (string-prefix-p "~/" clean)
          (string-prefix-p "./" clean)
          (string-match-p "/" clean))
      (let ((full-p (if (or (string-prefix-p "/" clean) (string-prefix-p "~/" clean))
                        clean
                      (concat (file-name-as-directory (or cwd "~")) clean))))
        (egfx-mesh-find-file node full-p))))))

(defun egfx-mesh-term--on-native-event (buf ev)
  "Handle semantic events emitted by `egfx-term' for terminal BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (pcase (plist-get ev :type)
        ('term-selection
         (let ((txt (plist-get ev :text)))
           (when (and (stringp txt) (not (string-empty-p txt)))
             (kill-new txt))))
        ('term-copy
         (let ((txt (plist-get ev :text)))
           (when (and (stringp txt) (not (string-empty-p txt)))
             (kill-new txt)
             (message "Copied %d chars from terminal" (length txt)))))
        ('term-open-link
         (let ((txt (plist-get ev :text))
               (nd egfx-mesh-term--node)
               (cwd egfx-mesh-term--cwd))
           (run-at-time 0 nil (lambda () (egfx-mesh-term--activate-token txt nd cwd)))))
        ('term-meta
         (let* ((raw-cwd (plist-get ev :cwd))
                (tit (plist-get ev :title))
                (al (plist-get ev :alive))
                (title-cwd
                 (and (or (null raw-cwd) (string-empty-p raw-cwd))
                      (stringp tit)
                      (string-match "\\`[^@:\n ]+@[^:\n ]+:\\([~/].*\\)\\'"
                                    (string-trim tit))
                      (match-string 1 (string-trim tit))))
                (eff-cwd (if (and (stringp raw-cwd) (not (string-empty-p raw-cwd)))
                             raw-cwd
                           title-cwd)))
           (when (and (stringp eff-cwd)
                      (not (string-empty-p eff-cwd))
                      (not (equal eff-cwd egfx-mesh-term--cwd)))
             (setq egfx-mesh-term--cwd eff-cwd)
             (egfx-mesh-term--sync-default-directory)
             (dolist (sb-name '("*egaf-mesh-sidebar*" "*egaf-mesh*"))
               (when-let* ((sb (get-buffer sb-name))
                           ((get-buffer-window sb t))
                           ((fboundp 'egaf-buffer-app))
                           (sapp (egaf-buffer-app sb)))
                 (when (and (fboundp 'egaf-live-p) (egaf-live-p sapp)
                            (fboundp 'egaf-refresh))
                   (ignore-errors (egaf-refresh sapp))))))
           (when (stringp tit)
             (setq egfx-mesh-term--title tit))
           (setq egfx-mesh-term--alive (not (null al)))
           (egfx-mesh-term--refresh-header)))
        ('term-auth-error
         ;; Broker restarted with a new auth token: refresh and re-authenticate
         ;; the live GPU terminal cleanly without spinning.
         (when (and egfx-mesh-term--canvas (egfx-live-p egfx-mesh-term--canvas))
           (let* ((info (ignore-errors (egfx-mesh--read-broker-info)))
                  (addr (alist-get 'address info))
                  (tok (alist-get 'token info))
                  (nd (or egfx-mesh-term--node "local"))
                  (pid egfx-mesh-term--pty-id)
                  (conn-key (list addr tok nd pid)))
             (when (and addr tok pid
                        (not (equal egfx-mesh-term--connected-key conn-key)))
               (ignore-errors
                 (egfx-native-call egfx-mesh-term--canvas
                                   'connect addr tok nd pid))
               (setq egfx-mesh-term--connected-key conn-key)))))))))

;; ---------------------------------------------------------------------------
;; Non-GPU Fallback Polling (Strictly for `-nw' TTY and `--batch' ERT)
;; ---------------------------------------------------------------------------

(defun egfx-mesh-term--apply-fallback-screen (resp)
  "Render `pty.screen' RESP into buffer when running in TTY or batch mock mode."
  (when-let* ((sc (alist-get 'screen resp)))
    (let* ((new-gen (or (alist-get 'gen sc) egfx-mesh-term--gen))
           (new-sb-seq (or (alist-get 'scrollback_seq sc) egfx-mesh-term--sb-seq))
           (alt-p (not (null (alist-get 'alt_screen sc))))
           (rows (max 1 (or (alist-get 'rows sc) egfx-mesh-term--rows)))
           (cols (max 8 (or (alist-get 'cols sc) egfx-mesh-term--cols)))
           (full (eq (alist-get 'full sc) t))
           (dirty (append (alist-get 'dirty_rows sc) nil))
           (sb-full (when full (append (alist-get 'scrollback sc) nil)))
           (sb-delta (unless full (append (alist-get 'scrollback_delta sc) nil)))
           (cur (alist-get 'cursor sc))
           (crow (or (alist-get 'row cur) 0))
           (ccol (or (alist-get 'col cur) 0))
           (cwd (alist-get 'cwd sc)))
      (setq egfx-mesh-term--alive (not (null (alist-get 'alive resp)))
            egfx-mesh-term--oauth-url (alist-get 'oauth_url resp)
            egfx-mesh-term--attention (alist-get 'attention resp))
      (when (and (stringp cwd) (not (string-empty-p cwd)))
        (setq egfx-mesh-term--cwd cwd)
        (egfx-mesh-term--sync-default-directory))
      (when (or full (> new-gen egfx-mesh-term--gen) (> new-sb-seq egfx-mesh-term--sb-seq))
        (setq egfx-mesh-term--gen new-gen
              egfx-mesh-term--sb-seq new-sb-seq
              egfx-mesh-term--alt-screen alt-p
              egfx-mesh-term--rows rows
              egfx-mesh-term--cols cols
              egfx-mesh-term--cursor-row crow
              egfx-mesh-term--cursor-col ccol)
        (when (or full (/= (length egfx-mesh-term--grid-lines) rows))
          (let ((vec (make-vector rows "")))
            (unless full
              (dotimes (i (min rows (length egfx-mesh-term--grid-lines)))
                (aset vec i (aref egfx-mesh-term--grid-lines i))))
            (setq egfx-mesh-term--grid-lines vec)))
        (dolist (dr dirty)
          (let ((r (alist-get 'r dr)))
            (when (and (integerp r) (>= r 0) (< r rows))
              (aset egfx-mesh-term--grid-lines r (or (alist-get 't dr) "")))))
        (let ((inhibit-read-only t))
          (unless (markerp egfx-mesh-term--grid-marker)
            (setq egfx-mesh-term--grid-marker (make-marker))
            (set-marker-insertion-type egfx-mesh-term--grid-marker nil))
          (cond
           ((or full alt-p (null (marker-position egfx-mesh-term--grid-marker)))
            (erase-buffer)
            (setq egfx-mesh-term--sb-count 0)
            (when (and (not alt-p) sb-full)
              (insert (concat (mapconcat #'identity sb-full "\n") "\n"))
              (setq egfx-mesh-term--sb-count (length sb-full)))
            (set-marker egfx-mesh-term--grid-marker (point)))
           (sb-delta
            (goto-char (marker-position egfx-mesh-term--grid-marker))
            (insert (concat (mapconcat #'identity sb-delta "\n") "\n"))
            (set-marker egfx-mesh-term--grid-marker (point))
            (setq egfx-mesh-term--sb-count (+ egfx-mesh-term--sb-count (length sb-delta)))))
          (let ((gstart (marker-position egfx-mesh-term--grid-marker)))
            (delete-region gstart (point-max))
            (goto-char gstart)
            (insert (mapconcat #'identity (append egfx-mesh-term--grid-lines nil) "\n"))
            (unless egfx-mesh-term--scroll-locked
              (goto-char gstart)
              (forward-line crow)
              (goto-char (min (line-end-position) (+ (line-beginning-position) ccol))))))
        (egfx-mesh-term--refresh-header)))))

(defun egfx-mesh-term--apply-screen (resp)
  "Alias for `egfx-mesh-term--apply-fallback-screen'."
  (egfx-mesh-term--apply-fallback-screen resp))

(defun egfx-mesh-term--poll-fallback-buffer (buf)
  "Poll `pty.screen' only for non-GPU TTY/mock terminal BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (and (derived-mode-p 'egfx-mesh-term-mode)
                 (not egfx-mesh-term--gpu-p)
                 egfx-mesh-term--pty-id
                 egfx-mesh-term--alive
                 (not egfx-mesh-term--poll-in-flight)
                 (egfx-mesh-connected-p))
        (setq egfx-mesh-term--poll-in-flight t)
        (egfx-mesh-rpc-async
         "pty.screen"
         `(("node" . ,egfx-mesh-term--node)
           ("pty_id" . ,egfx-mesh-term--pty-id)
           ("since_gen" . ,egfx-mesh-term--gen)
           ("since_scrollback_seq" . ,egfx-mesh-term--sb-seq)
           ("scrollback_lines" . ,(if (= egfx-mesh-term--gen 0) 1500 0)))
         (lambda (res)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (setq egfx-mesh-term--poll-in-flight nil)
               (egfx-mesh-term--apply-fallback-screen res))))
         (lambda (_err)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (setq egfx-mesh-term--poll-in-flight nil)))))))))

(defun egfx-mesh-term--fallback-tick ()
  "Tick fallback poller for non-GPU TTY/mock terminal buffers."
  (let ((any-fallback nil))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and (derived-mode-p 'egfx-mesh-term-mode)
                     (not egfx-mesh-term--gpu-p))
            (setq any-fallback t)
            (when (get-buffer-window buf t)
              (egfx-mesh-term--poll-fallback-buffer buf))))))
    (when (and (not any-fallback) (timerp egfx-mesh-term--global-timer))
      (cancel-timer egfx-mesh-term--global-timer)
      (setq egfx-mesh-term--global-timer nil))))

;; ---------------------------------------------------------------------------
;; Interactive Input, Scroll, Copy, History Search & Focus Handoff
;; ---------------------------------------------------------------------------

(defun egfx-mesh-term-send-string (str &optional buffer)
  "Write UTF-8 string STR directly to the persistent PTY of BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (unless (and egfx-mesh-term--pty-id egfx-mesh-term--alive)
      (user-error "Terminal process is no longer running"))
    (if (and egfx-mesh-term--gpu-p
             egfx-mesh-term--canvas
             (egfx-live-p egfx-mesh-term--canvas))
        (progn
          (egfx-native-call egfx-mesh-term--canvas 'set-preedit "")
          (egfx-native-call egfx-mesh-term--canvas 'send-input str))
      (when (egfx-mesh-ensure-connected t)
        (let ((buf (current-buffer)))
          (egfx-mesh-rpc-async
           "pty.input"
           `(("node" . ,egfx-mesh-term--node)
             ("pty_id" . ,egfx-mesh-term--pty-id)
             ("data" . ,str))
           (lambda (_)
             (unless egfx-mesh-term--gpu-p
               (egfx-mesh-term--poll-fallback-buffer buf)))))))))

(defun egfx-mesh-term--encode-event (ev)
  "Encode Emacs input event EV into standard xterm/VT100 byte sequence, or nil."
  (let* ((mods (event-modifiers ev))
         (base (event-basic-type ev))
         (ctrl (memq 'control mods))
         (meta (memq 'meta mods))
         (shift (memq 'shift mods))
         (mpar (+ 1 (if shift 1 0) (if meta 2 0) (if ctrl 4 0))))
    (cond
     ((memq base '(up down right left home end))
      (let ((ch (pcase base
                  ('up "A") ('down "B") ('right "C") ('left "D")
                  ('home "H") ('end "F"))))
        (if (> mpar 1)
            (format "\x1b[1;%d%s" mpar ch)
          (format "\x1b[%s" ch))))
     ((memq base '(return 13))
      (if meta "\x1b\r" "\r"))
     ((eq base 10) "\n")
     ((memq base '(tab 9))
      (if shift "\x1b[Z" "\t"))
     ((eq base 'backtab) "\x1b[Z")
     ((memq base '(backspace 127))
      (if meta "\x1b\x7f" "\x7f"))
     ((memq base '(escape 27)) "\x1b")
     ((eq base 'delete) (if (> mpar 1) (format "\x1b[3;%d~" mpar) "\x1b[3~"))
     ((eq base 'insert) (if (> mpar 1) (format "\x1b[2;%d~" mpar) "\x1b[2~"))
     ((eq base 'prior)  (if (> mpar 1) (format "\x1b[5;%d~" mpar) "\x1b[5~"))
     ((eq base 'next)   (if (> mpar 1) (format "\x1b[6;%d~" mpar) "\x1b[6~"))
     ((eq base 'f1)  "\x1bOP")
     ((eq base 'f2)  "\x1bOQ")
     ((eq base 'f3)  "\x1bOR")
     ((eq base 'f4)  "\x1bOS")
     ((eq base 'f5)  "\x1b[15~")
     ((eq base 'f6)  "\x1b[17~")
     ((eq base 'f7)  "\x1b[18~")
     ((eq base 'f8)  "\x1b[19~")
     ((eq base 'f9)  "\x1b[20~")
     ((eq base 'f10) "\x1b[21~")
     ((eq base 'f11) "\x1b[23~")
     ((eq base 'f12) "\x1b[24~")
     ((and ctrl (characterp base))
      (let* ((lc (downcase base))
             (cstr (cond
                    ((and (>= lc ?a) (<= lc ?z)) (char-to-string (1+ (- lc ?a))))
                    ((eq base ?\s) "\x00")
                    ((eq base ?\[) "\x1b")
                    ((eq base ?\\) "\x1c")
                    ((eq base ?\]) "\x1d")
                    ((memq base '(?/ ?- ?_)) "\x1f")
                    (t nil))))
        (when cstr (if meta (concat "\x1b" cstr) cstr))))
     ((and meta (characterp base))
      (concat "\x1b" (char-to-string base)))
     ((characterp base)
      (char-to-string base))
     (t nil))))

(defun egfx-mesh-term-self-insert (&optional n)
  "Forward any typed ASCII or committed Chinese IME character to the PTY."
  (interactive "p")
  (let* ((cnt (max 1 (or n 1)))
         (str (cond
               ((characterp last-command-event)
                (make-string cnt last-command-event))
               ((stringp (this-command-keys))
                (this-command-keys))
               (t nil))))
    (when (and (stringp str) (not (string-empty-p str)))
      (egfx-mesh-term-send-string str))))

(defun egfx-mesh-term-send-key ()
  "Forward terminal control/navigation/readline key from Emacs into the PTY."
  (interactive)
  (let* ((keys (this-command-keys-vector))
         (ev (and (> (length keys) 0) (aref keys (1- (length keys)))))
         (seq (and ev (egfx-mesh-term--encode-event ev))))
    (when seq
      (egfx-mesh-term-send-string seq))))

(defun egfx-mesh-term-send-next-key ()
  "Read any single key and send it literally into the PTY (`C-q')."
  (interactive)
  (let* ((ev (read-key "Send literal key to terminal: "))
         (seq (and ev (egfx-mesh-term--encode-event ev))))
    (when seq
      (egfx-mesh-term-send-string seq))))

(defun egfx-mesh-term-open-dired ()
  "Open current terminal working directory in native Emacs `Dired'."
  (interactive)
  (when (fboundp 'egfx-mesh-dired)
    (egfx-mesh-dired egfx-mesh-term--node egfx-mesh-term--cwd)))

(defun egfx-mesh-term-select-all ()
  "Select all terminal scrollback and screen text into `kill-ring' (`Cmd+A')."
  (interactive)
  (when (and egfx-mesh-term--gpu-p
             egfx-mesh-term--canvas
             (egfx-live-p egfx-mesh-term--canvas))
    (when-let* ((txt (egfx-native-call egfx-mesh-term--canvas 'select-all)))
      (when (and (stringp txt) (not (string-empty-p txt)))
        (kill-new txt)
        (message "Selected %d chars from terminal" (length txt))))))

(defun egfx-mesh-term-send-interrupt ()
  "Send `SIGINT' (`C-c') to the active persistent PTY."
  (interactive)
  (egfx-mesh-term-send-string "\x03"))

(defun egfx-mesh-term-yank ()
  "Paste Emacs `kill-ring' head into the active persistent PTY."
  (interactive)
  (let ((txt (current-kill 0 t)))
    (when (and (stringp txt) (not (string-empty-p txt)))
      (if (and egfx-mesh-term--gpu-p
               egfx-mesh-term--canvas
               (egfx-live-p egfx-mesh-term--canvas))
          (egfx-native-call egfx-mesh-term--canvas 'paste txt)
        (egfx-mesh-term-send-string txt)))))

(defun egfx-mesh-term-copy ()
  "Copy current GPU terminal selection into Emacs `kill-ring' (`M-w')."
  (interactive)
  (when (and egfx-mesh-term--gpu-p
             egfx-mesh-term--canvas
             (egfx-live-p egfx-mesh-term--canvas))
    (when-let* ((sel (egfx-native-call egfx-mesh-term--canvas 'get-selection)))
      (when (and (stringp sel) (not (string-empty-p sel)))
        (kill-new sel)
        (message "Copied %d chars from terminal" (length sel))))))

(defun egfx-mesh-term-scroll-up (&optional lines)
  "Scroll upward into persistent 10,000-line terminal history."
  (interactive)
  (let ((n (float (or lines 10))))
    (if (and egfx-mesh-term--gpu-p
             egfx-mesh-term--canvas
             (egfx-live-p egfx-mesh-term--canvas))
        (egfx-native-call egfx-mesh-term--canvas 'scroll n nil)
      (setq egfx-mesh-term--scroll-locked t)
      (ignore-errors (scroll-down (round n))))))

(defun egfx-mesh-term-scroll-down (&optional lines)
  "Scroll downward toward live terminal output."
  (interactive)
  (let ((n (float (or lines 10))))
    (if (and egfx-mesh-term--gpu-p
             egfx-mesh-term--canvas
             (egfx-live-p egfx-mesh-term--canvas))
        (egfx-native-call egfx-mesh-term--canvas 'scroll (- n) nil)
      (ignore-errors (scroll-up (round n)))
      (when (pos-visible-in-window-p (point-max))
        (setq egfx-mesh-term--scroll-locked nil)))))

(defun egfx-mesh-term-scroll-bottom ()
  "Jump immediately back to live terminal bottom output."
  (interactive)
  (if (and egfx-mesh-term--gpu-p
           egfx-mesh-term--canvas
           (egfx-live-p egfx-mesh-term--canvas))
      (egfx-native-call egfx-mesh-term--canvas 'scroll 0.0 t)
    (setq egfx-mesh-term--scroll-locked nil)
    (goto-char (point-max))))

(defun egfx-mesh-term-search-history ()
  "Project full terminal scrollback + screen into an Emacs buffer for search/copy."
  (interactive)
  (let* ((nd egfx-mesh-term--node)
         (lbl egfx-mesh-term--label)
         (cwd egfx-mesh-term--cwd)
         (from-isearch (memq this-original-command
                             '(isearch-forward isearch-backward
                               isearch-forward-regexp isearch-backward-regexp)))
         (txt (if (and egfx-mesh-term--gpu-p
                       egfx-mesh-term--canvas
                       (egfx-live-p egfx-mesh-term--canvas))
                  (or (egfx-native-call egfx-mesh-term--canvas 'snapshot-text) "")
                (buffer-substring-no-properties (point-min) (point-max))))
         (sbuf (get-buffer-create (format "*Mesh History: %s/%s*" nd lbl))))
    (with-current-buffer sbuf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (string-trim-right txt) "\n")
        (special-mode)
        (setq-local egfx-mesh-term--node nd
                    egfx-mesh-term--cwd cwd)
        (egfx-mesh-term--sync-default-directory)
        (local-set-key (kbd "RET") #'egfx-mesh-term-open-at-point)
        (goto-char (point-max))))
    (pop-to-buffer sbuf)
    (if from-isearch
        (run-at-time 0 nil #'isearch-backward)
      (message "Terminal history ready (Cmd+F / C-s search, RET open file:line, q close)"))))

(defun egfx-mesh-term-toggle-copy ()
  "Project full terminal scrollback + screen into an Emacs buffer (`C-c C-s')."
  (interactive)
  (egfx-mesh-term-search-history))

(defun egfx-mesh-term-open-oauth ()
  "Open the latest detected CLI OAuth or dev-port URL in 120 FPS browser."
  (interactive)
  (let ((url (or egfx-mesh-term--oauth-url (thing-at-point 'url t))))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No OAuth or HTTP URL detected in this terminal"))
    (funcall egfx-mesh-open-url-function url egfx-mesh-term--node)))

(defun egfx-mesh-term-open-at-point ()
  "Open URL or `file:line[:col]' under point."
  (interactive)
  (let ((tok (or (thing-at-point 'url t) (thing-at-point 'filename t) "")))
    (if (not (string-empty-p tok))
        (egfx-mesh-term--activate-token tok egfx-mesh-term--node egfx-mesh-term--cwd)
      (user-error "No URL or file path at point"))))

(defun egfx-mesh-term-sync-size (&optional window)
  "Sync fallback TTY/mock terminal dimensions when WINDOW resizes."
  (interactive)
  (unless egfx-mesh-term--gpu-p
    (let ((win (or window (get-buffer-window (current-buffer) t))))
      (when (and (window-live-p win) egfx-mesh-term--pty-id egfx-mesh-term--alive)
        (let ((r (max 6 (1- (window-body-height win))))
              (c (max 20 (- (window-body-width win) 2))))
          (when (or (/= r egfx-mesh-term--rows) (/= c egfx-mesh-term--cols))
            (setq egfx-mesh-term--rows r
                  egfx-mesh-term--cols c)
            (when (egfx-mesh-connected-p)
              (egfx-mesh-rpc-async
               "pty.resize"
               `(("node" . ,egfx-mesh-term--node)
                 ("pty_id" . ,egfx-mesh-term--pty-id)
                 ("rows" . ,r)
                 ("cols" . ,c))))))))))

(defun egfx-mesh-term-kill ()
  "Terminate the underlying persistent PTY session and kill this buffer."
  (interactive)
  (when (and egfx-mesh-term--pty-id
             (y-or-n-p (format "Terminate persistent terminal %s on %s? "
                               egfx-mesh-term--label egfx-mesh-term--node)))
    (ignore-errors
      (egfx-mesh-rpc-sync
       "pty.kill"
       `(("node" . ,egfx-mesh-term--node)
         ("pty_id" . ,egfx-mesh-term--pty-id)
         ("remove" . t))
       4.0))
    (kill-buffer (current-buffer))))

(defun egfx-mesh-term--cleanup-buffer ()
  "Destroy mounted GPU canvas when terminal buffer is killed."
  (when (and egfx-mesh-term--canvas (egfx-live-p egfx-mesh-term--canvas))
    (ignore-errors (egfx-close egfx-mesh-term--canvas)))
  (setq egfx-mesh-term--canvas nil))

(defun egfx-mesh-term--sync-window-focus (&optional _frame)
  "Sync visual cursor & native IME anchor state with Emacs's selected window.
Never steals macOS `firstResponder' from `EmacsView', keeping 100% of Emacs
shortcuts, prefix keys (`C-c c t', `C-x'), `which-key', and `ace-window' native."
  (let* ((swin (selected-window))
         (in-mb (and (window-live-p swin) (minibuffer-window-active-p swin)))
         (sbuf (and (not in-mb) (window-live-p swin) (window-buffer swin))))
    (dolist (b (buffer-list))
      (when (buffer-live-p b)
        (let ((cv (buffer-local-value 'egfx-mesh-term--canvas b)))
          (when (and cv (egfx-live-p cv))
            (let ((active (eq b sbuf)))
              (when active
                (setq egfx-mesh-term--last-active-buffer b))
              (ignore-errors
                (egfx-native-call cv 'set-focused (if active t nil))))))))))

(defun egfx-mesh-term--ns-put-working-text-advice (orig-fn &rest args)
  "Render macOS IME Pinyin preedit directly on the 120 FPS GPU terminal."
  (if (and (derived-mode-p 'egfx-mesh-term-mode)
           egfx-mesh-term--gpu-p
           egfx-mesh-term--canvas
           (egfx-live-p egfx-mesh-term--canvas)
           (not (and (fboundp 'ns-in-echo-area) (ns-in-echo-area))))
      (ignore-errors
        (egfx-native-call egfx-mesh-term--canvas 'set-preedit
                          (or (bound-and-true-p ns-working-text) "")))
    (apply orig-fn args)))

(defun egfx-mesh-term--ns-unput-working-text-advice (orig-fn &rest args)
  "Clear macOS IME Pinyin preedit on the 120 FPS GPU terminal."
  (if (and (derived-mode-p 'egfx-mesh-term-mode)
           egfx-mesh-term--gpu-p
           egfx-mesh-term--canvas
           (egfx-live-p egfx-mesh-term--canvas)
           (not (and (fboundp 'ns-in-echo-area) (ns-in-echo-area))))
      (ignore-errors
        (egfx-native-call egfx-mesh-term--canvas 'set-preedit ""))
    (apply orig-fn args)))

(when (fboundp 'ns-put-working-text)
  (advice-add 'ns-put-working-text :around #'egfx-mesh-term--ns-put-working-text-advice))
(when (fboundp 'ns-unput-working-text)
  (advice-add 'ns-unput-working-text :around #'egfx-mesh-term--ns-unput-working-text-advice))

(add-hook 'window-selection-change-functions #'egfx-mesh-term--sync-window-focus)
(add-hook 'minibuffer-setup-hook #'egfx-mesh-term--sync-window-focus)
(add-hook 'minibuffer-exit-hook #'egfx-mesh-term--sync-window-focus)
(when (boundp 'after-focus-change-function)
  (add-function :after after-focus-change-function #'egfx-mesh-term--sync-window-focus))

(defvar egfx-mesh-term-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [remap self-insert-command] #'egfx-mesh-term-self-insert)
    (define-key map [remap quoted-insert] #'egfx-mesh-term-send-next-key)
    (define-key map [remap isearch-forward] #'egfx-mesh-term-search-history)
    (define-key map [remap isearch-backward] #'egfx-mesh-term-search-history)
    (define-key map [remap isearch-forward-regexp] #'egfx-mesh-term-search-history)
    (define-key map [remap isearch-backward-regexp] #'egfx-mesh-term-search-history)
    (define-key map [remap swiper] #'egfx-mesh-term-search-history)
    (define-key map (kbd "C-s") #'egfx-mesh-term-search-history)
    (define-key map [wheel-up] (lambda () (interactive) (egfx-mesh-term-scroll-up 3)))
    (define-key map [wheel-down] (lambda () (interactive) (egfx-mesh-term-scroll-down 3)))
    (define-key map [mouse-4] (lambda () (interactive) (egfx-mesh-term-scroll-up 3)))
    (define-key map [mouse-5] (lambda () (interactive) (egfx-mesh-term-scroll-down 3)))
    (dolist (k '("<return>" "RET" "<tab>" "TAB" "<backtab>" "S-<tab>"
                 "<backspace>" "DEL" "<escape>"
                 "<up>" "<down>" "<left>" "<right>"
                 "C-<up>" "C-<down>" "C-<left>" "C-<right>"
                 "M-<up>" "M-<down>" "M-<left>" "M-<right>"
                 "S-<up>" "S-<down>" "S-<left>" "S-<right>"
                 "<home>" "<end>" "<prior>" "<next>" "<delete>" "<insert>"
                 "<f1>" "<f2>" "<f3>" "<f4>" "<f5>" "<f6>"
                 "<f7>" "<f8>" "<f9>" "<f10>" "<f11>" "<f12>"
                 "C-a" "C-b" "C-d" "C-e" "C-f" "C-k" "C-l" "C-n" "C-p"
                 "C-r" "C-t" "C-u" "C-w" "C-z" "C-SPC"
                 "M-b" "M-f" "M-d" "M-DEL" "M-<backspace>" "M-RET" "M-<return>" "M-."))
      (define-key map (kbd k) #'egfx-mesh-term-send-key))
    (define-key map (kbd "C-y") #'egfx-mesh-term-yank)
    (define-key map (kbd "s-v") #'egfx-mesh-term-yank)
    (define-key map (kbd "s-c") #'egfx-mesh-term-copy)
    (define-key map (kbd "s-a") #'egfx-mesh-term-select-all)
    (define-key map (kbd "M-w") #'egfx-mesh-term-copy)
    (define-key map (kbd "S-<prior>") #'egfx-mesh-term-scroll-up)
    (define-key map (kbd "S-<next>") #'egfx-mesh-term-scroll-down)
    (define-key map (kbd "M-v") #'egfx-mesh-term-scroll-up)
    (define-key map (kbd "M->") #'egfx-mesh-term-scroll-bottom)
    (define-key map (kbd "C-c C-c") #'egfx-mesh-term-send-interrupt)
    (define-key map (kbd "C-c C-s") #'egfx-mesh-term-search-history)
    (define-key map (kbd "C-c C-k") #'egfx-mesh-term-search-history)
    (define-key map (kbd "C-c C-d") #'egfx-mesh-term-open-dired)
    (define-key map (kbd "C-c C-o") #'egfx-mesh-term-open-oauth)
    (define-key map (kbd "C-c RET") #'egfx-mesh-term-open-at-point)
    (define-key map (kbd "C-c C-q") #'egfx-mesh-term-kill)
    map)
  "Keymap active in `egfx-mesh-term-mode' buffers.")

(defun egfx-mesh-term--disable-modal ()
  "Keep modal editing minor modes disabled inside terminal buffers."
  (when (and (derived-mode-p 'egfx-mesh-term-mode)
             (bound-and-true-p auto-modal-mode)
             (fboundp 'auto-modal-mode))
    (auto-modal-mode -1)))

(put 'egfx-mesh-term-mode 'mode-class 'special)

(define-derived-mode egfx-mesh-term-mode fundamental-mode "Mesh-Term"
  "Major mode for 120 FPS EGFX GPU persistent local & remote Mesh terminals."
  (egfx-mesh-term--disable-modal)
  (setq buffer-read-only t
        truncate-lines t
        cursor-type nil
        scroll-conservatively 101)
  (add-hook 'after-change-major-mode-hook #'egfx-mesh-term--disable-modal 95 t)
  (add-hook 'kill-buffer-hook #'egfx-mesh-term--cleanup-buffer nil t)
  (add-hook 'window-configuration-change-hook #'egfx-mesh-term-sync-size nil t))

(defun egfx-mesh-term--spawn-env ()
  "Build extra environment alist injecting `egfx-ctl' PATH and Emacs server."
  (let* ((root (egfx-mesh--package-root))
         (bin-dir (and root (expand-file-name "bin" root)))
         (cur-path (or (getenv "PATH") "/usr/bin:/bin"))
         (env nil))
    (when (and bin-dir (file-directory-p bin-dir))
      (push (cons "PATH" (format "%s:%s" bin-dir cur-path)) env))
    (when (and (boundp 'server-process) (processp server-process)
               (boundp 'server-name) (stringp server-name))
      (push (cons "EGFX_EMACS_SERVER" server-name) env))
    env))

(defun egfx-mesh--open-pty-buffer (node pty-id label command cwd is-agent)
  "Open or re-attach persistent PTY-ID on NODE at 120 FPS and return its buffer."
  (egfx-mesh-ensure-connected t)
  (let* ((eff-node (if (or (null node) (string-empty-p node)) "local" node))
         (win (selected-window))
         (rows (max 10 (1- (window-body-height win))))
         (cols (max 30 (- (window-body-width win) 2)))
         (extra-env (when (equal eff-node "local") (egfx-mesh-term--spawn-env)))
         (res (egfx-mesh-rpc-sync
               "pty.open"
               `(("node" . ,eff-node)
                 ("pty_id" . ,(or pty-id ""))
                 ("label" . ,(or label ""))
                 ("command" . ,(or command ""))
                 ("cwd" . ,(or cwd ""))
                 ("rows" . ,rows)
                 ("cols" . ,cols)
                 ("is_agent" . ,(if is-agent t :json-false))
                 ,@(when extra-env `(("env" . ,extra-env))))
               12.0))
         (sess (alist-get 'session res))
         (real-id (or (alist-get 'pty_id sess) pty-id "sh-1"))
         (real-lbl (or (alist-get 'label sess) label real-id))
         (buf-name (format "*mesh:%s/%s*" eff-node real-lbl))
         (buf (get-buffer-create buf-name))
         (use-gpu (egfx-mesh-term--gpu-available-p)))
    ;; Prepare buffer mode, invisible background mask, and metadata BEFORE
    ;; showing it in the window so frame #1 never flashes raw Emacs text.
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-mesh-term-mode)
        (egfx-mesh-term-mode))
      (setq egfx-mesh-term--node eff-node
            egfx-mesh-term--pty-id real-id
            egfx-mesh-term--label real-lbl
            egfx-mesh-term--cwd (or (and (stringp egfx-mesh-term--cwd)
                                         (not (string-empty-p egfx-mesh-term--cwd))
                                         (not (equal egfx-mesh-term--cwd "~"))
                                         egfx-mesh-term--cwd)
                                    (alist-get 'cwd sess) cwd "~")
            egfx-mesh-term--is-agent is-agent
            egfx-mesh-term--alive (not (null (alist-get 'alive sess)))
            egfx-mesh-term--oauth-url (alist-get 'oauth_url sess)
            egfx-mesh-term--attention (alist-get 'attention sess)
            egfx-mesh-term--gpu-p use-gpu
            egfx-mesh-term--last-active-buffer buf)
      (when (and use-gpu (= (buffer-size) 0))
        (let ((inhibit-read-only t))
          (insert " ")))
      (egfx-mesh-term--sync-default-directory)
      (egfx-mesh-term--refresh-header)
      (when use-gpu
        (setq cursor-type nil)
        (egfx-mesh-term--sync-theme buf)))
    (pop-to-buffer-same-window buf)
    (let ((target-win (selected-window)))
      (with-current-buffer buf
        (if use-gpu
            (let* ((info (egfx-mesh--read-broker-info))
                   (addr (alist-get 'address info))
                   (tok (alist-get 'token info))
                   (conn-key (list addr tok eff-node real-id))
                   (already-live (and egfx-mesh-term--canvas
                                      (egfx-live-p egfx-mesh-term--canvas)))
                   (need-connect (and addr tok
                                      (or (not already-live)
                                          (not (equal egfx-mesh-term--connected-key conn-key))))))
              (if already-live
                  (when need-connect
                    (egfx-native-call egfx-mesh-term--canvas
                                      'connect addr tok eff-node real-id)
                    (setq egfx-mesh-term--connected-key conn-key))
                (egfx-with-sync-inhibited
                  (let ((bg (egfx-mesh-term--sync-theme buf)))
                    (setq egfx-mesh-term--canvas
                          (egfx-canvas
                           :in target-win
                           :background bg
                           :native-renderer 'egfx-term
                           :key-mode 'emacs
                           :pacing 'on-demand
                           :fps 120
                           :occlusion t
                           :multi-window 'active-only
                           :on-click #'ignore
                           :on-pointer-down
                           (lambda (_ev)
                             (when-let* ((w (get-buffer-window buf)))
                               (unless (eq (selected-window) w)
                                 (select-window w))))
                           :on-native-event
                           (lambda (ev)
                             (egfx-mesh-term--on-native-event buf ev))))
                    (egfx-mesh-term--sync-theme buf)
                    (when (and addr tok)
                      (egfx-native-call egfx-mesh-term--canvas
                                        'connect addr tok eff-node real-id)
                      (setq egfx-mesh-term--connected-key conn-key))
                    (egfx-native-call egfx-mesh-term--canvas 'set-focused t))))
              (egfx-mesh-term--sync-window-focus))
          ;; Non-GPU TTY / batch ERT fallback
          (setq cursor-type 'box
                egfx-mesh-term--gen 0
                egfx-mesh-term--sb-seq 0
                egfx-mesh-term--sb-count 0)
          (egfx-mesh-term--apply-fallback-screen
           `((alive . ,(alist-get 'alive sess))
             (oauth_url . ,(alist-get 'oauth_url sess))
             (attention . ,(alist-get 'attention sess))
             (screen . ,(alist-get 'screen res))))
          (unless (timerp egfx-mesh-term--global-timer)
            (setq egfx-mesh-term--global-timer
                  (run-at-time egfx-mesh-term-poll-interval
                               egfx-mesh-term-poll-interval
                               #'egfx-mesh-term--fallback-tick))))))
    buf))

;;;###autoload
(defun egfx-mesh-shell (&optional node name cwd)
  "Open or re-attach persistent 120 FPS GPU shell NAME on NODE."
  (interactive
   (if current-prefix-arg
       (let* ((nd (egfx-mesh--read-node "Open persistent terminal on node"))
              (nm (string-trim
                   (read-string (format "Session name on %s [1]: " nd) nil nil "1"))))
         (list nd (if (string-prefix-p "sh-" nm) nm (concat "sh-" nm)) nil))
     (list (egfx-mesh-current-node) "sh-1" nil)))
  (let ((eff-node (or node (egfx-mesh-current-node)))
        (sid (or name "sh-1")))
    (egfx-mesh--open-pty-buffer eff-node sid sid nil cwd nil)))

;;;###autoload
(defun egfx-mesh-shell-named (&optional node name)
  "Prompt for a named persistent terminal session NAME on active host NODE."
  (interactive
   (let* ((nd (egfx-mesh--target-node "Open named terminal on node"))
          (nm (string-trim
               (read-string (format "Terminal name on %s [2]: " nd) nil nil "2"))))
     (list nd (if (string-prefix-p "sh-" nm) nm (concat "sh-" nm)))))
  (egfx-mesh-shell (or node (egfx-mesh-current-node)) (or name "sh-2")))

;;;###autoload
(defun egfx-mesh-agent (command &optional node name cwd)
  "Run or re-attach persistent CLI process COMMAND in a 120 FPS Mesh terminal."
  (interactive
   (let* ((nd (egfx-mesh--target-node "Run CLI command in persistent terminal"))
          (cmd (string-trim
                (read-string (format "Command on %s (e.g. pi, claude, codex): " nd))))
          (def-nm (car (split-string (if (string-empty-p cmd) "sh" cmd)))))
     (when (string-empty-p cmd)
       (user-error "Command cannot be empty"))
     (list cmd nd def-nm nil)))
  (let ((eff-node (or node (egfx-mesh-current-node)))
        (sid (or name (car (split-string command)))))
    (egfx-mesh--open-pty-buffer eff-node sid sid command cwd t)))

;;;###autoload
(defun egfx-mesh-term-list ()
  "Pick and attach to any running persistent PTY across all connected nodes."
  (interactive)
  (let* ((res (egfx-mesh-rpc-sync "pty.list" '(("node" . "all")) 6.0))
         (sessions (append (alist-get 'sessions res) nil)))
    (if (null sessions)
        (call-interactively #'egfx-mesh-shell)
      (let* ((items
              (mapcar
               (lambda (s)
                 (let* ((nd (or (alist-get 'node s) "local"))
                        (id (or (alist-get 'pty_id s) ""))
                        (lbl (or (alist-get 'label s) id))
                        (fg (or (alist-get 'fg_process s) ""))
                        (tag (if (and (not (string-empty-p fg))
                                      (not (equal fg lbl)))
                                 (format "%s · %s" lbl fg)
                               lbl))
                        (al (if (alist-get 'alive s) "LIVE" "EXITED"))
                        (att (alist-get 'attention s))
                        (nh (and (alist-get 'need_human att) " [!]")))
                   (cons (format "[%s] %s (%s)%s  %s"
                                 nd tag al (or nh "") (or (alist-get 'cwd s) "~"))
                         s)))
               sessions))
             (choice (completing-read "Attach persistent terminal: "
                                      (mapcar #'car items) nil t))
             (picked (cdr (assoc choice items))))
        (when picked
          (egfx-mesh--open-pty-buffer
           (alist-get 'node picked)
           (alist-get 'pty_id picked)
           (alist-get 'label picked)
           nil
           (alist-get 'cwd picked)
           (alist-get 'is_agent picked)))))))

(defun egfx-mesh-open-pty (node pty-id &optional label command cwd is-agent)
  "Open or attach persistent PTY-ID on NODE via public programmatic API."
  (egfx-mesh--open-pty-buffer node pty-id label command cwd is-agent))

(provide 'egfx-mesh-term)
;;; egfx-mesh-term.el ends here
