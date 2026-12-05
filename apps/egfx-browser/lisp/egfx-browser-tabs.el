;;; egfx-browser-tabs.el --- Tab lifecycle, undo-close, hibernation, and sessions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manages closed-tab recovery (`egfx-browser-undo-close'), tab duplication,
;; pinning, background WebView hibernation/suspension (manual and optional
;; idle auto-suspend), lazy-mounted named session persistence/restoration,
;; and the interactive `*Browser Tabs*' manager buffer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'tabulated-list)
(require 'egfx-browser-store)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--suspend-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser--toggle-pin-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser--open-restored-tab "egfx-browser-app" (entry background))
(declare-function egfx-browser--buffer-session-entry "egfx-browser-app" (buffer active-p))
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser-toggle-mute "egfx-browser-app" ())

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
  "Name of the interactive tab overview manager buffer.")

(defvar egfx-browser--closed-tabs nil
  "Stack of recently closed tab plists for `egfx-browser-undo-close'.")

(defvar egfx-browser--auto-suspend-timer nil
  "Optional periodic timer suspending idle hidden browser tabs.")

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

(defun egfx-browser--tabs-auto-suspend-tick ()
  "Suspend hidden non-pinned browser buffers idle beyond threshold."
  (when (and (numberp egfx-browser-auto-suspend-minutes)
             (> egfx-browser-auto-suspend-minutes 0)
             (fboundp 'egfx-browser--all-buffers))
    (let ((cutoff (- (float-time) (* (float egfx-browser-auto-suspend-minutes) 60.0))))
      (dolist (buf (egfx-browser--all-buffers))
        (when (and (buffer-live-p buf)
                   (not (get-buffer-window buf t)))
          (let ((st (ignore-errors (egfx-browser-state buf))))
            (when (and st
                       (plist-get st :live)
                       (not (plist-get st :pinned))
                       (not (plist-get st :playing-audio))
                       (< (or (plist-get st :last-active) (float-time)) cutoff))
              (egfx-browser--suspend-buffer buf))))))))

;; ---------------------------------------------------------------------------
;; Tab Overview Buffer (`*Browser Tabs*')
;; ---------------------------------------------------------------------------

(defun egfx-browser--tabs-status-label (st)
  "Build compact status badges for browser buffer state plist ST."
  (let ((parts nil))
    (push (cond
           ((plist-get st :suspended) (propertize "SUSP" 'face 'shadow))
           ((plist-get st :pending-load) (propertize "BG" 'face 'shadow))
           ((plist-get st :web-focused) (propertize "WEB" 'face 'success))
           (t "EMACS"))
          parts)
    (when (plist-get st :private)
      (push (propertize "PRIV" 'face 'font-lock-constant-face) parts))
    (let ((prof (plist-get st :profile)))
      (when (and (stringp prof) (not (string-empty-p prof)) (not (string= prof "default")))
        (push (propertize (concat "[" prof "]") 'face 'shadow) parts)))
    (when (plist-get st :pinned)
      (push (propertize "PIN" 'face 'warning) parts))
    (when (plist-get st :muted)
      (push (propertize "✕♪" 'face 'shadow) parts))
    (when (and (not (plist-get st :muted)) (plist-get st :playing-audio))
      (push (propertize "♪" 'face 'success) parts))
    (when (plist-get st :loading)
      (push (propertize "…" 'face 'warning) parts))
    (mapconcat #'identity (nreverse parts) " ")))

(defun egfx-browser--tabs-refresh-buffer ()
  "Refresh `*Browser Tabs*' if it is currently live."
  (when-let* ((buf (get-buffer egfx-browser--tabs-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-tabs-mode)
          (let* ((saved-id (tabulated-list-get-id))
                 (bufs (if (fboundp 'egfx-browser--all-buffers)
                           (egfx-browser--all-buffers)
                         nil)))
            (setq tabulated-list-entries
                  (mapcar
                   (lambda (b)
                     (let* ((st (ignore-errors (egfx-browser-state b)))
                            (ttl (or (plist-get st :title) ""))
                            (url (or (plist-get st :url) "")))
                       (list b (vector (egfx-browser--tabs-status-label st)
                                       (if (string-empty-p ttl) (buffer-name b) ttl)
                                       url))))
                   bufs))
            (tabulated-list-print t)
            (when saved-id
              (goto-char (point-min))
              (while (and (not (eobp))
                          (not (eq (tabulated-list-get-id) saved-id)))
                (forward-line 1)))))))))

(defvar egfx-browser-tabs-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'egfx-browser-tab-switch-at-point)
    (define-key map (kbd "o") #'egfx-browser-tab-switch-at-point)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "z") #'egfx-browser-tab-suspend-at-point)
    (define-key map (kbd "x") #'egfx-browser-tab-pin-at-point)
    (define-key map (kbd "m") #'egfx-browser-tab-mute-at-point)
    (define-key map (kbd "d") #'egfx-browser-tab-close-at-point)
    (define-key map (kbd "u") #'egfx-browser-undo-close)
    (define-key map (kbd "S") #'egfx-browser-session-save)
    (define-key map (kbd "R") #'egfx-browser-session-restore)
    map)
  "Keymap active in `egfx-browser-tabs-mode' buffers.")

(define-derived-mode egfx-browser-tabs-mode tabulated-list-mode "Browser-Tabs"
  "Major mode for inspecting, switching, pinning, and suspending browser tabs."
  (setq tabulated-list-format [("State" 18 t)
                               ("Title" 36 t)
                               ("URL" 0 t)])
  (setq tabulated-list-padding 2)
  (add-hook 'tabulated-list-revert-hook #'egfx-browser--tabs-refresh-buffer nil t)
  (tabulated-list-init-header))

;; ---------------------------------------------------------------------------
;; Public Tab & Session Commands
;; ---------------------------------------------------------------------------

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
  "Display the interactive `*Browser Tabs*' overview manager buffer."
  (interactive)
  (let ((buf (get-buffer-create egfx-browser--tabs-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-browser-tabs-mode)
        (egfx-browser-tabs-mode))
      (egfx-browser--tabs-refresh-buffer))
    (pop-to-buffer buf)
    buf))

(defun egfx-browser-switch-tab ()
  "Switch to an open `egfx-browser' buffer via `completing-read'."
  (interactive)
  (let ((bufs (egfx-browser--all-buffers)))
    (unless bufs
      (user-error "No open egfx-browser buffers"))
    (let ((table (make-hash-table :test #'equal))
          (cands nil))
      (dolist (b bufs)
        (let* ((st (ignore-errors (egfx-browser-state b)))
               (ttl (or (plist-get st :title) ""))
               (url (or (plist-get st :url) ""))
               (label (format "%s  %s" (if (string-empty-p ttl) (buffer-name b) ttl) url)))
          (puthash label b table)
          (push label cands)))
      (let* ((pick (completing-read "Switch browser tab: " (nreverse cands) nil t))
             (target (gethash pick table)))
        (when (buffer-live-p target)
          (switch-to-buffer target)
          target)))))

(defun egfx-browser-tab-switch-at-point ()
  "Switch to the browser buffer on the current line in `*Browser Tabs*'."
  (interactive)
  (let ((buf (tabulated-list-get-id)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (pop-to-buffer buf)))

(defun egfx-browser-tab-suspend-at-point ()
  "Suspend the browser tab on the current line in `*Browser Tabs*'."
  (interactive)
  (let ((buf (tabulated-list-get-id)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (egfx-browser-suspend buf)))

(defun egfx-browser-tab-pin-at-point ()
  "Toggle pinned state for the browser tab on the current line."
  (interactive)
  (let ((buf (tabulated-list-get-id)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (egfx-browser--toggle-pin-buffer buf)
    (egfx-browser--tabs-refresh-buffer)))

(defun egfx-browser-tab-mute-at-point ()
  "Toggle audio mute for the browser tab on the current line."
  (interactive)
  (let ((buf (tabulated-list-get-id)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (with-current-buffer buf
      (egfx-browser-toggle-mute))
    (egfx-browser--tabs-refresh-buffer)))

(defun egfx-browser-tab-close-at-point ()
  "Close the browser tab on the current line in `*Browser Tabs*'."
  (interactive)
  (let ((buf (tabulated-list-get-id)))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "No live browser tab on this line"))
    (kill-buffer buf)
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
         (cur (current-buffer))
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
     (list (if names
               (completing-read "Restore session: " names nil nil nil nil "default")
             "default"))))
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
     (list (completing-read "Delete session: " names nil t))))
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
