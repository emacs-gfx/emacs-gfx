;;; egfx-game-guide.el --- Centered floating child-frame modal & controls guide -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Provides a reusable centered floating child-frame modal helper and a
;; data-driven per-game controls & gameplay popup (`*egfx-controls*') that
;; floats cleanly over live GPU and WebView canvases without splitting or
;; squishing the game window.  Contains zero hardcoded game names or hub
;; coupling; upper-layer launchers inject `egfx-game-hub-function' when loaded.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-shell)

(declare-function egfx-game-keys-customize "egfx-game-keys" (&optional profile title))

(defcustom egfx-game-guide-auto-open nil
  "When non-nil, show the centered controls popup automatically on game launch.
Defaults to nil so games launch directly into active play with immediate focus;
press `?' at any time to open the controls modal."
  :type 'boolean
  :group 'egfx-game)

(defvar egfx-game-hub-function nil
  "Optional zero-arg interactive function invoked to return to the game hub.
Upper-layer launchers such as `egfx-arcade' assign this variable on load so
`egfx-game' stays decoupled from hub packages.")

(defconst egfx-game--guide-buffer-name "*egfx-controls*"
  "Buffer name used by the shared centered game controls popup.")

(defvar egfx-game--modal-frames nil
  "Alist of `(KEY . FRAME)' for active centered `egfx-game' modal child-frames.")

(defvar egfx-game--guide-frame nil
  "Live centered child-frame hosting `*egfx-controls*', or nil.")

(defvar egfx-game--guide-parent-frame nil
  "Top-level parent frame that spawned the current controls popup.")

(defvar egfx-game--guide-current-title nil
  "Title of the game currently shown in `*egfx-controls*'.")

(defvar egfx-game--guide-owner-buffer nil
  "Live game buffer associated with the current `*egfx-controls*' popup.")

(defvar egfx-game--guide-focus-fn nil
  "Callback returning OS keyboard focus to the owner game buffer.")

(defvar egfx-game--guide-on-close nil
  "Optional zero-arg callback invoked when `*egfx-controls*' closes.")

(defvar egfx-game--guide-key-profile nil
  "Registered keybinding profile symbol for the current guide, or nil.")

;; ---------------------------------------------------------------------------
;; Shared Centered Modal Child-Frame Helper (used by guide & keybinding UI)
;; ---------------------------------------------------------------------------

(defun egfx-game--top-frame (&optional frame)
  "Return the top-level non-child ancestor frame of FRAME (default selected)."
  (let ((f (or frame (selected-frame))))
    (while (and (frame-live-p f) (frame-parent f))
      (setq f (frame-parent f)))
    f))

(defun egfx-game--sync-occlusion ()
  "Ask `egfx' compositor to refresh child-frame occlusion immediately."
  (when (fboundp 'egfx-refresh)
    (ignore-errors (egfx-refresh))))

(defun egfx-game--modal-hide (key &optional restore-parent)
  "Close centered modal child-frame registered under KEY.
When RESTORE-PARENT is a live frame, reselect it cleanly."
  (let* ((cell (assq key egfx-game--modal-frames))
         (cf (cdr cell))
         (parent (or (and (frame-live-p restore-parent) restore-parent)
                     (and (frame-live-p cf) (frame-parent cf)))))
    (setq egfx-game--modal-frames (assq-delete-all key egfx-game--modal-frames))
    (when (frame-live-p cf)
      (delete-frame cf t)
      (egfx-game-shell--note-modal-closed))
    (when (and (frame-live-p parent) (not (eq (selected-frame) parent)))
      (select-frame parent))
    (egfx-game--sync-occlusion)))

(defun egfx-game--modal-show (key buf &optional parent cols rows border-color bg-color cursor)
  "Display BUF in a centered floating child-frame registered under KEY.
PARENT defaults to the top-level ancestor of `selected-frame'.  COLS and ROWS
set inner character dimensions; BORDER-COLOR and BG-COLOR style the floating
card; CURSOR sets `cursor-type'.  Falls back to `display-buffer' on non-GUI
frames.  Returns the live child-frame or fallback window."
  (let ((top (egfx-game--top-frame parent)))
    (if (not (and (display-graphic-p top) (fboundp 'make-frame)))
        (let ((win (display-buffer buf)))
          (when (window-live-p win) (select-window win))
          win)
      (let* ((bg (or bg-color "#0f1522"))
             (border (or border-color "#334155"))
             (cw (max 8 (ceiling (* (frame-char-width top) 1.06))))
             (ch (max 15 (ceiling (* (frame-char-height top) 1.24))))
             (margin-cols 0)
             (bdr 1)
             (max-w (max 420 (- (frame-pixel-width top) 72)))
             (max-h (max 240 (- (frame-pixel-height top) 88)))
             (want-cols (max 48 (min 90 (+ (or cols 62) 3))))
             (want-rows (max 10 (min 28 (or rows 15))))
             (inner-w (min (- max-w (* 2 bdr)) (* want-cols cw)))
             (inner-h (min (- max-h (* 2 bdr)) (* want-rows ch)))
             (outer-w (+ inner-w (* 2 bdr)))
             (outer-h (+ inner-h (* 2 bdr)))
             (left (max 16 (/ (- (frame-pixel-width top) outer-w) 2)))
             (top-y (max 36 (/ (- (frame-pixel-height top) outer-h) 2)))
             (existing (cdr (assq key egfx-game--modal-frames)))
             (cf (if (and (frame-live-p existing) (eq (frame-parent existing) top))
                     existing
                   (when (frame-live-p existing) (delete-frame existing t))
                   (make-frame
                    `((parent-frame . ,top)
                      (undecorated . t)
                      (no-accept-focus . nil)
                      (minibuffer . nil)
                      (menu-bar-lines . 0)
                      (tool-bar-lines . 0)
                      (tab-bar-lines . 0)
                      (vertical-scroll-bars . nil)
                      (horizontal-scroll-bars . nil)
                      (left-fringe . 0)
                      (right-fringe . 0)
                      (internal-border-width . 0)
                      (child-frame-border-width . ,bdr)
                      (background-color . ,bg)
                      (foreground-color . "#e2e8f0")
                      (cursor-type . ,cursor)
                      (skip-taskbar . t)
                      (desktop-dont-save . t)
                      (no-other-frame . t)
                      (unsplittable . t)
                      (z-group . above)
                      (left . ,left)
                      (top . ,top-y)
                      (width . (text-pixels . ,inner-w))
                      (height . (text-pixels . ,inner-h)))))))
        (setq egfx-game--modal-frames
              (cons (cons key cf) (assq-delete-all key egfx-game--modal-frames)))
        (set-face-background 'child-frame-border border cf)
        (set-face-background 'internal-border bg cf)
        (set-frame-parameter cf 'background-color bg)
        (set-frame-parameter cf 'cursor-type cursor)
        (set-frame-size cf inner-w inner-h t)
        (set-frame-position cf left top-y)
        (with-current-buffer buf
          (setq-local left-margin-width margin-cols
                      right-margin-width margin-cols))
        (let ((win (frame-root-window cf)))
          (set-window-dedicated-p win nil)
          (set-window-buffer win buf)
          (set-window-dedicated-p win t)
          (set-window-margins win margin-cols margin-cols))
        (make-frame-visible cf)
        (select-frame cf)
        (egfx-game--sync-occlusion)
        cf))))

;; ---------------------------------------------------------------------------
;; Controls Guide Popup Rendering & Actions
;; ---------------------------------------------------------------------------

(defun egfx-game--guide-btn (label help fn &optional face)
  "Create clickable inline button LABEL invoking FN with tooltip HELP.
Optional FACE overrides button styling."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] (lambda (_ev) (interactive "e") (funcall fn)))
    (define-key map (kbd "RET") (lambda () (interactive) (funcall fn)))
    (propertize label
                'face (or face '(:weight bold :foreground "#38bdf8"))
                'mouse-face 'highlight
                'pointer 'hand
                'help-echo help
                'keymap map
                'local-map map)))

(defun egfx-game--guide-keycap (key &optional color)
  "Format KEY as a refined keycap pill using optional COLOR."
  (propertize (format " %s " key)
              'face (list :weight 'semi-bold
                          :foreground (or color "#f8fafc")
                          :background "#243146")))

(defun egfx-game--guide-wrap (text max-cols &optional indent)
  "Wrap TEXT cleanly at display width MAX-COLS with optional INDENT prefix."
  (let ((prefix (or indent ""))
        (lines nil)
        (cur "")
        (cur-w 0))
    (dolist (ch (string-to-list (or text "")))
      (let* ((s (char-to-string ch))
             (cw (char-width ch)))
        (if (or (eq ch ?\n) (> (+ cur-w cw) max-cols))
            (progn
              (push (concat prefix cur) lines)
              (setq cur (if (eq ch ?\n) "" s)
                    cur-w (if (eq ch ?\n) 0 cw)))
          (setq cur (concat cur s)
                cur-w (+ cur-w cw)))))
    (unless (string-empty-p cur)
      (push (concat prefix cur) lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun egfx-game--guide-render-pairs (pairs &optional cols key-color)
  "Insert PAIRS of (KEY . DESC) into current buffer cleanly aligned.
Uses 1 column when descriptions are long so lines never truncate."
  (let* ((resolved (mapcar (lambda (pair)
                             (cons (or (egfx-game-t (car pair)) "")
                                   (or (egfx-game-t (cdr pair)) "")))
                           pairs))
         (max-seg (cl-loop for pair in resolved
                           maximize (+ (string-width (car pair))
                                       (string-width (cdr pair))
                                       4)))
         (ncols (if (> max-seg 34) 1 (max 1 (or cols 2))))
         (col-w (max 34 (+ max-seg 3)))
         (i 0))
    (dolist (pair resolved)
      (let* ((k (car pair))
             (d (cdr pair))
             (col (mod i ncols))
             (seg (concat (egfx-game--guide-keycap k key-color) " " d)))
        (when (= col 0)
          (insert "  "))
        (insert seg)
        (if (or (= col (1- ncols)) (= i (1- (length resolved))))
            (insert "\n")
          (let ((pad (max 2 (- col-w (string-width seg)))))
            (insert (make-string pad ?\s))))
        (setq i (1+ i))))))

(defun egfx-game-guide-hide ()
  "Close the centered `*egfx-controls*' floating popup cleanly."
  (interactive)
  (let ((parent egfx-game--guide-parent-frame)
        (owner egfx-game--guide-owner-buffer)
        (on-close egfx-game--guide-on-close))
    (setq egfx-game--guide-on-close nil)
    (egfx-game--modal-hide 'guide parent)
    (when-let* ((buf (get-buffer egfx-game--guide-buffer-name)))
      (dolist (win (get-buffer-window-list buf nil t))
        (when (and (window-live-p win) (not (one-window-p t (window-frame win))))
          (delete-window win))))
    (setq egfx-game--guide-frame nil
          egfx-game--guide-current-title nil)
    (when (and (functionp on-close) (buffer-live-p owner))
      (with-current-buffer owner
        (funcall on-close))))
  t)

(defun egfx-game--guide-return-to-game ()
  "Dismiss the controls popup, refocus owner game window, and hand off focus."
  (let ((owner egfx-game--guide-owner-buffer)
        (focus-fn egfx-game--guide-focus-fn)
        (parent egfx-game--guide-parent-frame))
    (egfx-game-guide-hide)
    (when (frame-live-p parent)
      (select-frame parent))
    (when (buffer-live-p owner)
      (when-let* ((win (get-buffer-window owner parent)))
        (select-window win))
      (when (functionp focus-fn)
        (with-current-buffer owner
          (funcall focus-fn))))))

(defun egfx-game--guide-open-keys ()
  "Close the guide popup and open the centered keybinding customizer."
  (let ((prof egfx-game--guide-key-profile)
        (parent egfx-game--guide-parent-frame))
    (setq egfx-game--guide-on-close nil)
    (egfx-game-guide-hide)
    (when (frame-live-p parent)
      (select-frame parent))
    (when (and prof (fboundp 'egfx-game-keys-customize))
      (egfx-game-keys-customize prof))))

(defun egfx-game-open-hub ()
  "Close active game popups and invoke `egfx-game-hub-function' when set."
  (interactive)
  (let ((parent egfx-game--guide-parent-frame))
    (setq egfx-game--guide-on-close nil)
    (egfx-game-guide-hide)
    (egfx-game--modal-hide 'keys parent)
    (when (frame-live-p parent)
      (select-frame parent))
    (if (functionp egfx-game-hub-function)
        (funcall egfx-game-hub-function)
      (quit-window))))

(defun egfx-game--guide-on-owner-kill ()
  "Close `*egfx-controls*' automatically when its owner game buffer closes."
  (when (eq (current-buffer) egfx-game--guide-owner-buffer)
    (setq egfx-game--guide-owner-buffer nil
          egfx-game--guide-focus-fn nil
          egfx-game--guide-on-close nil
          egfx-game--guide-key-profile nil)
    (egfx-game-guide-hide)))

(defun egfx-game-guide-show (spec &optional toggle)
  "Display a centered floating controls & gameplay popup for SPEC plist.
SPEC keys:
  :title       - Game title string or bilingual plist
  :goal        - Concise gameplay objective string or bilingual plist
  :controls    - List of (KEY . DESCRIPTION) pairs for in-game controls
  :emacs-keys  - List of (KEY . DESCRIPTION) pairs for Emacs-mode controls
  :gamepad     - Optional one-line Gamepad hint string or bilingual plist
  :key-profile - Optional registered `egfx-game-keys' profile symbol
  :owner       - Optional owner game buffer (defaults to current buffer)
  :focus-fn    - Optional zero-arg function returning raw focus to the game
                 (falls back to the owner's `egfx-game-shell' `:focus-fn')
  :on-close    - Optional zero-arg callback run in owner buffer on close
  :hide-hub    - When non-nil, omit the Return to Hub action button

When TOGGLE is non-nil and the same guide is already visible, hide it."
  (let* ((title (or (egfx-game-t (plist-get spec :title))
                    (egfx-game-t "Game Controls" "游戏操作说明")))
         (goal (egfx-game-t (plist-get spec :goal)))
         (controls (plist-get spec :controls))
         (emacs-keys (plist-get spec :emacs-keys))
         (gamepad (egfx-game-t (plist-get spec :gamepad)))
         (owner (or (plist-get spec :owner) (current-buffer)))
         (shell-sess (and (buffer-live-p owner)
                          (egfx-game-shell--get-session owner)))
         (focus-fn (or (plist-get spec :focus-fn)
                       (and shell-sess (plist-get shell-sess :focus-fn))))
         (on-close (plist-get spec :on-close))
         (hide-hub (plist-get spec :hide-hub))
         (key-prof (plist-get spec :key-profile))
         (parent (egfx-game--top-frame (selected-frame)))
         (buf (get-buffer-create egfx-game--guide-buffer-name))
         (visible (or (and (frame-live-p egfx-game--guide-frame)
                           (eq (frame-visible-p egfx-game--guide-frame) t))
                      (get-buffer-window buf t))))
    (if (and toggle visible (equal egfx-game--guide-current-title title))
        (progn
          (egfx-game-guide-hide)
          nil)
      (setq egfx-game--guide-current-title title
            egfx-game--guide-owner-buffer owner
            egfx-game--guide-focus-fn focus-fn
            egfx-game--guide-on-close on-close
            egfx-game--guide-key-profile key-prof
            egfx-game--guide-parent-frame parent)
      (when (buffer-live-p owner)
        (with-current-buffer owner
          (add-hook 'kill-buffer-hook #'egfx-game--guide-on-owner-kill nil t)))
      (let ((rule (propertize (make-string 62 ?─) 'face '(:foreground "#1e293b")))
            (max-cols 64)
            (line-count 14))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert "\n"
                    (propertize title
                                'face '(:weight bold :height 1.18 :foreground "#f8fafc"))
                    "\n" rule "\n")
            (when (and (stringp goal) (not (string-empty-p goal)))
              (insert (propertize (egfx-game-t "Overview" "简介")
                                  'face '(:weight semi-bold :foreground "#94a3b8"))
                      "\n"
                      (propertize (egfx-game--guide-wrap goal 60 "  ")
                                  'face '(:foreground "#cbd5e1"))
                      "\n\n"))
            (when controls
              (insert (propertize (egfx-game-t "Controls" "按键")
                                  'face '(:weight semi-bold :foreground "#94a3b8"))
                      "\n")
              (egfx-game--guide-render-pairs controls 2 "#f8fafc")
              (insert "\n"))
            (when (and (stringp gamepad) (not (string-empty-p gamepad)))
              (insert (propertize (egfx-game-t "Gamepad" "手柄")
                                  'face '(:weight semi-bold :foreground "#94a3b8"))
                      "   "
                      (propertize gamepad 'face '(:foreground "#cbd5e1"))
                      "\n\n"))
            (when emacs-keys
              (insert (propertize (egfx-game-t "Emacs Keys" "快捷键")
                                  'face '(:weight semi-bold :foreground "#94a3b8"))
                      "\n")
              (let ((line-w 0)
                    (first t))
                (insert "  ")
                (dolist (p emacs-keys)
                  (let* ((ktext (or (egfx-game-t (car p)) ""))
                         (dtext (or (egfx-game-t (cdr p)) ""))
                         (tok (concat (egfx-game--guide-keycap ktext "#e2e8f0")
                                      " "
                                      (propertize dtext 'face '(:foreground "#94a3b8"))))
                         (tw (string-width tok)))
                    (if (and (not first) (> (+ line-w 3 tw) 60))
                        (progn
                          (insert "\n  " tok)
                          (setq line-w tw))
                      (unless first (insert "   "))
                      (insert tok)
                      (setq line-w (+ line-w (if first 0 3) tw)
                            first nil))))
                (insert "\n\n")))
            (insert rule "\n\n")
            (if (functionp focus-fn)
                (insert (egfx-game--guide-btn
                         (egfx-game-t "  Resume  " "  继续游戏  ")
                         (egfx-game-t "Close popup and focus game (Enter)"
                                      "关闭弹窗并进入游戏操控 (Enter)")
                         #'egfx-game--guide-return-to-game
                         '(:weight bold :foreground "#0b0f17" :background "#f1f5f9")))
              (insert (egfx-game--guide-btn
                       (egfx-game-t "  Close  " "  关闭  ")
                       (egfx-game-t "Close guide (Enter / ESC)"
                                    "关闭说明 (Enter / ESC)")
                       #'egfx-game-guide-hide
                       '(:weight bold :foreground "#0b0f17" :background "#f1f5f9"))))
            (when key-prof
              (insert "   "
                      (egfx-game--guide-btn
                       (egfx-game-t "  Keybindings  " "  按键设置  ")
                       (egfx-game-t "Customize game keybindings (K)"
                                    "自定义游戏按键 (K)")
                       #'egfx-game--guide-open-keys
                       '(:foreground "#e2e8f0" :background "#1c2638"))))
            (when (and (not hide-hub) (functionp egfx-game-hub-function))
              (insert "   "
                      (egfx-game--guide-btn
                       (egfx-game-t "  Arcade Hub  " "  返回游戏库  ")
                       (egfx-game-t "Return to game hub (b)"
                                    "回到游戏库 (b)")
                       #'egfx-game-open-hub
                       '(:foreground "#cbd5e1" :background "#1c2638"))))
            (when (functionp focus-fn)
              (insert "   "
                      (egfx-game--guide-btn
                       (egfx-game-t "  Close  " "  关闭  ")
                       (egfx-game-t "Close guide (? / q)"
                                    "关闭说明 (? / q)")
                       #'egfx-game-guide-hide
                       '(:foreground "#94a3b8"))))
            (insert "\n\n")
            (indent-rigidly (point-min) (point-max) 3)
            (goto-char (point-min))
            (let ((mw 58)
                  (lc 0))
              (save-excursion
                (goto-char (point-min))
                (while (not (eobp))
                  (let ((w (string-width (buffer-substring-no-properties
                                          (line-beginning-position)
                                          (line-end-position)))))
                    (setq mw (max mw w)
                          lc (1+ lc)))
                  (forward-line 1)))
              (setq max-cols (min 76 (+ mw 2))
                    line-count (max 11 lc))))
          (when (bound-and-true-p display-line-numbers-mode)
            (display-line-numbers-mode -1))
          (setq-local buffer-read-only t
                      cursor-type nil
                      cursor-in-non-selected-windows nil
                      truncate-lines t
                      mode-line-format nil
                      header-line-format nil
                      line-spacing 0.18)
          (let ((map (make-sparse-keymap)))
            (define-key map (kbd "RET")
                        (lambda () (interactive)
                          (if (functionp egfx-game--guide-focus-fn)
                              (egfx-game--guide-return-to-game)
                            (egfx-game-guide-hide))))
            (define-key map (kbd "SPC")
                        (lambda () (interactive)
                          (if (functionp egfx-game--guide-focus-fn)
                              (egfx-game--guide-return-to-game)
                            (egfx-game-guide-hide))))
            (define-key map (kbd "<escape>")
                        (lambda () (interactive)
                          (if (functionp egfx-game--guide-focus-fn)
                              (egfx-game--guide-return-to-game)
                            (egfx-game-guide-hide))))
            (define-key map (kbd "q") #'egfx-game-guide-hide)
            (define-key map (kbd "?") #'egfx-game-guide-hide)
            (define-key map (kbd "K") (lambda () (interactive) (egfx-game--guide-open-keys)))
            (define-key map (kbd "b") #'egfx-game-open-hub)
            (use-local-map map)))
        (let ((res (egfx-game--modal-show 'guide buf parent max-cols line-count
                                          "#334155" "#0f1522" nil)))
          (when (framep res)
            (setq egfx-game--guide-frame res))))
      buf)))

(provide 'egfx-game-guide)
;;; egfx-game-guide.el ends here
