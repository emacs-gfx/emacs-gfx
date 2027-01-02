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
(require 'dnd)
(require 'subr-x)
(require 'egaf)
(require 'egaf-telegram-api)
(require 'egaf-telegram-ui)

(declare-function egaf-telegram "egaf-telegram" ())
(declare-function egaf-telegram-sidebar "egaf-telegram" ())
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function dired-get-filename "dired" (&optional localp no-error))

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
  "M" #'egaf-telegram-mode-line-mode
  "b" #'egaf-telegram-sidebar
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
     (lambda (ch _ri _selected-p st &rest _)
       (let ((title (or (plist-get ch :title) "Chat"))
             (sub (or (plist-get ch :last_preview) (plist-get ch :subtitle) ""))
             (pinned (egaf-telegram-api--json-bool (plist-get ch :is_pinned)))
             (unread (or (plist-get ch :unread_count) 0)))
         (egaf-hstack
          :width 'fill :height 38.0 :gap 10.0
          :align 'center :overflow 'hidden
          (egaf-telegram-ui--avatar
           (plist-get ch :id) title (plist-get ch :avatar) 26.0 st
           (egaf-telegram-api--json-bool (plist-get ch :is_saved)))
          (egaf-text title :size 13.0 :weight 'semibold :flex-shrink 0.0
                     :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-text sub :flex 1.0 :size 12.0
                     :color (egaf-style-get st :text-muted) :max-lines 1 :ellipsis t)
          (cond
           ((> unread 0)
            (egaf-ui-badge (number-to-string unread) :variant 'accent :size 'xs :style st))
           (pinned
            (egaf-telegram-ui--icon-pin 12.5 (egaf-style-get st :text-muted)))))))
     :on-select
     (lambda (ch &rest _)
       (when (and ch (plist-get ch :id))
         (egaf-set app :tab 'chats)
         (egaf-telegram-api-select-chat cl app (plist-get ch :id)))))))

(defun egaf-telegram--mode-lang-tag (mode)
  "Map Emacs major MODE symbol to Markdown code-fence language identifier."
  (let ((s (symbol-name (or mode 'fundamental-mode))))
    (cond
     ((string-match-p "emacs-lisp\\|lisp-interaction" s) "elisp")
     ((string-match-p "python" s) "python")
     ((string-match-p "rust" s) "rust")
     ((string-match-p "typescript" s) "ts")
     ((string-match-p "js-json\\|json" s) "json")
     ((string-match-p "js\\|javascript" s) "js")
     ((string-match-p "c\\+\\+" s) "cpp")
     ((string-match-p "\\`c-\\|\\`c-ts" s) "c")
     ((string-match-p "sh-mode\\|bash" s) "sh")
     ((string-match-p "go-mode\\|go-ts" s) "go")
     ((string-match-p "java" s) "java")
     ((string-match-p "sql" s) "sql")
     ((string-match-p "org" s) "org")
     (t ""))))

(defun egaf-telegram--pick-chat-and-run (prompt-str on-picked)
  "Pick a Telegram chat via GPU Omnibox (PROMPT-STR) and invoke ON-PICKED."
  (let* ((app (egaf-telegram-app (if (or noninteractive (eq egfx-default-backend 'mock)) t 'gui)))
         (cl (egaf-telegram--client app))
         (seed (egaf-untracked (egaf-get app :chats))))
    (if (or noninteractive (eq egfx-default-backend 'mock))
        (let ((cid (or (egaf-untracked (egaf-get app :active-chat-id))
                       (plist-get (car seed) :id))))
          (when cid
            (funcall on-picked app cl cid)))
      (egaf-ui-omnibox-open
       :name 'egaf-telegram-send-picker
       :host-app app
       :items seed
       :placeholder (or prompt-str "Choose Telegram chat to send to…")
       :empty-text "No matching Telegram conversations"
       :item-height 40.0
       :width 600 :height 400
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
       (lambda (ch _ri _selected-p st &rest _)
         (let ((title (or (plist-get ch :title) "Chat"))
               (sub (or (plist-get ch :subtitle) "")))
           (egaf-hstack
            :width 'fill :height 38.0 :gap 10.0 :align 'center :overflow 'hidden
            (egaf-telegram-ui--avatar
             (plist-get ch :id) title (plist-get ch :avatar) 26.0 st
             (egaf-telegram-api--json-bool (plist-get ch :is_saved)))
            (egaf-text title :size 13.0 :weight 'semibold :flex-shrink 0.0
                       :color (egaf-style-get st :text) :ellipsis nil)
            (egaf-text sub :flex 1.0 :size 12.0
                       :color (egaf-style-get st :text-muted) :max-lines 1 :ellipsis t))))
       :on-select
       (lambda (ch &rest _)
         (when-let* ((cid (and ch (plist-get ch :id))))
           (funcall on-picked app cl cid)))))))

(defun egaf-telegram-send-region (beg end)
  "Send active Emacs buffer region `[BEG..END)' to a chosen Telegram chat."
  (interactive "r")
  (let* ((raw (buffer-substring-no-properties beg end))
         (lang (when (derived-mode-p 'prog-mode)
                 (egaf-telegram--mode-lang-tag major-mode)))
         (payload (if (and lang (string-match-p "\n" raw))
                      (format "```%s\n%s\n```" lang (string-trim-right raw))
                    (string-trim raw))))
    (if (string-empty-p payload)
        (user-error "Selected region is empty")
      (egaf-telegram--pick-chat-and-run
       "Send region to Telegram chat…"
       (lambda (app cl cid)
         (egaf-telegram-api-select-chat cl app cid)
         (egaf-telegram-api-call
          cl "send_text"
          (list :chat_id cid :text payload :parse_markdown t)
          (lambda (ok data err)
            (if (not ok)
                (egaf-telegram-api-notify app (or err "Failed to send region") 'danger)
              (egaf-telegram-api--append-sent-msg cl app (plist-get data :message))
              (egaf-telegram-api-notify app "Sent Emacs region to Telegram" 'success 1.8)))))))))

(defun egaf-telegram-send-buffer ()
  "Send current Emacs buffer text or visited file to a chosen Telegram chat."
  (interactive)
  (let ((bfile (buffer-file-name)))
    (if (and bfile (file-regular-p bfile) (> (buffer-size) 3500))
        (egaf-telegram-send-file bfile)
      (egaf-telegram-send-region (point-min) (point-max)))))

(defun egaf-telegram-send-file (file)
  "Send local FILE (or Dired file at point) to a chosen Telegram chat."
  (interactive
   (list (or (and (derived-mode-p 'dired-mode)
                  (fboundp 'dired-get-filename)
                  (dired-get-filename nil t))
             (read-file-name "Send file to Telegram: " nil nil t))))
  (unless (and (stringp file) (file-regular-p file))
    (user-error "Not a regular file: %s" file))
  (let ((exp (expand-file-name file)))
    (egaf-telegram--pick-chat-and-run
     (format "Send %s to Telegram chat…" (file-name-nondirectory exp))
     (lambda (app cl cid)
       (egaf-telegram-api-select-chat cl app cid)
       (if (or noninteractive (eq egfx-default-backend 'mock))
           (egaf-telegram-api-send-file cl app exp "" nil)
         (egaf-telegram-api-open-attach-preview app exp))))))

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
              (cl (egaf-telegram--client a))
              (cid (egaf-telegram--target-chat-id a)))
    (egaf-telegram-api-mark-chat-read cl a cid)))

(defun egaf-telegram-quit ()
  "Stop TDLib worker, video/voice players, and close `egaf-telegram' buffers."
  (interactive)
  (let ((egaf-telegram--quitting t)
        (stopped-clients nil))
    (when (bound-and-true-p egaf-telegram-mode-line-mode)
      (egaf-telegram-mode-line-mode -1))
    (dolist (sym '(egaf-telegram egaf-telegram-sidebar))
      (when-let* ((a (egaf-app-find sym)))
        (let ((cl (egaf-telegram--client a))
              (buf (egaf-app-buffer a)))
          (egaf-telegram-api-flush-settings a)
          (egaf-telegram-api-save-ui-cache a t)
          (egaf-telegram-api-detach-app cl a)
          (when (and cl (not (memq cl stopped-clients)))
            (push cl stopped-clients)
            (egaf-telegram-api-stop cl))
          (egaf-unmount a)
          (when (buffer-live-p buf)
            (kill-buffer buf)))))
    (message "Closed egaf-telegram and stopped TDLib worker")))

;;;; OS File Drag-and-Drop (`dnd-protocol-alist') & Org / Markdown Chat Export

(defun egaf-telegram--flush-dnd-queue (app)
  "Open Attachment or Album Preview modal for coalesced dropped files on APP."
  (when (egaf-live-p app)
    (let* ((cl (egaf-telegram--client app))
           (files (nreverse (egaf-telegram-client-dnd-queue cl))))
      (setf (egaf-telegram-client-dnd-timer cl) nil
            (egaf-telegram-client-dnd-queue cl) nil)
      (when (consp files)
        (if (not (egaf-untracked (egaf-get app :active-chat-id)))
            (egaf-telegram-api-notify app "Select a conversation before dropping files" 'warning 2.0)
          (egaf-telegram-api-open-attach-preview
           app files nil (egaf-untracked (egaf-get app :attach-modal-open))))))))

(defun egaf-telegram--dnd-uri-to-file (uri)
  "Resolve `file:' drag-and-drop URI to a normalized local file path."
  (when (and (stringp uri) (string-match-p "\\`file:" uri))
    (let ((f (or (ignore-errors (dnd-get-local-file-name uri t))
                 (decode-coding-string
                  (url-unhex-string
                   (replace-regexp-in-string
                    "\\`file:\\(?://\\(?:localhost\\)?\\)?" "" uri))
                  'utf-8))))
      (when (stringp f)
        (when (string-match "\\`/\\([A-Za-z]:[/\\]\\)" f)
          (setq f (substring f 1)))
        f))))

(defun egaf-telegram--handle-dnd-uri (app uri _action)
  "Accept OS drag-and-drop file URI onto APP and coalesce multi-file albums."
  (let ((local (egaf-telegram--dnd-uri-to-file uri)))
    (if (not (and (stringp local) (file-regular-p local)))
        nil
      (when (egaf-live-p app)
        (let ((cl (egaf-telegram--client app))
              (exp (expand-file-name local)))
          (unless (member exp (egaf-telegram-client-dnd-queue cl))
            (push exp (egaf-telegram-client-dnd-queue cl)))
          (if (or noninteractive (eq egfx-default-backend 'mock))
              (egaf-telegram--flush-dnd-queue app)
            (when (timerp (egaf-telegram-client-dnd-timer cl))
              (ignore-errors (cancel-timer (egaf-telegram-client-dnd-timer cl))))
            (setf (egaf-telegram-client-dnd-timer cl)
                  (run-at-time 0.06 nil #'egaf-telegram--flush-dnd-queue app)))))
      'private)))

(defun egaf-telegram--setup-dnd (app)
  "Install `dnd-protocol-alist' handler on APP's buffer for multi-file drops."
  (let ((buf (egaf-app-buffer app)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq-local dnd-protocol-alist
                    (cons (cons "^file:"
                                (lambda (uri action)
                                  (egaf-telegram--handle-dnd-uri app uri action)))
                          (cl-remove-if (lambda (cell) (equal (car-safe cell) "^file:"))
                                        dnd-protocol-alist)))))))

(defun egaf-telegram--format-export-body (msg org-p)
  "Format message plist MSG body text, fenced code, and media tag for export."
  (let* ((cnt (plist-get msg :content))
         (kind (or (plist-get cnt :kind) "text"))
         (txt (or (plist-get cnt :text) ""))
         (ents (plist-get cnt :entities))
         (pre-ents
          (sort (copy-sequence
                 (cl-remove-if-not (lambda (e) (equal (plist-get e :kind) "pre")) ents))
                (lambda (a b)
                  (< (or (plist-get a :start) 0) (or (plist-get b :start) 0)))))
         (media-tag
          (pcase kind
            ("text" nil)
            ("album" (format "[Album: %d items]" (length (plist-get cnt :items))))
            ("photo" "[Photo]")
            ("video" (format "[Video %s]"
                             (egaf-telegram-api-format-duration (plist-get cnt :duration))))
            ("animation" "[GIF]")
            ("video_note" (format "[Video Message %s]"
                                  (egaf-telegram-api-format-duration (plist-get cnt :duration))))
            ("voice" (format "[Voice %s]"
                             (egaf-telegram-api-format-duration (plist-get cnt :duration))))
            ("audio" (format "[Audio: %s]" (or (plist-get cnt :title) "Audio")))
            ("document" (format "[Document: %s]" (or (plist-get cnt :file_name) "File")))
            ("sticker" (format "[Sticker %s]" (or (plist-get cnt :emoji) "✨")))
            ("poll" (format "[Poll: %s]" (or (plist-get cnt :question) "Poll")))
            (_ (format "[%s]" (upcase kind)))))
         (rendered-txt
          (if (or (string-empty-p txt) (null pre-ents))
              (string-trim-right txt)
            (let ((parts nil)
                  (pos 0)
                  (len (length txt)))
              (dolist (pe pre-ents)
                (let ((s (max pos (min len (or (plist-get pe :start) 0))))
                      (e (max pos (min len (or (plist-get pe :end) 0))))
                      (lang (string-trim (or (plist-get pe :extra) ""))))
                  (when (> s pos)
                    (let ((plain (string-trim (substring txt pos s) "\n" "\n")))
                      (unless (string-empty-p plain)
                        (push plain parts))))
                  (when (> e s)
                    (let ((code (string-trim-right (substring txt s e) "\n")))
                      (push (if org-p
                                (format "#+BEGIN_SRC %s\n%s\n#+END_SRC"
                                        (if (string-empty-p lang) "text" lang)
                                        code)
                              (format "```%s\n%s\n```" lang code))
                            parts)))
                  (setq pos (if (and (< e len) (eq (aref txt e) ?\n)) (1+ e) e))))
              (when (< pos len)
                (let ((tail (string-trim (substring txt pos len) "\n" "\n")))
                  (unless (string-empty-p tail)
                    (push tail parts))))
              (string-join (nreverse parts) "\n\n")))))
    (string-join
     (delq nil
           (list media-tag
                 (unless (string-empty-p rendered-txt) rendered-txt)))
     "\n")))

(defun egaf-telegram--build-export-document (app chat msgs fmt)
  "Render MESSAGES of CHAT on APP into an Org (`org') or Markdown (`md') string."
  (let* ((org-p (not (memq fmt '(md markdown))))
         (cid (or (plist-get chat :id) 0))
         (title (or (plist-get chat :title) "Telegram"))
         (now-str (format-time-string "%Y-%m-%d %H:%M"))
         (translations (and app (egaf-untracked (egaf-get app :translations))))
         (transcriptions (and app (egaf-untracked (egaf-get app :transcriptions))))
         (hdr (if org-p
                  (format "#+TITLE: Telegram · %s\n#+DATE: %s\n#+PROPERTY: CHAT_ID %s\n\n* Messages (%d)\n\n"
                          title now-str cid (length msgs))
                (format "# Telegram · %s\n\n- **Chat ID**: `%s`\n- **Exported**: %s\n- **Messages**: %d\n\n---\n\n"
                        title cid now-str (length msgs))))
         (entries
          (mapcar
           (lambda (m)
             (let* ((mid (or (plist-get m :id) 0))
                    (out-p (egaf-telegram-api--json-bool (plist-get m :is_outgoing)))
                    (sender (if out-p "You" (or (plist-get m :sender_name) "Peer")))
                    (rank (or (plist-get m :sender_rank) ""))
                    (who (if (or out-p (string-empty-p rank))
                             sender
                           (format "%s (%s)" sender rank)))
                    (dt (or (plist-get m :date) 0))
                    (ts (if (> dt 0)
                            (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time dt))
                          "00:00"))
                    (plink (format "tg:chat:%s/msg:%s" cid mid))
                    (fwd (or (plist-get m :forward_from) ""))
                    (rep (plist-get m :reply_to))
                    (body (egaf-telegram--format-export-body m org-p))
                    (tx (let ((v (cdr (assq mid transcriptions))))
                          (or (and (stringp v) (not (string-empty-p v)) v)
                              (let ((bt (plist-get (plist-get m :content) :transcript)))
                                (and (stringp bt) (not (string-empty-p bt)) bt)))))
                    (tr (let ((v (cdr (assq mid translations))))
                          (and (consp v) (stringp (plist-get v :text))
                               (not (string-empty-p (plist-get v :text)))
                               (plist-get v :text)))))
               (string-join
                (delq
                 nil
                 (list
                  (if org-p
                      (format "** [%s] %s ([[%s][#%s]])" ts who plink mid)
                    (format "### [%s] %s ([#%s](%s))" ts who mid plink))
                  (unless (string-empty-p fwd)
                    (if org-p
                        (format "- Forwarded from :: %s" fwd)
                      (format "_Forwarded from %s_" fwd)))
                  (when (consp rep)
                    (let ((ra (or (plist-get rep :author) "Reply"))
                          (rt (or (plist-get rep :text) "")))
                      (if org-p
                          (format "#+BEGIN_QUOTE\n%s: %s\n#+END_QUOTE" ra rt)
                        (format "> **%s**: %s" ra rt))))
                  (unless (string-empty-p body) body)
                  (when tx
                    (if org-p
                        (format "- Transcript :: %s" tx)
                      (format "> _Transcript_: %s" tx)))
                  (when tr
                    (if org-p
                        (format "- Translation :: %s" tr)
                      (format "> _Translation_: %s" tr)))))
                "\n")))
           msgs)))
    (concat hdr (string-join entries "\n\n") "\n")))

(defun egaf-telegram-export-chat (&optional file format-kind only-marked)
  "Export active Telegram conversation (or marked messages) to Org or Markdown."
  (interactive
   (let* ((a (egaf-telegram-app nil))
          (ch (and a (egaf-untracked (egaf-get a :active-chat))))
          (_ (unless ch (user-error "No active Telegram conversation to export")))
          (marked (egaf-untracked (egaf-get a :marked-msg-ids)))
          (fmt-s (completing-read "Export format (org / md): " '("org" "md") nil t nil nil "org"))
          (fmt (if (equal fmt-s "md") 'md 'org))
          (ext (if (eq fmt 'md) "md" "org"))
          (raw-slug (replace-regexp-in-string
                     "[^[:alnum:]\u4e00-\u9fff_-]+" "-"
                     (string-trim (or (plist-get ch :title) "telegram"))))
          (slug (let ((s (string-trim raw-slug "-")))
                  (if (string-empty-p s) "chat" s)))
          (def-name (format "telegram-%s-%s.%s" slug (format-time-string "%Y%m%d") ext))
          (dl-dir (file-name-as-directory (expand-file-name "~/Downloads")))
          (out (read-file-name
                (format "Export %s to file: "
                        (if (consp marked)
                            (format "%d selected messages" (length marked))
                          "conversation"))
                dl-dir (expand-file-name def-name dl-dir) nil def-name)))
     (list out fmt (consp marked))))
  (let* ((a (egaf-telegram-app nil))
         (chat (and a (egaf-untracked (egaf-get a :active-chat))))
         (all-msgs (and a (egaf-untracked (egaf-get a :messages))))
         (marked (and a (egaf-untracked (egaf-get a :marked-msg-ids))))
         (use-marked (if (null only-marked) (consp marked) only-marked))
         (msgs (if (and use-marked (consp marked))
                   (cl-remove-if-not (lambda (m) (memql (plist-get m :id) marked)) all-msgs)
                 all-msgs)))
    (unless chat
      (user-error "No active Telegram conversation to export"))
    (let* ((out-path (expand-file-name (or file "~/Downloads/telegram-export.org")))
           (fmt (cond
                 ((memq format-kind '(md markdown)) 'md)
                 ((eq format-kind 'org) 'org)
                 ((string-match-p "\\.\\(?:md\\|markdown\\)\\'" (downcase out-path)) 'md)
                 (t 'org)))
           (doc (egaf-telegram--build-export-document a chat msgs fmt)))
      (make-directory (file-name-directory out-path) t)
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region doc nil out-path nil 'silent))
      (when (and a use-marked (consp marked))
        (egaf-set a :marked-msg-ids nil))
      (when a
        (egaf-telegram-api-notify
         a (format "Exported %d messages to %s"
                   (length msgs) (abbreviate-file-name out-path))
         'success 2.4))
      out-path)))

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
      (if mid
          (egaf-telegram-api-jump-to-message cl app cid mid)
        (egaf-telegram-api-select-chat cl app cid)))))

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

(defun egaf-telegram--target-chat-id (app)
  "Return chat ID at Spatial DOM point on `chats', else `:active-chat-id'."
  (let ((buf (egaf-app-buffer app)))
    (or (and (buffer-live-p buf)
             (eq (egaf-dom-collection-at nil buf) 'chats)
             (let ((obj (egaf-dom-object-at nil buf)))
               (and (consp obj) (plist-get obj :id))))
        (egaf-untracked (egaf-get app :active-chat-id)))))

(defun egaf-telegram--selected-or-last-message (app &optional own-only media-only)
  "Return currently selected, Spatial-DOM-pointed, or latest matching message."
  (let ((sel-id (egaf-untracked (egaf-get app :selected-msg-id)))
        (buf (egaf-app-buffer app))
        (msgs (egaf-untracked (egaf-get app :messages))))
    (cl-labels ((ok-p (m)
                  (and (consp m)
                       (let ((k (plist-get (plist-get m :content) :kind)))
                         (and (or (not own-only)
                                  (and (egaf-telegram-api--json-bool (plist-get m :is_outgoing))
                                       (member k '("text" "photo" "video" "animation"
                                                   "document" "audio" "voice" "album"))))
                              (or (not media-only)
                                  (member k '("photo" "video" "animation" "video_note" "album"))))))))
      (or (and sel-id
               (cl-find-if (lambda (m)
                             (and (eql (plist-get m :id) sel-id) (ok-p m)))
                           msgs))
          (and (buffer-live-p buf)
               (eq (egaf-dom-collection-at nil buf) 'messages)
               (let ((dom-m (egaf-dom-object-at nil buf)))
                 (and (ok-p dom-m) dom-m)))
          (car (last (cl-remove-if-not #'ok-p msgs)))))))

(defun egaf-telegram--actions ()
  "Return declarative `:actions' catalog for `egaf-telegram'."
  (list
   (list :focus-search
         (lambda (a)
           (let ((gui (if (egaf-has-view-p a) a (egaf-telegram-app 'gui))))
             (when gui (egaf-focus gui 'tg-chat-search))))
         :doc "Focus chat search input" :keys "/")
   (list :search (lambda (_a) (egaf-telegram-search))
         :doc "Open centered GPU Telegram Chat Switcher Omnibox" :keys "C-c j")
   (list :next-unread
         (lambda (a) (egaf-telegram-api-next-unread-chat (egaf-telegram--client a) a))
         :doc "Jump directly to the next unread conversation" :keys "u")
   (list :toggle-pin-chat
         (lambda (a)
           (egaf-telegram-api-toggle-pin-chat
            (egaf-telegram--client a) a (egaf-telegram--target-chat-id a)))
         :doc "Pin or unpin target or active conversation to top" :keys "p")
   (list :toggle-mute-chat
         (lambda (a)
           (egaf-telegram-api-toggle-mute-chat
            (egaf-telegram--client a) a (egaf-telegram--target-chat-id a)))
         :doc "Mute or unmute notifications for target or active chat" :keys "M-m")
   (list :toggle-archive-chat
         (lambda (a)
           (egaf-telegram-api-toggle-archive-chat
            (egaf-telegram--client a) a (egaf-telegram--target-chat-id a)))
         :doc "Archive or unarchive target or active conversation" :keys "A")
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
   (list :copy-text
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (let ((txt (or (plist-get (plist-get m :content) :text)
                            (plist-get m :preview) "")))
               (kill-new txt)
               (egaf-telegram-api-notify a "Copied message text" 'success 1.5))))
         :doc "Copy selected or latest message text to kill-ring" :keys "w")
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
             (egaf-batch
               (egaf-set a :forward-no-quote nil)
               (egaf-set a :forward-search "")
               (egaf-set a :forward-msg m))))
         :doc "Forward selected or latest message" :keys "f")
   (list :pin-message
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-pin-message (egaf-telegram--client a) a m)))
         :doc "Pin or unpin selected or latest message in chat" :keys "C-c p")
   (list :translate-message
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (egaf-telegram-api-translate-message (egaf-telegram--client a) a m)))
         :doc "Translate selected or latest message inline" :keys "T")
   (list :transcribe-voice
         (lambda (a)
           (let ((m (or (cl-find-if
                         (lambda (x)
                           (and (eql (plist-get x :id)
                                     (egaf-untracked (egaf-get a :selected-msg-id)))
                                (member (plist-get (plist-get x :content) :kind)
                                        '("voice" "video_note" "audio"))))
                         (egaf-untracked (egaf-get a :messages)))
                        (cl-find-if
                         (lambda (x)
                           (member (plist-get (plist-get x :content) :kind)
                                   '("voice" "video_note" "audio")))
                         (reverse (egaf-untracked (egaf-get a :messages)))))))
             (if m
                 (egaf-telegram-api-transcribe-voice (egaf-telegram--client a) a m)
               (egaf-telegram-api-notify a "No voice message found" 'warning 1.5))))
         :doc "Transcribe voice message into text inline" :keys "X")
   (list :record-voice
         (lambda (a)
           (let ((cl (egaf-telegram--client a)))
             (if (egaf-untracked (egaf-get a :recording-voice))
                 (egaf-telegram-api-stop-voice-recording cl a t)
               (egaf-telegram-api-start-voice-recording cl a))))
         :doc "Start or send live Opus voice note recording" :keys "C-c r")
   (list :jump-to-date
         (lambda (a)
           (egaf-batch
             (egaf-set a :jump-date-str (format-time-string "%Y-%m-%d"))
             (egaf-set a :jump-date-open t)))
         :doc "Jump conversation timeline to a specific date" :keys "C-c d")
   (list :pinned-messages
         (lambda (a)
           (egaf-telegram-api-open-pinned-list (egaf-telegram--client a) a))
         :doc "Open list of all pinned messages in conversation" :keys "C-c P")
   (list :scheduled-messages
         (lambda (a)
           (egaf-telegram-api-open-scheduled-queue (egaf-telegram--client a) a))
         :doc "Open scheduled messages queue for active chat" :keys "C-c q")
   (list :next-mention
         (lambda (a)
           (egaf-telegram-api-jump-next-mention (egaf-telegram--client a) a))
         :doc "Jump to next unread @mention in conversation" :keys "@")
   (list :manage-folders
         (lambda (a)
           (egaf-telegram-api-open-folder-editor (egaf-telegram--client a) a 0))
         :doc "Create or edit Telegram Chat Folders" :keys "C-c f")
   (list :delete-message
         (lambda (a)
           (when-let* ((m (egaf-telegram--selected-or-last-message a nil)))
             (let ((cl (egaf-telegram--client a)))
               (egaf-ui-confirm
                a
                :title "Delete this message?"
                :subtitle "This will delete the message from the conversation."
                :confirm-label "Delete"
                :danger t
                :on-confirm (lambda ()
                              (egaf-telegram-api-delete-message cl a m))))))
         :doc "Delete selected or latest message" :keys "D")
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
         :doc "Open or close centered Telegram Settings modal" :keys '("," "S"))
   (list :refresh
         (lambda (a)
           (let ((cl (egaf-telegram--client a))
                 (cid (egaf-untracked (egaf-get a :active-chat-id))))
             (egaf-telegram-api-load-chats cl a)
             (when cid (egaf-telegram-api-select-chat cl a cid))))
         :doc "Refresh chat list and active conversation" :keys "g")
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
   (list :export-chat (lambda (_a) (call-interactively #'egaf-telegram-export-chat))
         :doc "Export conversation or marked messages to Org or Markdown" :keys "C-c e")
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
    ("/"     "Focus Chat Search"           :action :focus-search)
    ("C-c j" "Chat Switcher Omnibox"       :action :search)
    ("u"     "Jump to Next Unread Chat"    :action :next-unread :transient t)
    ("["     "Previous Chat"               :action :prev-chat :transient t)
    ("]"     "Next Chat"                   :action :next-chat :transient t)
    ("p"     "Pin / Unpin Chat"            :action :toggle-pin-chat :transient t)
    ("M-m"   "Mute / Unmute Chat"          :action :toggle-mute-chat :transient t)
    ("A"     "Archive / Unarchive Chat"    :action :toggle-archive-chat :transient t)
    ("@"     "Next Unread @Mention"        :action :next-mention :transient t)
    ("C-c d" "Jump to Date…"               :action :jump-to-date)
    ("C-c P" "All Pinned Messages…"        :action :pinned-messages)
    ("C-c f" "New Chat Folder…"            :action :manage-folders)
    ("1"     "All Chats Folder"            :action :folder :args ("main"))
    ("2"     "Unread Folder"               :action :folder :args ("unread"))
    ("3"     "Archived Chats"              :action :folder :args ("archive")))
   ("Messaging, Media & Voice"
    ("c"       "Focus Message Composer"      :action :focus-composer)
    ("C-c r"   "Record / Send Voice Note"    :action :record-voice)
    ("C-c C-v" "Paste & Send Clipboard Image" :action :paste-image)
    ("V"       "Fullscreen Media & Video"    :action :open-media)
    ("r"       "Reply to Message"            :action :reply)
    ("w"       "Copy Message Text"           :action :copy-text)
    ("T"       "Translate Message"           :action :translate-message)
    ("X"       "Transcribe Voice to Text"    :action :transcribe-voice)
    ("e"       "Edit Outgoing Message"       :action :edit-last)
    ("f"       "Forward Message…"            :action :forward)
    ("C-c p"   "Pin / Unpin Message"         :action :pin-message)
    ("C-c q"   "Scheduled Messages Queue…"   :action :scheduled-messages)
    ("D"       "Delete Message…"             :action :delete-message)
    ("B"       "Save to Saved Messages"      :action :save-message)
    ("m"       "Select / Mark Message"       :action :mark-message :transient t)
    ("L"       "Copy Message Link"           :action :copy-link)
    ("P"       "Create Poll…"                :action :create-poll)
    ("+"       "React 👍"                    :action :react-thumbs :transient t)
    ("SPC"     "Play / Pause Video or Voice" :action :voice-play-pause :transient t)
    ("v"       "Cycle Playback Speed"        :action :voice-speed :transient t))
   ("Panels, Privacy & Emacs"
    ("i"     "Toggle Chat Info & Media"    :action :toggle-info :transient t)
    ("C-c s" "Search Inside Chat"          :action :toggle-chat-search)
    ("g"     "Refresh Chats & Messages"    :action :refresh :transient t)
    ("R"     "Mark Chat as Read"           #'egaf-telegram-mark-read :transient t)
    ("G"     "Toggle Stealth Ghost Read"   :action :toggle-stealth :transient t)
    (","     "Settings & Proxy"            :action :toggle-settings)
    ("t"     "Cycle Theme (Emacs/TG)"      :action :cycle-theme :transient t)
    ("F"     "Cycle Font Preset"           :action :cycle-font :transient t)
    ("E"     "Open Chat in Emacs Buffer"   #'egaf-telegram-chat-buffer)
    ("C-c e" "Export Chat to Org / MD…"    :action :export-chat)
    ("O"     "Copy / Insert Org tg: Link"  #'egaf-telegram-org-insert-link)
    ("M"     "Toggle Mode-Line Unread"     #'egaf-telegram-mode-line-mode :transient t)
    ("b"     "Toggle Mini Sidebar"         #'egaf-telegram-sidebar)
    ("Q"     "Quit Telegram & Stop TDLib"  #'egaf-telegram-quit))))

(provide 'egaf-telegram-emacs)
;;; egaf-telegram-emacs.el ends here
