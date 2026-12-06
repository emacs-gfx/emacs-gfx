;;; egfx-game-shell.el --- Unified game session registry, HUD helpers & Boss Key -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inversion-of-control session registry and shared UI/focus primitives for
;; all `emacs-gfx' game hosts (`egfx-game', `egfx-retro', `egfx-doom',
;; `egfx-bevy', and `egfx-arcade' WebGames).  Tracks active play sessions and
;; pause-excluded playtime, broadcasts elapsed playtime via
;; `egfx-game-playtime-hook', executes a decoupled global Boss Key across all
;; registered games, and provides unified clickable `header-line' HUD controls
;; and single-layer OS focus handoff.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egfx-game-i18n)

(declare-function egfx-audio-set-mute "egfx-audio" (muted &optional global))

(defvar egfx-game-playtime-hook nil
  "Hook run with `(GAME-ID ELAPSED-SECONDS)' when a session flushes playtime.")

(defvar egfx-game-shell--sessions nil
  "Alist mapping live game buffers to session state plists.")

(defvar egfx-game-shell--modal-close-time 0.0
  "Timestamp (`float-time') of the most recent modal child-frame dismissal.")

(defvar egfx-game-shell--focus-retry-timer nil
  "Single bounded retry timer for `egfx-game-shell-grab-focus'.")

(defun egfx-game-shell--note-modal-closed ()
  "Record that a modal child-frame just closed so focus handoff can retry once."
  (setq egfx-game-shell--modal-close-time (float-time)))

(defun egfx-game-shell--prune-dead ()
  "Remove entries for killed buffers from `egfx-game-shell--sessions'."
  (setq egfx-game-shell--sessions
        (cl-delete-if-not (lambda (entry) (buffer-live-p (car entry)))
                          egfx-game-shell--sessions)))

(defun egfx-game-shell--get-session (buffer)
  "Return internal session plist for live BUFFER, or nil."
  (and (buffer-live-p buffer)
       (cdr (assq buffer egfx-game-shell--sessions))))

(defun egfx-game-shell--on-kill-buffer ()
  "Buffer-local `kill-buffer-hook' flushing playtime and unregistering session."
  (egfx-game-shell-unregister-session (current-buffer)))

(cl-defun egfx-game-shell-register-session
    (&key buffer game-id title pause-fn resume-fn mute-fn focus-fn)
  "Register a live game session for BUFFER (defaults to `current-buffer').
Stores GAME-ID, TITLE, PAUSE-FN, RESUME-FN, MUTE-FN, and FOCUS-FN, starts the
active playtime timer, installs a buffer-local `kill-buffer-hook' to flush
playtime on close, and returns the session plist."
  (let* ((buf (or buffer (current-buffer)))
         (now (float-time))
         (sess (list :buffer buf
                     :game-id game-id
                     :title title
                     :pause-fn pause-fn
                     :resume-fn resume-fn
                     :mute-fn mute-fn
                     :focus-fn focus-fn
                     :paused nil
                     :active-start now
                     :accumulated 0.0)))
    (egfx-game-shell--prune-dead)
    (if-let* ((cell (assq buf egfx-game-shell--sessions)))
        (setcdr cell sess)
      (setq egfx-game-shell--sessions
            (append egfx-game-shell--sessions (list (cons buf sess)))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (add-hook 'kill-buffer-hook #'egfx-game-shell--on-kill-buffer nil t)))
    sess))

(defun egfx-game-shell-set-paused (buffer paused-p)
  "Update pause state of registered session in BUFFER to PAUSED-P.
Folds active elapsed time into `:accumulated' when pausing and restarts
`:active-start' when resuming so paused intervals never count toward playtime."
  (let* ((buf (or buffer (current-buffer)))
         (sess (egfx-game-shell--get-session buf)))
    (when sess
      (let ((want (and paused-p t))
            (was (and (plist-get sess :paused) t))
            (now (float-time)))
        (cond
         ((and (not was) want)
          (let ((start (plist-get sess :active-start))
                (acc (float (or (plist-get sess :accumulated) 0.0))))
            (when (numberp start)
              (plist-put sess :accumulated (+ acc (max 0.0 (- now start)))))
            (plist-put sess :active-start nil)
            (plist-put sess :paused t)))
         ((and was (not want))
          (plist-put sess :active-start now)
          (plist-put sess :paused nil)))
        want))))

(defun egfx-game-shell-flush-playtime (&optional buffer)
  "Flush active accumulated playtime for BUFFER and emit `egfx-game-playtime-hook'.
Returns the flushed integer seconds (0 when under 1 full active second)."
  (let* ((buf (or buffer (current-buffer)))
         (sess (cdr (assq buf egfx-game-shell--sessions))))
    (if (not sess)
        0
      (let* ((now (float-time))
             (paused (plist-get sess :paused))
             (start (plist-get sess :active-start))
             (acc (float (or (plist-get sess :accumulated) 0.0)))
             (active (if (and (not paused) (numberp start))
                         (max 0.0 (- now start))
                       0.0))
             (total (+ acc active))
             (delta (floor total))
             (gid (plist-get sess :game-id)))
        (plist-put sess :accumulated 0.0)
        (plist-put sess :active-start (if paused nil now))
        (when (and gid (> delta 0))
          (run-hook-with-args 'egfx-game-playtime-hook gid delta))
        delta))))

(defun egfx-game-shell-unregister-session (&optional buffer)
  "Flush playtime and remove registered game session for BUFFER."
  (let* ((buf (or buffer (current-buffer)))
         (flushed (egfx-game-shell-flush-playtime buf)))
    (setq egfx-game-shell--sessions
          (assq-delete-all buf egfx-game-shell--sessions))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (remove-hook 'kill-buffer-hook #'egfx-game-shell--on-kill-buffer t)))
    flushed))

