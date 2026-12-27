;;; egaf-telegram-emacs.el --- Programmable Elisp API & Emacs bridges for egaf-telegram -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Programmable Elisp domain API and Emacs ecosystem integration for
;; `egaf-telegram':
;; - Headless-capable background instance resolution (`egaf-telegram-app').
;; - Centered EGAF GPU Chat Omnibox (`egaf-telegram-search'), centered EGAF GPU
;;   Command & Help Palette (`egaf-telegram-dispatch' / `?').
;; - Native Emacs conversation text projection (`egaf-telegram-chat-buffer' /
;;   `E' where `RET' jumps & replies and `O' inserts Org links).
;; - `org-mode' `tg:' chat & message deep links, `bookmark.el' support, and
;;   `egaf-telegram-mode-line-mode' live unread counter.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-telegram-api)
(require 'egaf-telegram-ui)

(declare-function egaf-telegram "egaf-telegram" ())
(declare-function egaf-telegram-sidebar "egaf-telegram" ())
(declare-function org-link-set-parameters "ol" (type &rest parameters))

(defcustom egaf-telegram-mode-line-max-width 28
  "Maximum character width of the `egaf-telegram-mode-line-mode' indicator."
  :type 'integer
  :group 'egaf-telegram)

(defvar egaf-telegram--mode-line-string ""
  "Cached mode-line unread badge for `egaf-telegram-mode-line-mode'.")
(put 'egaf-telegram--mode-line-string 'risky-local-variable t)

(defvar egaf-telegram--quitting nil
  "Non-nil while `egaf-telegram-quit' is tearing down buffers and workers.")

(defvar-keymap egaf-telegram-map
  :doc "User-customizable sparse keymap for `egaf-telegram' buffers.
Bindings added here via `keymap-set' take precedence over built-in shortcuts."
  "?" #'egaf-telegram-dispatch
  "E" #'egaf-telegram-chat-buffer
  "O" #'egaf-telegram-org-insert-link
  "R" #'egaf-telegram-mark-read
  "Q" #'egaf-telegram-quit)

;;;; Instance Resolution & Pure-Data Queries

(defun egaf-telegram-app (&optional ensure)
  "Return live `egaf-telegram' `egaf-app' instance, or nil when inactive.
When ENSURE is `'gui' or `:gui', opens or focuses the GUI workstation.
When ENSURE is any other non-nil value (such as t), silently starts
`egaf-telegram' headlessly if not already running."
  (let ((active (or (egaf-app-find 'egaf-telegram)
                    (egaf-app-find 'egaf-telegram-sidebar))))
    (cond
     ((memq ensure '(gui :gui))
      (egaf-app-ensure 'egaf-telegram))
     (active
      active)
     (ensure
      (egaf-app-ensure 'egaf-telegram :headless t))
     (t nil))))

(defun egaf-telegram--client (app)
  "Return `egaf-telegram-client' attached to APP."
  (and app (egaf-untracked (egaf-get app :client))))

(defun egaf-telegram--truncate (str max-len)
  "Truncate STR cleanly to MAX-LEN characters with ellipsis."
  (let ((s (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " (or str "")))))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (1- max-len))) "…"))))

(defun egaf-telegram-current-chat (&optional app)
  "Return pure-data plist snapshot of active Telegram chat, or nil."
  (when-let* ((a (or app (egaf-telegram-app nil)))
              (ch (egaf-untracked (egaf-get a :active-chat))))
    (copy-sequence ch)))

(defun egaf-telegram-unread-chats (&optional app)
  "Return list of chat plists currently holding unread messages."
  (when-let* ((a (or app (egaf-telegram-app t))))
    (cl-remove-if-not
     (lambda (c)
       (or (> (or (plist-get c :unread_count) 0) 0)
           (egaf-telegram-api--json-bool (plist-get c :is_marked_unread))))
     (egaf-untracked (egaf-get a :chats)))))

(defun egaf-telegram-messages (&optional app)
  "Return list of loaded message plists in the active conversation."
  (when-let* ((a (or app (egaf-telegram-app nil))))
    (copy-sequence (egaf-untracked (egaf-get a :messages)))))

;;;; Interactive Commands & Centered GPU Chat Search Omnibox

(defun egaf-telegram-search (&optional initial-query)
  "Open centered EGAF GPU Telegram Chat Switcher Omnibox with INITIAL-QUERY."
  (interactive)
  (let* ((app (egaf-telegram-app 'gui))
         (cl (egaf-telegram--client app))
         (seed (egaf-untracked (egaf-get app :chats))))
    (egaf-ui-omnibox-open
     :name 'egaf-telegram-omnibox
     :host-app app
     :initial-query (or initial-query "")
     :items seed
     :placeholder "Jump to Telegram chat, @username, group, or channel…"
     :empty-text "No matching Telegram conversations"
     :item-height 40.0
     :width 620 :height 420
     :query-fn
     (lambda (q done)
       (let ((trimmed (string-trim (or q ""))))
         (if (string-empty-p trimmed)
             (funcall done (egaf-untracked (egaf-get app :chats)))
           (egaf-telegram-api-call
            cl "search_chats" (list :query trimmed)
            (lambda (ok data _err)
              (funcall done (if ok (plist-get data :chats) nil)))))))
     :render-item
     (lambda (ch selected-p st)
       (let ((title (or (plist-get ch :title) "Chat"))
             (sub (or (plist-get ch :last_preview) (plist-get ch :subtitle) ""))
             (unread (or (plist-get ch :unread_count) 0)))
         (egaf-hstack
          :width 'fill :height 38.0 :padding '(0 10) :gap 10.0 :radius 7.0
          :align 'center :overflow 'hidden
          :bg (when selected-p (egaf-style-get st :surface-active))
          (egaf-telegram-ui--avatar
           (plist-get ch :id) title (plist-get ch :avatar) 26.0 st
           (egaf-telegram-api--json-bool (plist-get ch :is_saved)))
          (egaf-text title :size 13.0 :weight 'semibold :flex-shrink 0.0
                     :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-text sub :flex 1.0 :size 12.0
                     :color (egaf-style-get st :text-muted) :max-lines 1 :ellipsis t)
          (when (> unread 0)
            (egaf-ui-badge (number-to-string unread) :variant 'accent :size 'xs :style st)))))
     :on-select
     (lambda (ch)
       (when (and ch (plist-get ch :id))
         (egaf-set app :tab 'chats)
         (egaf-telegram-api-select-chat cl app (plist-get ch :id)))))))

(defun egaf-telegram-send-message (chat-id text)
  "Send TEXT to Telegram CHAT-ID asynchronously."
  (interactive
   (let* ((a (egaf-telegram-app t))
          (cur (and a (egaf-untracked (egaf-get a :active-chat-id))))
          (cid (if cur cur (read-number "Telegram Chat ID: ")))
          (msg (read-string "Telegram Message: ")))
     (list cid msg)))
  (let* ((a (egaf-telegram-app t))
         (cl (egaf-telegram--client a)))
    (egaf-telegram-api-call
     cl "send_text"
     (list :chat_id chat-id :text text :parse_markdown t)
     (lambda (ok _data err)
       (if ok
           (message "Telegram message sent to %s" chat-id)
         (message "Telegram send failed: %s" (or err "error")))))))

(defun egaf-telegram-mark-read ()
  "Send explicit read receipt (`viewMessages') for the active conversation."
  (interactive)
  (when-let* ((a (egaf-telegram-app nil))
              (cid (egaf-untracked (egaf-get a :active-chat-id)))
              (cl (egaf-telegram--client a)))
    (egaf-telegram-api-call
     cl "mark_read" (list :chat_id cid)
     (lambda (ok _d _e)
       (when ok
         (egaf-set a :chats
                   (mapcar (lambda (c)
                             (if (eql (plist-get c :id) cid)
                                 (let ((cp (copy-sequence c)))
                                   (plist-put cp :unread_count 0)
                                   (plist-put cp :is_marked_unread nil)
                                   cp)
                               c))
                           (egaf-untracked (egaf-get a :chats))))
         (egaf-telegram-api-notify a "Marked conversation as read" 'success 1.5))))))

(defun egaf-telegram-quit ()
  "Stop TDLib worker, video/voice players, and close `egaf-telegram' buffers."
  (interactive)
  (let ((egaf-telegram--quitting t))
    (when (bound-and-true-p egaf-telegram-mode-line-mode)
      (egaf-telegram-mode-line-mode -1))
    (dolist (sym '(egaf-telegram egaf-telegram-sidebar))
      (when-let* ((a (egaf-app-find sym)))
        (let ((cl (egaf-telegram--client a))
              (buf (egaf-app-buffer a)))
          (egaf-telegram-api-stop cl)
          (egaf-unmount a)
          (when (buffer-live-p buf)
            (kill-buffer buf)))))
    (message "Closed egaf-telegram and stopped TDLib worker")))

;;;; Native Emacs Chat Text Buffer, Org `tg:` Links & Mode-Line

(defun egaf-telegram-chat-buffer ()
  "Project active Telegram chat into a native Emacs buffer (`RET' replies)."
  (interactive)
  (let* ((a (egaf-telegram-app nil))
         (chat (and a (egaf-untracked (egaf-get a :active-chat))))
         (msgs (and a (egaf-untracked (egaf-get a :messages)))))
    (if (null chat)
        (message "No active Telegram conversation selected")
      (let* ((title (or (plist-get chat :title) "Chat"))
             (km (make-sparse-keymap))
             (body
              (concat
               (propertize (format "Telegram · %s\n" title) 'face 'bold)
               (propertize (format "%s · %d loaded messages\n"
                                   (or (plist-get chat :subtitle) "")
                                   (length msgs))
                           'face 'shadow)
               (make-string 64 ?─) "\n\n"
               (mapconcat
                (lambda (m)
                  (let* ((out-p (egaf-telegram-api--json-bool (plist-get m :is_outgoing)))
                         (sender (if out-p "You" (or (plist-get m :sender_name) "Peer")))
                         (ts (egaf-telegram-api-format-clock (plist-get m :date)))
                         (txt (or (plist-get (plist-get m :content) :text)
                                  (plist-get m :preview) ""))
                         (line (format "[%s] %s: %s" ts sender txt)))
                    (propertize line 'egaf-tg-msg m)))
                msgs "\n\n")
               "\n")))
        (keymap-set km "RET"
                    (lambda ()
                      (interactive)
                      (when-let* ((m (get-text-property (point) 'egaf-tg-msg))
                                  (gui (egaf-telegram-app 'gui)))
                        (egaf-batch
                          (egaf-set gui :selected-msg-id (plist-get m :id))
                          (egaf-set gui :reply-to m))
                        (egaf-focus gui 'tg-composer-input))))
        (keymap-set km "O"
                    (lambda ()
                      (interactive)
                      (let ((m (get-text-property (point) 'egaf-tg-msg)))
                        (egaf-telegram-org-insert-link m))))
        (egaf-open-text-view
         (format "*Telegram Chat: %s*" title)
         body
         :keymap km
         :header-line "Telegram Buffer View · RET Reply in GUI · O Copy/Insert Org Link · q Quit")))))

(defun egaf-telegram-org-insert-link (&optional msg)
  "Insert or copy an Org `[[tg:chat:<cid>/msg:<mid>][...]]' link for MSG."
  (interactive)
  (let* ((a (egaf-telegram-app nil))
         (chat (and a (egaf-untracked (egaf-get a :active-chat))))
         (cid (or (and msg (plist-get msg :chat_id))
                  (and chat (plist-get chat :id))))
         (sel-id (and a (egaf-untracked (egaf-get a :selected-msg-id))))
         (target-m (or msg
                       (and sel-id
                            (cl-find sel-id (egaf-untracked (egaf-get a :messages))
                                     :key (lambda (m) (plist-get m :id)) :test #'eql))
                       (car (last (and a (egaf-untracked (egaf-get a :messages))))))))
    (if (null cid)
        (user-error "No active Telegram chat to link")
      (let* ((mid (and target-m (plist-get target-m :id)))
             (title (or (and chat (plist-get chat :title)) "Telegram"))
             (snippet (and target-m (egaf-telegram--truncate (plist-get target-m :preview) 32)))
             (target (if mid
                         (format "tg:chat:%s/msg:%s" cid mid)
                       (format "tg:chat:%s" cid)))
             (desc (if (and snippet (not (string-empty-p snippet)))
                       (format "Telegram · %s: %s" title snippet)
                     (format "Telegram · %s" title)))
             (org-link (format "[[%s][%s]]" target desc)))
        (if (or buffer-read-only (derived-mode-p 'egaf-mode))
            (progn
              (kill-new org-link)
              (when a
                (egaf-telegram-api-notify a "Copied Org tg: link to kill-ring" 'success 1.8))
              (message "Copied Org link: %s" org-link))
          (insert org-link))))))

(defun egaf-telegram-org-open-link (path)
  "Follow an Org `tg:' link PATH (`chat:<cid>' or `chat:<cid>/msg:<mid>')."
  (if (not (string-match "\\`\\(?:chat:\\)?\\(-?[0-9]+\\)\\(?:/msg:\\([0-9]+\\)\\)?" path))
      (user-error "Invalid Telegram Org link: %s" path)
    (let* ((cid (string-to-number (match-string 1 path)))
           (mid (and (match-string 2 path) (string-to-number (match-string 2 path))))
           (app (egaf-telegram-app 'gui))
           (cl (egaf-telegram--client app)))
      (egaf-set app :tab 'chats)
      (egaf-telegram-api-select-chat cl app cid)
      (when mid
        (run-at-time
         0.25 nil
         (lambda ()
           (when (egaf-live-p app)
             (egaf-set app :selected-msg-id mid)
             (egaf-scroll-into-view
              app 'tg-msg-scroll (intern (format "tg-msg-%s" mid)) 24.0 t))))))))

(with-eval-after-load 'ol
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters "tg" :follow #'egaf-telegram-org-open-link)))

(defun egaf-telegram--refresh-mode-line (&optional app)
  "Recompute `egaf-telegram--mode-line-string' from live unread state."
  (let* ((a (or app (egaf-telegram-app nil)))
         (unread (or (and a (egaf-untracked (egaf-get a :main-unread))) 0)))
    (if (<= unread 0)
        (setq egaf-telegram--mode-line-string "")
      (let ((km (make-sparse-keymap))
            (raw (format " ✈ %d " unread)))
        (keymap-set km "<mode-line> <mouse-1>" #'egaf-telegram)
        (keymap-set km "<mode-line> <mouse-3>" #'egaf-telegram-search)
        (setq egaf-telegram--mode-line-string
              (propertize (egaf-telegram--truncate raw egaf-telegram-mode-line-max-width)
                          'mouse-face 'mode-line-highlight
                          'help-echo "Left-click: Open Telegram · Right-click: Jump to Chat"
                          'local-map km))))
    (force-mode-line-update t)))

(define-minor-mode egaf-telegram-mode-line-mode
  "Toggle live unread Telegram badge in `global-mode-string'."
  :global t
  :require 'egaf-telegram-emacs
  :group 'egaf-telegram
  (if egaf-telegram-mode-line-mode
      (progn
        (or global-mode-string (setq global-mode-string '("")))
        (unless (memq 'egaf-telegram--mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(egaf-telegram--mode-line-string))))
        (add-hook 'egaf-telegram-state-change-hook #'egaf-telegram--refresh-mode-line)
        (egaf-telegram--refresh-mode-line (egaf-telegram-app t)))
    (remove-hook 'egaf-telegram-state-change-hook #'egaf-telegram--refresh-mode-line)
    (setq global-mode-string (delq 'egaf-telegram--mode-line-string global-mode-string)
          egaf-telegram--mode-line-string "")
    (force-mode-line-update t)))

;;;; Bookmarks, Programmable Actions/Queries & Centered GPU Command Palette (`?`)

(defun egaf-telegram--bookmark-make (app)
  "Construct native Emacs `bookmark.el' record for APP."
  (let ((chat (egaf-untracked (egaf-get app :active-chat)))
        (tid (or (egaf-untracked (egaf-get app :active-topic-id)) 0)))
    (cons (format "Telegram: %s" (or (and chat (plist-get chat :title)) "Chats"))
          (list (cons 'chat-id (and chat (plist-get chat :id)))
                (cons 'topic-id tid)
                (cons 'folder (egaf-untracked (egaf-get app :active-folder)))))))

(defun egaf-telegram--bookmark-jump (app rec)
  "Restore `egaf-telegram' APP state from Emacs bookmark REC."
  (let ((cl (egaf-telegram--client app))
        (folder (alist-get 'folder rec))
        (cid (alist-get 'chat-id rec))
        (tid (alist-get 'topic-id rec)))
    (when folder
      (egaf-telegram-api-load-chats cl app folder))
    (when cid
      (egaf-telegram-api-select-chat cl app cid tid))))

(defun egaf-telegram--step-chat (app delta)
  "Move active selection in APP's chat list by DELTA rows."
  (let* ((chats (egaf-untracked (egaf-get app :chats)))
         (n (length chats)))
    (when (> n 0)
      (let* ((cur (egaf-untracked (egaf-get app :active-chat-id)))
             (idx (or (cl-position cur chats :test #'eql
                                   :key (lambda (c) (plist-get c :id)))
                      0))
             (nxt (nth (mod (+ idx delta) n) chats)))
        (when nxt
          (egaf-telegram-api-select-chat
           (egaf-telegram--client app) app (plist-get nxt :id)))))))

(defun egaf-telegram--selected-or-last-message (app &optional own-only media-only)
  "Return currently selected message (or latest matching message) in APP."
  (let ((sel-id (egaf-untracked (egaf-get app :selected-msg-id)))
        (msgs (egaf-untracked (egaf-get app :messages))))
    (cl-labels ((ok-p (m)
                  (let ((k (plist-get (plist-get m :content) :kind)))
                    (and (or (not own-only)
                             (and (egaf-telegram-api--json-bool (plist-get m :is_outgoing))
                                  (equal k "text")))
                         (or (not media-only)
                             (member k '("photo" "video" "animation" "video_note" "album")))))))
      (or (and sel-id
               (cl-find-if (lambda (m)
                             (and (eql (plist-get m :id) sel-id) (ok-p m)))
                           msgs))
          (car (last (cl-remove-if-not #'ok-p msgs)))))))

(defun egaf-telegram--actions ()
  "Return declarative `:actions' catalog for `egaf-telegram'."
  (list
   (list :search (lambda (_a) (egaf-telegram-search))
         :doc "Open centered GPU Telegram Chat Switcher Omnibox" :keys "C-c j")
   (list :next-unread
         (lambda (a) (egaf-telegram-api-next-unread-chat (egaf-telegram--client a) a))
         :doc "Jump directly to the next unread conversation" :keys "u")
   (list :focus-composer (lambda (a) (egaf-focus a 'tg-composer-input))
         :doc "Focus message composer input" :keys "c")
   (list :open-media
         (lambda (a)
           (if (egaf-untracked (egaf-get a :media-open))
               (egaf-telegram-api-close-media-viewer a)
             (when-let* ((m (egaf-telegram--selected-or-last-message a nil t)))
               (egaf-telegram-api-open-media-viewer (egaf-telegram--client a) a m 0))))
         :doc "Open Fullscreen Cinema Media Gallery & Video Player" :keys "V")
   (list :reply
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-batch
               (egaf-set a :editing-msg nil)
               (egaf-set a :reply-to m))
             (egaf-focus a 'tg-composer-input)))
         :doc "Reply to selected or latest message" :keys "r")
   (list :edit-last
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a t)))
             (egaf-batch
               (egaf-set a :reply-to nil)
               (egaf-set a :editing-msg m)
               (egaf-set a :draft (or (plist-get (plist-get m :content) :text) "")))
             (egaf-focus a 'tg-composer-input)))
         :doc "Edit selected or latest outgoing text message" :keys "e")
   (list :forward
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-set a :forward-msg m)))
         :doc "Forward selected or latest message" :keys "f")
   (list :save-message
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-save-to-saved-messages (egaf-telegram--client a) a m)))
         :doc "Save selected or latest message to Saved Messages" :keys "B")
   (list :mark-message
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-toggle-mark-message a (plist-get m :id))))
         :doc "Toggle multi-message selection mark" :keys "m")
   (list :copy-link
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-copy-message-link (egaf-telegram--client a) a m)))
         :doc "Copy official t.me message link" :keys "L")
   (list :create-poll
         (lambda (a)
           (egaf-batch
             (egaf-set a :poll-question "")
             (egaf-set a :poll-opt-1 "")
             (egaf-set a :poll-opt-2 "")
             (egaf-set a :poll-modal-open t)))
         :doc "Open Create Poll modal" :keys "P")
   (list :paste-image
         (lambda (a)
           (egaf-telegram-api-paste-clipboard-image (egaf-telegram--client a) a))
         :doc "Send PNG screenshot from system clipboard" :keys "C-c C-v")
   (list :react-thumbs
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-toggle-reaction (egaf-telegram--client a) a m "👍")))
         :doc "Toggle 👍 reaction on selected or latest message" :keys "+")
   (list :prev-chat (lambda (a) (egaf-telegram--step-chat a -1))
         :doc "Switch to previous conversation in folder" :keys "[")
   (list :next-chat (lambda (a) (egaf-telegram--step-chat a 1))
         :doc "Switch to next conversation in folder" :keys "]")
   (list :folder
         (lambda (a spec)
           (egaf-set a :tab 'chats)
           (egaf-telegram-api-load-chats (egaf-telegram--client a) a spec))
         :doc "Switch active Telegram Chat Folder")
   (list :toggle-info
         (lambda (a)
           (let ((next (not (egaf-untracked (egaf-get a :info-open)))))
             (egaf-set a :info-open next)
             (egaf-telegram-api-save-settings a)
             (when next
               (egaf-telegram-api-load-chat-info (egaf-telegram--client a) a))))
         :doc "Toggle Right Chat Info & Shared Media Pane" :keys "i")
   (list :toggle-chat-search
         (lambda (a)
           (let ((next (not (egaf-untracked (egaf-get a :chat-search-open)))))
             (egaf-set a :chat-search-open next)
             (when next (egaf-focus a 'tg-in-chat-search))))
         :doc "Toggle In-Conversation Message Search" :keys "C-c s")
   (list :toggle-stealth
         (lambda (a)
           (egaf-update a :auto-read #'not)
           (egaf-telegram-api-save-settings a)
           (egaf-telegram-api-notify
            a (if (egaf-untracked (egaf-get a :auto-read))
                  "Auto Read Receipts Enabled"
                "Stealth Ghost Read Enabled")
            'info 1.8))
         :doc "Toggle Automatic Read Receipts vs Stealth Ghost Read" :keys "G")
   (list :toggle-settings
         (lambda (a)
           (egaf-update a :settings-modal-open #'not))
         :doc "Open or close centered Telegram Settings modal" :keys "S")
   (list :cycle-theme #'egaf-telegram-ui-cycle-theme
         :doc "Cycle Emacs Host / Telegram Night / Telegram Day theme" :keys "t")
   (list :cycle-font #'egaf-telegram-ui-cycle-font
         :doc "Cycle CJK × Latin typography preset" :keys "F")
   (list :voice-play-pause
         (lambda (a)
           (let ((cl (egaf-telegram--client a)))
             (if (egaf-untracked (egaf-get a :media-open))
                 (egaf-telegram-api-video-toggle-play cl a)
               (let ((vm (or (egaf-untracked (egaf-get a :voice-msg))
                             (cl-find-if (lambda (m)
                                           (member (plist-get (plist-get m :content) :kind)
                                                   '("voice" "audio")))
                                         (reverse (egaf-untracked (egaf-get a :messages)))))))
                 (when vm
                   (egaf-telegram-api-toggle-voice cl a vm))))))
         :doc "Play or pause active video or voice note" :keys "SPC")
   (list :voice-speed
         (lambda (a)
           (let ((cl (egaf-telegram--client a)))
             (if (egaf-untracked (egaf-get a :media-open))
                 (egaf-telegram-api-video-cycle-speed cl a)
               (egaf-telegram-api-cycle-voice-speed cl a))))
         :doc "Cycle video/voice playback speed (1.0x..2.0x)" :keys "v")
   (list :chat-buffer (lambda (_a) (egaf-telegram-chat-buffer))
         :doc "Project conversation into native Emacs buffer")
   (list :org-link (lambda (_a) (egaf-telegram-org-insert-link))
         :doc "Copy or insert Org `tg:' link to active message")))

(defun egaf-telegram--queries ()
  "Return declarative `:queries' catalog for `egaf-telegram'."
  (list
   (list :summary
         (lambda (a)
           (let ((ch (egaf-untracked (egaf-get a :active-chat))))
             (list :auth-state (egaf-untracked (egaf-get a :auth-state))
                   :demo-mode (egaf-untracked (egaf-get a :demo-mode))
                   :folder (egaf-untracked (egaf-get a :active-folder))
                   :chat-id (and ch (plist-get ch :id))
                   :chat-title (and ch (plist-get ch :title))
                   :main-unread (egaf-untracked (egaf-get a :main-unread))
                   :message-count (length (egaf-untracked (egaf-get a :messages)))
                   :media-open (egaf-untracked (egaf-get a :media-open))
                   :auto-read (egaf-untracked (egaf-get a :auto-read)))))
         :doc "Return current auth state, active chat, folder, and unread counts")
   (list :current-chat #'egaf-telegram-current-chat
         :doc "Return active conversation plist")
   (list :unread-chats #'egaf-telegram-unread-chats
         :doc "Return list of conversations with unread messages")
   (list :messages #'egaf-telegram-messages
         :doc "Return loaded messages in active conversation")))

(egaf-ui-define-transient egaf-telegram-dispatch egaf-telegram
  "Centered EGAF GPU Command & Help Palette for `egaf-telegram'."
  :banner
  (lambda (a)
    (let* ((app (or a (egaf-telegram-app nil)))
           (ch (and app (egaf-untracked (egaf-get app :active-chat))))
           (unread (or (and app (egaf-untracked (egaf-get app :main-unread))) 0)))
      (if ch
          (format "Telegram · %s · %d unread · %s"
                  (or (plist-get ch :title) "Chat")
                  unread
                  (if (egaf-untracked (egaf-get app :auto-read)) "Auto-Read" "Ghost Read"))
        "EGAF Telegram Desktop Client · Official TDLib Engine")))
  (("Navigation & Folders"
    ("/"     "Focus Chat Search"           (lambda () (interactive)
                                             (when-let* ((a (egaf-telegram-app 'gui)))
                                               (egaf-focus a 'tg-chat-search))))
    ("C-c j" "Chat Switcher Omnibox"       #'egaf-telegram-search)
    ("u"     "Jump to Next Unread Chat"    :action :next-unread :transient t)
    ("["     "Previous Chat"               :action :prev-chat :transient t)
    ("]"     "Next Chat"                   :action :next-chat :transient t)
    ("1"     "All Chats Folder"            :action :folder :args ("main"))
    ("2"     "Unread Folder"               :action :folder :args ("unread"))
    ("3"     "Archived Chats"              :action :folder :args ("archive")))
   ("Messaging, Media & Voice"
    ("c"     "Focus Message Composer"      :action :focus-composer)
    ("V"     "Fullscreen Media & Video"    :action :open-media)
    ("r"     "Reply to Message"            :action :reply)
    ("e"     "Edit Outgoing Message"       :action :edit-last)
    ("f"     "Forward Message…"            :action :forward)
    ("B"     "Save to Saved Messages"      :action :save-message)
    ("m"     "Select / Mark Message"       :action :mark-message :transient t)
    ("L"     "Copy Message Link"           :action :copy-link)
    ("P"     "Create Poll…"                :action :create-poll)
    ("+"     "React 👍"                    :action :react-thumbs :transient t)
    ("SPC"   "Play / Pause Video or Voice" :action :voice-play-pause :transient t)
    ("v"     "Cycle Playback Speed"        :action :voice-speed :transient t))
   ("Panels, Privacy & Emacs"
    ("i"     "Toggle Chat Info & Media"    :action :toggle-info :transient t)
    ("C-c s" "Search Inside Chat"          :action :toggle-chat-search)
    ("R"     "Mark Chat as Read"           #'egaf-telegram-mark-read :transient t)
    ("G"     "Toggle Stealth Ghost Read"   :action :toggle-stealth :transient t)
    ("S"     "Settings & Proxy"            :action :toggle-settings)
    ("t"     "Cycle Theme (Emacs/TG)"      :action :cycle-theme :transient t)
    ("F"     "Cycle Font Preset"           :action :cycle-font :transient t)
    ("E"     "Open Chat in Emacs Buffer"   #'egaf-telegram-chat-buffer)
    ("O"     "Copy / Insert Org tg: Link"  #'egaf-telegram-org-insert-link)
    ("M"     "Toggle Mode-Line Unread"     #'egaf-telegram-mode-line-mode :transient t)
    ("b"     "Toggle Mini Sidebar"         #'egaf-telegram-sidebar))))

(provide 'egaf-telegram-emacs)
;;; egaf-telegram-emacs.el ends here
