;;; egfx-mesh-inbox.el --- Unified multi-machine human-in-the-loop inbox -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Interrupt-driven Attention Inbox (`M-x egfx-mesh-inbox') aggregating every
;; task across all connected nodes (`local', `lightos', `windows') waiting on
;; human input:
;;   - CLI AI Agent `[y/n]' approval prompts (`y' approves remotely in 3 ms!)
;;   - CLI AI Agent capacity/rate-limit stalls (`c' sends continue)
;;   - CLI OAuth interactive URLs (`RET' opens 120 FPS browser on node network)
;;   - Browser SSO / 2FA QR gates (`RET' jumps straight to tab)
;;   - Page Watcher change alerts (`RET' opens changed page).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx-mesh-client)
(require 'egfx-mesh-term)

(declare-function egfx-mesh "egfx-mesh-hub" ())

(defcustom egfx-mesh-modeline-indicator t
  "When non-nil, show `[!Mesh:N]' in `global-mode-string' when tasks wait."
  :type 'boolean
  :group 'egfx-mesh)

(defvar egfx-mesh-inbox--badge-text ""
  "Live mode-line pill shown only when `count > 0'.")

(defvar egfx-mesh-inbox--cached-items nil
  "Latest attention items alist vector from `egfx-meshd'.")

(defun egfx-mesh-inbox--update-badge (snap)
  "Update global mode-line indicator from `inbox.list' SNAP."
  (let* ((items (append (alist-get 'items snap) nil))
         (cnt (length items))
         (blk (or (alist-get 'blocked_count snap) 0)))
    (setq egfx-mesh-inbox--cached-items items)
    (setq egfx-mesh-inbox--badge-text
          (if (and egfx-mesh-modeline-indicator (> cnt 0))
              (propertize (format " [!Mesh:%d%s] "
                                  cnt (if (> blk 0) " waiting" ""))
                          'face (if (> blk 0) 'warning 'font-lock-constant-face)
                          'help-echo "Tasks waiting in Mesh Inbox (M-x egfx-mesh-inbox)")
            ""))
    (when egfx-mesh-modeline-indicator
      (unless (boundp 'global-mode-string)
        (setq global-mode-string '("")))
      (unless (member '(:eval egfx-mesh-inbox--badge-text) global-mode-string)
        (setq global-mode-string
              (append global-mode-string '((:eval egfx-mesh-inbox--badge-text))))))
    (force-mode-line-update t)))

(defun egfx-mesh-inbox--on-event (topic data)
  "Refresh inbox badge automatically on relevant Mesh events."
  (cond
   ((equal topic "inbox.updated")
    (egfx-mesh-inbox--update-badge data)
    (when (get-buffer "*Mesh Inbox*")
      (egfx-mesh-inbox--render-buffer "*Mesh Inbox*" data)))
   ((member topic '("pty.attention" "pty.oauth" "activity.changed"
                    "activity.resolved" "watch.fired"))
    (when (egfx-mesh-connected-p)
      (egfx-mesh-rpc-async
       "inbox.list" nil
       (lambda (snap)
         (egfx-mesh-inbox--update-badge snap)
         (when (get-buffer "*Mesh Inbox*")
           (egfx-mesh-inbox--render-buffer "*Mesh Inbox*" snap))))))))

(add-hook 'egfx-mesh-event-hook #'egfx-mesh-inbox--on-event)

(defun egfx-mesh-inbox--item-at-point ()
  "Return the `AttentionItem' alist on the current line, or signal error."
  (or (get-text-property (line-beginning-position) 'egfx-mesh-item)
      (user-error "No attention item on this line")))

(defun egfx-mesh-inbox--render-buffer (buf-or-name snap)
  "Render `inbox.list' SNAP into `*Mesh Inbox*' BUF-OR-NAME."
  (let ((buf (get-buffer-create buf-or-name))
        (items (append (alist-get 'items snap) nil)))
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (line-no (line-number-at-pos)))
        (erase-buffer)
        (egfx-mesh-inbox-mode)
        (insert (propertize
                 (format "Mesh Attention Inbox  [%d item%s · RET visit · y approve · n reject · c continue · d dismiss]\n"
                         (length items) (if (= (length items) 1) "" "s"))
                 'face 'bold))
        (insert (make-string 90 ?=) "\n")
        (if (null items)
            (insert (propertize "  All clear — every local & remote task is running smoothly.\n"
                                'face 'shadow))
          (dolist (it items)
            (let* ((start (point))
                   (sev (or (alist-get 'severity it) "alert"))
                   (surf (upcase (or (alist-get 'surface it) "TASK")))
                   (kind (or (alist-get 'kind it) ""))
                   (ttl (or (alist-get 'title it) ""))
                   (sum (or (alist-get 'summary it) ""))
                   (pill-face (if (equal sev "blocked") 'warning 'font-lock-keyword-face)))
              (insert (propertize (format "[%-5s %-8s] " surf kind) 'face pill-face)
                      (propertize (format "%-26s " ttl) 'face 'bold)
                      sum "\n")
              (put-text-property start (1- (point)) 'egfx-mesh-item it))))
        (goto-char (point-min))
        (forward-line (max 2 (1- line-no)))))
    buf))

(defun egfx-mesh-inbox-refresh ()
  "Fetch latest `inbox.list' snapshot and refresh `*Mesh Inbox*'."
  (interactive)
  (let ((snap (egfx-mesh-rpc-sync "inbox.list" nil 5.0)))
    (egfx-mesh-inbox--update-badge snap)
    (when (get-buffer "*Mesh Inbox*")
      (egfx-mesh-inbox--render-buffer "*Mesh Inbox*" snap))
    snap))

(defun egfx-mesh-inbox--act (action-name msg)
  "Perform ACTION-NAME on the item at point and print MSG."
  (let* ((it (egfx-mesh-inbox--item-at-point))
         (id (alist-get 'item_id it))
         (snap (egfx-mesh-rpc-sync
                "inbox.act"
                `(("item_id" . ,id) ("action" . ,action-name))
                6.0)))
    (egfx-mesh-inbox--update-badge snap)
    (when (get-buffer "*Mesh Inbox*")
      (egfx-mesh-inbox--render-buffer "*Mesh Inbox*" snap))
    (message "%s: %s" msg (or (alist-get 'title it) id))
    snap))

(defun egfx-mesh-inbox-approve ()
  "Send `y' approval to the blocked local/remote AI Agent PTY at point."
  (interactive)
  (egfx-mesh-inbox--act "approve_yes" "Approved [y]"))

(defun egfx-mesh-inbox-reject ()
  "Send `n' rejection to the blocked local/remote AI Agent PTY at point."
  (interactive)
  (egfx-mesh-inbox--act "approve_no" "Rejected [n]"))

(defun egfx-mesh-inbox-continue ()
  "Resume a capacity-interrupted AI Agent PTY at point."
  (interactive)
  (egfx-mesh-inbox--act "continue" "Sent continue"))

(defun egfx-mesh-inbox-dismiss ()
  "Dismiss or mark resolved the attention item at point."
  (interactive)
  (egfx-mesh-inbox--act "resolve" "Resolved"))

(defun egfx-mesh-inbox-visit ()
  "Jump straight to the blocked terminal, OAuth URL, or browser tab at point."
  (interactive)
  (let* ((it (egfx-mesh-inbox--item-at-point))
         (surf (alist-get 'surface it))
         (node (or (alist-get 'node it) "local"))
         (tid (alist-get 'target_id it))
         (kind (alist-get 'kind it))
         (oauth (alist-get 'oauth_url it))
         (url (alist-get 'url it)))
    (cond
     ((and (equal surf "pty") (equal kind "oauth")
           (stringp oauth) (not (string-empty-p oauth)))
      (funcall egfx-mesh-open-url-function oauth node))
     ((equal surf "pty")
      (egfx-mesh--open-pty-buffer node tid nil nil nil t))
     ((equal surf "web")
      (unless (functionp egfx-mesh-focus-tab-function)
        (require 'egfx-browser nil t))
      (if (functionp egfx-mesh-focus-tab-function)
          (funcall egfx-mesh-focus-tab-function
                   tid (alist-get 'session_id it) url)
        (when (and (stringp url) (not (string-empty-p url)))
          (funcall egfx-mesh-open-url-function url node))))
     (t
      (when (and (stringp url) (not (string-empty-p url)))
        (funcall egfx-mesh-open-url-function url node))))))

(defvar egfx-mesh-inbox-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "RET") #'egfx-mesh-inbox-visit)
    (define-key map (kbd "y") #'egfx-mesh-inbox-approve)
    (define-key map (kbd "n") #'egfx-mesh-inbox-reject)
    (define-key map (kbd "c") #'egfx-mesh-inbox-continue)
    (define-key map (kbd "d") #'egfx-mesh-inbox-dismiss)
    (define-key map (kbd "g") #'egfx-mesh-inbox-refresh)
    (define-key map (kbd "m") #'egfx-mesh)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    map)
  "Keymap active in `egfx-mesh-inbox-mode' buffers.")

(define-derived-mode egfx-mesh-inbox-mode special-mode "Mesh-Inbox"
  "Major mode for triaging multi-machine AI Agent and browser attention items."
  (setq truncate-lines t))

;;;###autoload
(defun egfx-mesh-inbox ()
  "Open the unified multi-machine Attention Inbox (`*Mesh Inbox*')."
  (interactive)
  (let* ((snap (egfx-mesh-inbox-refresh))
         (buf (egfx-mesh-inbox--render-buffer "*Mesh Inbox*" snap)))
    (pop-to-buffer buf)
    buf))

;;;###autoload
(defun egfx-mesh-inbox-next ()
  "Jump immediately to the top waiting task across all connected Mesh nodes."
  (interactive)
  (let* ((snap (egfx-mesh-inbox-refresh))
         (first-it (car (append (alist-get 'items snap) nil))))
    (if (null first-it)
        (message "Mesh Inbox: all tasks running smoothly (0 waiting)")
      (let ((surf (alist-get 'surface first-it))
            (node (or (alist-get 'node first-it) "local"))
            (tid (alist-get 'target_id first-it))
            (oauth (alist-get 'oauth_url first-it))
            (url (alist-get 'url first-it)))
        (cond
         ((and (equal surf "pty") (stringp oauth) (not (string-empty-p oauth)))
          (funcall egfx-mesh-open-url-function oauth node))
         ((equal surf "pty")
          (egfx-mesh--open-pty-buffer node tid nil nil nil t))
         ((and (equal surf "web")
               (progn
                 (unless (functionp egfx-mesh-focus-tab-function)
                   (require 'egfx-browser nil t))
                 (functionp egfx-mesh-focus-tab-function)))
          (funcall egfx-mesh-focus-tab-function
                   tid (alist-get 'session_id first-it) url))
         ((and (stringp url) (not (string-empty-p url)))
          (funcall egfx-mesh-open-url-function url node)))))))

(provide 'egfx-mesh-inbox)
;;; egfx-mesh-inbox.el ends here