(defun egfx-game-shell-active-sessions ()
  "Prune dead buffers and return detached list of live session plists."
  (egfx-game-shell--prune-dead)
  (mapcar (lambda (entry)
            (let ((s (cdr entry)))
              (list :buffer (plist-get s :buffer)
                    :game-id (plist-get s :game-id)
                    :title (plist-get s :title)
                    :paused (and (plist-get s :paused) t)
                    :pause-fn (plist-get s :pause-fn)
                    :resume-fn (plist-get s :resume-fn)
                    :mute-fn (plist-get s :mute-fn)
                    :focus-fn (plist-get s :focus-fn))))
          egfx-game-shell--sessions))

(defun egfx-game-shell-boss-key (&optional hide-buffers)
  "Pause and mute every active registered game session across all engines.
When HIDE-BUFFERS is non-nil, bury each active game buffer (switching any
visible window displaying it).  Returns the number of affected sessions."
  (interactive "P")
  (let ((sessions (egfx-game-shell-active-sessions))
        (count 0))
    (dolist (sess sessions)
      (let ((buf (plist-get sess :buffer))
            (pause-fn (plist-get sess :pause-fn))
            (mute-fn (plist-get sess :mute-fn)))
        (when (buffer-live-p buf)
          (setq count (1+ count))
          (when (functionp pause-fn)
            (ignore-errors
              (with-current-buffer buf
                (funcall pause-fn))))
          (when (functionp mute-fn)
            (ignore-errors
              (with-current-buffer buf
                (funcall mute-fn t))))
          (egfx-game-shell-set-paused buf t)
          (when hide-buffers
            (let ((wins (get-buffer-window-list buf nil t)))
              (if wins
                  (dolist (win wins)
                    (when (and (window-live-p win)
                               (eq (window-buffer win) buf))
                      (with-selected-window win
                        (bury-buffer))))
                (bury-buffer buf)))))))
    (cond
     ((fboundp 'egfx-audio-set-global-mute)
      (ignore-errors (funcall 'egfx-audio-set-global-mute t)))
     ((fboundp 'egfx-audio-set-mute)
      (ignore-errors (egfx-audio-set-mute t t))))
    count))

(defun egfx-game-shell--button-face (face)
  "Ensure FACE spec for a header-line button carries a crisp subtle `:box'."
  (let ((box '(:line-width (-1 . -1) :color "#334155")))
    (cond
     ((null face)
      (list :box box))
     ((and (listp face) (keywordp (car face)))
      (if (plist-member face :box)
          face
        (append face (list :box box))))
     (t
      (list :inherit face :box box)))))

(defun egfx-game-shell-hl-button (label action &optional help-echo face)
  "Build clickable `header-line' button LABEL running ACTION.
Optional HELP-ECHO sets the tooltip and FACE customizes appearance.
LABEL and HELP-ECHO may be plain strings or bilingual plists for `egfx-game-t'."
  (let ((map (make-sparse-keymap))
        (text (or (egfx-game-t label) ""))
        (tip (and help-echo (egfx-game-t help-echo))))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win
                        (funcall action))))))
    (propertize text
                'face (egfx-game-shell--button-face face)
                'mouse-face 'highlight
                'pointer 'hand
                'help-echo tip
                'keymap map
                'local-map map)))

(defun egfx-game-shell-focus-indicator (focused-p &optional focus-fn)
  "Return bilingual clickable focus status badge for `header-line'.
When FOCUSED-P is non-nil, show green active indicator; otherwise show amber
click-to-play badge invoking FOCUS-FN."
  (if focused-p
      (propertize (egfx-game-t "● Active" "● 操控中")
                  'face '(:weight bold :foreground "#34d399")
                  'help-echo (egfx-game-t
                              "Game has keyboard focus (press ESC to return to Emacs)"
                              "键盘已接管游戏，按 ESC 返回 Emacs"))
    (let ((label (egfx-game-t "○ Click to play" "○ 点击操控"))
          (help (egfx-game-t
                 "Click canvas or press Enter to focus game (ESC returns to Emacs)"
                 "点击画面或按 Enter 切入游戏操控（按 ESC 返回 Emacs）"))
          (face '(:weight bold :foreground "#fbbf24")))
      (if (functionp focus-fn)
          (egfx-game-shell-hl-button label focus-fn help face)
        (propertize label 'face face 'help-echo help)))))

(defun egfx-game-shell-grab-focus (canvas &optional buffer)
  "Hand OS raw keyboard focus to live CANVAS for BUFFER (default current).
Attempts `egfx-grab-focus' immediately.  Only if a modal child-frame was just
closed and BUFFER remains live and selected, schedules one bounded 30 ms retry."
  (when (timerp egfx-game-shell--focus-retry-timer)
    (cancel-timer egfx-game-shell--focus-retry-timer)
    (setq egfx-game-shell--focus-retry-timer nil))
  (let ((buf (or buffer (current-buffer))))
    (when (and canvas (egfx-live-p canvas))
      (if (egfx-grab-focus canvas)
          t
        (when (and (not noninteractive)
                   (buffer-live-p buf)
                   (eq (window-buffer (selected-window)) buf)
                   (< (- (float-time) egfx-game-shell--modal-close-time) 0.5))
          (setq egfx-game-shell--focus-retry-timer
                (run-at-time
                 0.03 nil
                 (lambda (cv target-buf)
                   (setq egfx-game-shell--focus-retry-timer nil)
                   (when (and (buffer-live-p target-buf)
                              (eq (window-buffer (selected-window)) target-buf)
                              (egfx-live-p cv))
                     (egfx-grab-focus cv)))
                 canvas buf)))
        nil))))

(provide 'egfx-game-shell)
;;; egfx-game-shell.el ends here
