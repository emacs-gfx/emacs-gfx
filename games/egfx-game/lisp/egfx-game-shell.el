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
(declare-function egfx-audio-stop-all "egfx-audio" ())
(declare-function egfx-game-guide-visible-p "egfx-game-guide" ())
(declare-function egfx-game-guide-handle-gamepad "egfx-game-guide" (ev))
(declare-function egfx-game-guide-hide "egfx-game-guide" ())
(declare-function egfx-game--guide-return-to-game "egfx-game-guide" ())
(declare-function egfx-game--modal-hide "egfx-game-guide" (key &optional restore-parent))
(declare-function egfx-game-open-hub "egfx-game-guide" ())
(declare-function egfx-arcade-quit "ext:egfx-arcade" ())
(defvar egfx-game--guide-owner-buffer)
(defvar egfx-game--guide-parent-frame)
(defvar egfx-game--guide-auto-resume-buf)
(defvar egfx-game--guide-on-close)
(defvar egfx-game-hub-function)

(defcustom egfx-game-gamepad-confirm-style 'auto
  "UI menu confirm/back button convention for gamepads.
- `auto': detect Nintendo controllers (Joy-Con, Switch Pro) and use
  Nintendo convention (East/A confirm, South/B back); use Xbox/PS
  convention (South confirm, East back) for other controllers.
- `nintendo': always use East/A confirm and South/B back in menus.
- `xbox': always use South confirm and East back in menus.
Action gameplay bindings (e.g. jump on South/B) are preserved."
  :type '(choice (const :tag "Auto-detect Nintendo vs Xbox" auto)
                 (const :tag "Nintendo (A/East confirm, B/South back)" nintendo)
                 (const :tag "Xbox / PlayStation (South confirm, East back)" xbox))
  :group 'egfx-game)

(defconst egfx-game-shell--nintendo-name-re
  "joy-con\\|pro controller\\|nintendo\\|switch\\|snes\\|nes\\|famicom"
  "Case-insensitive regex matching Nintendo controller names.")

(defvar egfx-game-playtime-hook nil
  "Hook run with `(GAME-ID ELAPSED-SECONDS)' when a session flushes playtime.")

(defvar egfx-game-shell--sessions nil
  "Alist mapping live game buffers to session state plists.")

(defvar egfx-game-shell--modal-close-time 0.0
  "Timestamp (`float-time') of the most recent modal child-frame dismissal.")

(defvar egfx-game-shell--focus-retry-timer nil
  "Single bounded retry timer for `egfx-game-shell-grab-focus'.")

(defvar egfx-game-shell--gp-chords (make-hash-table :test #'eql)
  "Map from gamepad index to held Select/Start chord bitmask.")

(defvar egfx-game-shell--select-hold-timer nil
  "One-shot 0.4s timer opening the pause/exit menu when Select (`-') is held.")

(defconst egfx-game-shell--gp-button-codes
  '((0 . south) (1 . east) (2 . west) (3 . north)
    (4 . l1) (5 . r1) (6 . l2) (7 . r2)
    (8 . select) (9 . start) (10 . l3) (11 . r3)
    (12 . dpad-up) (13 . dpad-down) (14 . dpad-left) (15 . dpad-right)
    (16 . home))
  "Canonical L0 gamepad button codes mapped to symbols.")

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
      (propertize (egfx-game-t "● Active (ESC Menu)" "● 操控中 (ESC 菜单)")
                  'face '(:weight bold :foreground "#34d399")
                  'help-echo (egfx-game-t
                              "Game has keyboard focus (press ESC for pause/exit menu)"
                              "键盘已接管游戏，按 ESC 打开暂停/退出菜单"))
    (let ((label (egfx-game-t "○ Click to play (q Quit)" "○ 点击操控 (q 退出)"))
          (help (egfx-game-t
                 "Click canvas or press Enter to play, or press q to quit game"
                 "点击画面或按 Enter 继续游戏，按 q 彻底退出当前游戏"))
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

(defun egfx-game-gamepad-nintendo-p (&optional pad-id)
  "Return non-nil when UI menus should use Nintendo A/East-confirm convention.
Consults `egfx-game-gamepad-confirm-style' and, when `auto', inspects
connected `egfx-gamepads' (preferring PAD-ID when non-nil)."
  (pcase egfx-game-gamepad-confirm-style
    ('nintendo t)
    ('xbox nil)
    (_
     (let ((pads (and (fboundp 'egfx-gamepads)
                      (ignore-errors (egfx-gamepads))))
           (case-fold-search t))
       (when (and pads (listp pads))
         (let* ((target (or (and (integerp pad-id)
                                 (cl-find pad-id pads
                                          :key (lambda (p) (plist-get p :id))))
                            (car pads)))
                (name (and target (plist-get target :name))))
           (and (stringp name)
                (string-match-p egfx-game-shell--nintendo-name-re name)
                t)))))))

(defun egfx-game-gamepad-ui-role (button &optional pad-id)
  "Map gamepad BUTTON to UI role (`confirm', `back', or BUTTON) for PAD-ID."
  (let ((nintendo (egfx-game-gamepad-nintendo-p pad-id)))
    (pcase button
      ('east  (if nintendo 'confirm 'back))
      ('south (if nintendo 'back 'confirm))
      (_ button))))

(defun egfx-game-shell--gp-button (ev)
  "Extract canonical gamepad button symbol from event plist EV."
  (or (plist-get ev :button)
      (cdr (assq (plist-get ev :code) egfx-game-shell--gp-button-codes))))

(defun egfx-game-shell--cancel-select-timer ()
  "Cancel any pending long-press Select (`-') menu timer."
  (when (timerp egfx-game-shell--select-hold-timer)
    (cancel-timer egfx-game-shell--select-hold-timer)
    (setq egfx-game-shell--select-hold-timer nil)))

(defun egfx-game-shell--open-pause-menu (buffer &optional guide-fn)
  "Pause active session in BUFFER and open centered GUIDE-FN (or hub)."
  (egfx-game-shell--cancel-select-timer)
  (let* ((sess (and (buffer-live-p buffer)
                    (egfx-game-shell--get-session buffer)))
         (was-paused (and sess (plist-get sess :paused)))
         (auto-resume nil))
    (when (and sess (not was-paused))
      (when-let* ((pfn (plist-get sess :pause-fn)))
        (ignore-errors
          (with-current-buffer buffer
            (funcall pfn)))
        (egfx-game-shell-set-paused buffer t)
        (setq auto-resume buffer)))
    (if (and (functionp guide-fn) (buffer-live-p buffer))
        (progn
          (with-current-buffer buffer
            (funcall guide-fn))
          (when auto-resume
            (setq egfx-game--guide-auto-resume-buf auto-resume)))
      (when (fboundp 'egfx-game-open-hub)
        (egfx-game-open-hub)))))

(defun egfx-game-shell-quit (&optional exit-all)
  "Cleanly close and kill the current game buffer (and audio/threads).
When `*egfx-arcade*' is open and EXIT-ALL is nil, return to the Arcade hub.
When EXIT-ALL is non-nil (or Arcade is not open), close active games and
the Arcade hub and return directly to the user's previous Emacs buffer."
  (interactive "P")
  (egfx-game-shell--cancel-select-timer)
  (let* ((parent (and (boundp 'egfx-game--guide-parent-frame)
                      egfx-game--guide-parent-frame))
         (guide-owner (and (boundp 'egfx-game--guide-owner-buffer)
                           (buffer-live-p egfx-game--guide-owner-buffer)
                           egfx-game--guide-owner-buffer))
         (target (or (and guide-owner
                          (egfx-game-shell--get-session guide-owner)
                          guide-owner)
                     (current-buffer)))
         (arcade-buf (get-buffer "*egfx-arcade*"))
         (arcade-live (and arcade-buf (buffer-live-p arcade-buf))))
    (when (fboundp 'egfx-game-guide-hide)
      (let ((egfx-game--guide-on-close nil))
        (ignore-errors (egfx-game-guide-hide))))
    (when (fboundp 'egfx-game--modal-hide)
      (ignore-errors (egfx-game--modal-hide 'keys parent)))
    (when (and parent (frame-live-p parent))
      (select-frame parent))
    (when (and (buffer-live-p target)
               (not (eq target arcade-buf)))
      (kill-buffer target))
    (cond
     ((and exit-all arcade-live (fboundp 'egfx-arcade-quit))
      (egfx-arcade-quit))
     (exit-all
      (dolist (s (egfx-game-shell-active-sessions))
        (let ((b (plist-get s :buffer)))
          (when (buffer-live-p b)
            (kill-buffer b))))
      (when (and arcade-buf (buffer-live-p arcade-buf))
        (kill-buffer arcade-buf))
      (when (fboundp 'egfx-audio-stop-all)
        (ignore-errors (egfx-audio-stop-all))))
     (t
      (when (and (null (egfx-game-shell-active-sessions))
                 (fboundp 'egfx-audio-stop-all))
        (ignore-errors (egfx-audio-stop-all)))
      (when (and arcade-live (buffer-live-p arcade-buf)
                 (functionp egfx-game-hub-function))
        (funcall egfx-game-hub-function)))))
  t)

(defun egfx-game-shell-handle-gamepad (buffer ev &optional guide-fn instant-select)
  "Handle pause/exit menu triggers and modal routing for game BUFFER on EV.
Handles:
  - Unmodified keyboard `ESC' (`key-down' with `:key-sym \\='escape')
  - Gamepad `home', `select + start' (`-' + `+'), and `select' (`-', instant
    when INSTANT-SELECT is non-nil, or after a 0.4s hold otherwise)
  - All gamepad navigation while `*egfx-controls*' is open.
Return non-nil when EV was consumed by the shell/menu overlay."
  (let ((ty (plist-get ev :type)))
    (cond
     ;; Bare keyboard ESC while playing toggles the centered pause/exit modal.
     ((and (eq ty 'key-down)
           (eq (plist-get ev :key-sym) 'escape)
           (null (plist-get ev :modifiers))
           (not (plist-get ev :repeat)))
      (if (and (fboundp 'egfx-game-guide-visible-p)
               (egfx-game-guide-visible-p))
          (if (fboundp 'egfx-game--guide-return-to-game)
              (egfx-game--guide-return-to-game)
            (egfx-game-guide-hide))
        (egfx-game-shell--open-pause-menu buffer guide-fn))
      t)
     ((memq ty '(gamepad-button-down gamepad-button-up
                 gamepad-axis gamepad-disconnected))
      (let* ((pad (or (plist-get ev :pad) 0))
             (btn (and (memq ty '(gamepad-button-down gamepad-button-up))
                       (egfx-game-shell--gp-button ev)))
             (mask (gethash pad egfx-game-shell--gp-chords 0)))
        (cond
         ((eq ty 'gamepad-disconnected)
          (remhash pad egfx-game-shell--gp-chords)
          (egfx-game-shell--cancel-select-timer)
          (setq mask 0))
         ((eq ty 'gamepad-button-down)
          (when (eq btn 'select) (setq mask (logior mask 1)))
          (when (eq btn 'start)  (setq mask (logior mask 2)))
          (puthash pad mask egfx-game-shell--gp-chords))
         ((eq ty 'gamepad-button-up)
          (when (eq btn 'select)
            (setq mask (logand mask (lognot 1)))
            (egfx-game-shell--cancel-select-timer))
          (when (eq btn 'start)
            (setq mask (logand mask (lognot 2))))
          (puthash pad mask egfx-game-shell--gp-chords)))
        (let ((chord-trigger
               (and (eq ty 'gamepad-button-down)
                    (or (eq btn 'home)
                        (and instant-select (eq btn 'select))
                        (and (memq btn '(select start))
                             (= mask 3))))))
          (cond
           ((and (fboundp 'egfx-game-guide-visible-p)
                 (egfx-game-guide-visible-p))
            (egfx-game-shell--cancel-select-timer)
            (if (and chord-trigger (functionp egfx-game-hub-function))
                (egfx-game-open-hub)
              (when (fboundp 'egfx-game-guide-handle-gamepad)
                (egfx-game-guide-handle-gamepad ev)))
            t)
           (chord-trigger
            (egfx-game-shell--open-pause-menu buffer guide-fn)
            t)
           ((and (eq ty 'gamepad-button-down)
                 (eq btn 'select)
                 (not instant-select)
                 (not noninteractive))
            (egfx-game-shell--cancel-select-timer)
            (setq egfx-game-shell--select-hold-timer
                  (run-at-time
                   0.4 nil
                   (lambda (b gfn)
                     (setq egfx-game-shell--select-hold-timer nil)
                     (when (and (buffer-live-p b)
                                (not (and (fboundp 'egfx-game-guide-visible-p)
                                          (egfx-game-guide-visible-p))))
                       (egfx-game-shell--open-pause-menu b gfn)))
                   buffer guide-fn))
            nil)
           (t nil))))))))

(provide 'egfx-game-shell)
;;; egfx-game-shell.el ends here
