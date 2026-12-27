;;; egaf-xyz-dom.el --- Semantic Text-DOM reconcilers for Xiaoyuzhou FM -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Domain-specific Spatial Text-DOM formatters and `wdired'-style (`C-x C-q')
;; live queue/favorites/subscriptions reconcilers for `egaf-xyz', built strictly
;; on `egaf''s public `egaf-dom-*' protocol:
;; - Play Queue (`queue'): delete (`flush-lines'), reorder (`reverse-region' /
;;   `C-k` + `C-y`), and cross-view episode yank (`M-w' in Inbox / Charts /
;;   Search -> `C-y' into Queue), automatically persisted to `queue.json' and
;;   synced to Xiaoyuzhou cloud `/v1/playlist/patch'.
;; - Favorites (`favorites'): remove episodes in place via `C-x C-q' -> `C-c C-c'.
;; - Subscriptions (`subscriptions'): batch unsubscribe in place.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-xyz-api)

(defun egaf-xyz-dom-format-episode (ep idx &optional current-eid)
  "Format episode plist EP at 0-based IDX as a propertized Spatial Buffer row."
  (let* ((playing-p (and current-eid
                         (egaf-xyz-api--id-equal current-eid (plist-get ep :eid))))
         (clean (lambda (s)
                  (string-trim
                   (replace-regexp-in-string "[ \t\r\n]+" " " (or s "")))))
         (num (propertize (format "%02d" (1+ idx))
                          'face (if playing-p 'egaf-dom-active-face 'egaf-dom-muted-face)))
         (title (propertize (funcall clean (plist-get ep :title))
                            'face (if playing-p 'egaf-dom-active-face 'egaf-dom-primary-face)))
         (pod (funcall clean (plist-get ep :podcast-title)))
         (date (funcall clean (plist-get ep :pub-date)))
         (dur (propertize (or (plist-get ep :duration-str)
                              (egaf-xyz-api-format-sec (plist-get ep :duration)))
                          'face 'egaf-dom-muted-face))
         (prog (or (plist-get ep :progress-sec) 0))
         (local-p (not (string-empty-p (or (plist-get ep :local-file) ""))))
         (tx-p (plist-get ep :has-transcript))
         (badges (delq nil
                       (list (and (> prog 5)
                                  (format "已听 %s" (egaf-xyz-api-format-sec prog)))
                             (and tx-p "文稿")
                             (and local-p "离线"))))
         (badge-str (if badges
                        (concat "  "
                                (mapconcat
                                 (lambda (b)
                                   (propertize b 'face 'egaf-dom-badge-face))
                                 badges " "))
                      "")))
    (concat num
            (egaf-dom-align-space 6)
            title
            badge-str
            (if (string-empty-p pod)
                ""
              (concat (egaf-dom-align-space 56)
                      (propertize pod 'face 'egaf-dom-secondary-face)))
            (if (string-empty-p date)
                ""
              (concat (egaf-dom-align-space 80)
                      (propertize date 'face 'egaf-dom-muted-face)))
            (egaf-dom-align-space 94)
            dur)))

(defun egaf-xyz-dom-format-podcast (pod idx)
  "Format podcast plist POD at 0-based IDX for Spatial Buffer projection."
  (let* ((title (propertize (or (plist-get pod :title) "未命名播客")
                            'face 'egaf-dom-primary-face))
         (author (or (plist-get pod :author) ""))
         (cnt (or (plist-get pod :episode-count) 0))
         (unread (and (plist-get pod :has-unread) "有更新")))
    (concat (propertize (format "%02d" (1+ idx)) 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 6)
            title
            (if unread
                (concat "  " (propertize unread 'face 'egaf-dom-badge-face))
              "")
            (if (string-empty-p author)
                ""
              (concat (egaf-dom-align-space 40)
                      (propertize author 'face 'egaf-dom-secondary-face)))
            (egaf-dom-align-space 66)
            (propertize (format "%d 集" cnt) 'face 'egaf-dom-muted-face))))

(defun egaf-xyz-dom-commit-queue (client app diff &optional _rollback)
  "Reconcile `C-x C-q' Text-DOM DIFF onto Xiaoyuzhou Play Queue (`queue')."
  (egaf-xyz-api-queue-reconcile client app (plist-get diff :items)))

(defun egaf-xyz-dom-commit-favorites (client app diff &optional _rollback)
  "Reconcile `C-x C-q' Text-DOM DIFF onto Favorited Episodes (`favorites')."
  (let* ((old (egaf-untracked (egaf-get app :favorites)))
         (kept-ids (make-hash-table :test #'equal))
         (next nil))
    (dolist (spec (plist-get diff :items))
      (when-let* ((obj (plist-get spec :object))
                  (eid (plist-get obj :eid)))
        (puthash eid t kept-ids)
        (push obj next)))
    (dolist (ep old)
      (unless (gethash (plist-get ep :eid) kept-ids)
        (egaf-xyz-api-toggle-favorite client app ep)))
    (egaf-set app :favorites (nreverse next))))

(defun egaf-xyz-dom-commit-subscriptions (client app diff &optional _rollback)
  "Reconcile `C-x C-q' Text-DOM DIFF onto Subscribed Podcasts."
  (let* ((old (egaf-untracked (egaf-get app :subscriptions)))
         (kept-ids (make-hash-table :test #'equal))
         (next nil))
    (dolist (spec (plist-get diff :items))
      (when-let* ((obj (plist-get spec :object))
                  (pid (plist-get obj :pid)))
        (puthash pid t kept-ids)
        (push obj next)))
    (dolist (pod old)
      (unless (gethash (plist-get pod :pid) kept-ids)
        (egaf-xyz-api-toggle-subscribe client app pod)))
    (egaf-set app :subscriptions (nreverse next))))

(provide 'egaf-xyz-dom)
;;; egaf-xyz-dom.el ends here
