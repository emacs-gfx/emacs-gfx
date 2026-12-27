;;; egaf-telegram-dom.el --- Spatial Text-DOM formatters & reconcilers for egaf-telegram -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Projects Telegram chat lists (`chats') and conversation message timelines
;; (`messages') into the underlying `*egaf-telegram*' Spatial Buffer so native
;; Emacs `isearch' (`C-s'), `avy', `M-w' (`egaf-dom-copy'), `j'/`k', `RET'
;; activation, and `C-x C-q' (`wdired'-style message deletion) work seamlessly.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-telegram-api)

(defun egaf-telegram-dom--clean (str)
  "Collapse whitespace in STR to a single line."
  (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " (or str ""))))

(defun egaf-telegram-dom-format-chat (chat idx &optional active-cid)
  "Format chat plist CHAT at 0-based IDX for Spatial Buffer projection."
  (let* ((cid (plist-get chat :id))
         (active-p (and active-cid (eql cid active-cid)))
         (title (egaf-telegram-dom--clean (plist-get chat :title)))
         (unread (or (plist-get chat :unread_count) 0))
         (muted (egaf-telegram-api--json-bool (plist-get chat :is_muted)))
         (pinned (egaf-telegram-api--json-bool (plist-get chat :is_pinned)))
         (draft (egaf-telegram-dom--clean (plist-get chat :draft)))
         (sender (egaf-telegram-dom--clean (plist-get chat :last_sender)))
         (preview (egaf-telegram-dom--clean (plist-get chat :last_preview)))
         (ts (egaf-telegram-api-format-chat-time (plist-get chat :last_date)))
         (summary (cond
                   ((not (string-empty-p draft)) (concat "Draft: " draft))
                   ((not (string-empty-p sender)) (concat sender ": " preview))
                   (t preview))))
    (concat
     (propertize (format "%02d" (1+ idx))
                 'face (if active-p 'egaf-dom-active-face 'egaf-dom-muted-face))
     (egaf-dom-align-space 5)
     (propertize title
                 'face (if active-p 'egaf-dom-active-face 'egaf-dom-primary-face))
     (if pinned
         (concat " " (propertize "[Pin]" 'face 'egaf-dom-muted-face))
       "")
     (if (> unread 0)
         (concat " " (propertize (format "(%d%s)" unread (if muted " muted" ""))
                                 'face 'egaf-dom-badge-face))
       "")
     (egaf-dom-align-space 36)
     (propertize (if (> (length summary) 46)
                     (concat (substring summary 0 45) "…")
                   summary)
                 'face 'egaf-dom-secondary-face)
     (egaf-dom-align-space 86)
     (propertize ts 'face 'egaf-dom-muted-face))))

(defun egaf-telegram-dom-format-message (msg _idx &optional selected-mid)
  "Format message plist MSG for Spatial Buffer projection."
  (let* ((mid (plist-get msg :id))
         (sel-p (and selected-mid (eql mid selected-mid)))
         (out-p (egaf-telegram-api--json-bool (plist-get msg :is_outgoing)))
         (sender (if out-p "You" (egaf-telegram-dom--clean (plist-get msg :sender_name))))
         (ts (egaf-telegram-api-format-clock (plist-get msg :date)))
         (text (egaf-telegram-dom--clean (plist-get msg :preview)))
         (rs (plist-get msg :reactions))
         (rx-str (if rs
                     (concat "  "
                             (mapconcat (lambda (r)
                                          (format "%s%d"
                                                  (plist-get r :emoji)
                                                  (or (plist-get r :count) 1)))
                                        rs " "))
                   "")))
    (concat
     (propertize (format "[%s]" (if (string-empty-p ts) "--:--" ts))
                 'face 'egaf-dom-muted-face)
     " "
     (propertize (if (string-empty-p sender) "Peer" sender)
                 'face (if (or sel-p out-p) 'egaf-dom-active-face 'egaf-dom-primary-face))
     ": "
     (propertize text 'face 'egaf-dom-secondary-face)
     (propertize rx-str 'face 'egaf-dom-badge-face))))

(defun egaf-telegram-dom-commit-messages (client app diff &optional _rollback)
  "Reconcile `C-x C-q' Spatial Buffer deletions onto active chat messages."
  (let* ((old (egaf-untracked (egaf-get app :messages)))
         (kept (make-hash-table :test #'eql))
         (next nil))
    (dolist (spec (plist-get diff :items))
      (when-let* ((obj (plist-get spec :object))
                  (mid (plist-get obj :id)))
        (puthash mid t kept)
        (push obj next)))
    (dolist (m old)
      (unless (gethash (plist-get m :id) kept)
        (egaf-telegram-api-delete-message client app m)))
    (egaf-set app :messages (nreverse next))))

(provide 'egaf-telegram-dom)
;;; egaf-telegram-dom.el ends here
