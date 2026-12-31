;;; egaf-podcast-emacs.el --- Programmable Elisp API & Emacs bridges for egaf-podcast -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Programmable Elisp domain API and Emacs ecosystem integration for `egaf-podcast':
;; - Headless-capable background controller (`egaf-podcast-app' / `:headless t')
;;   driving `mpv.sock' and the open-RSS worker without opening a GUI window.
;; - Pure-data queries (`egaf-podcast-current-episode',
;;   `egaf-podcast-current-transcript-line', `egaf-podcast-queue',
;;   `egaf-podcast-subscriptions').
;; - Transport, `-15s'/`+30s' seek, chapter jump, mute (`M'), `mpv' Trim
;;   Silence (`S') & Voice Boost (`B') DSP filters, variable speed, sleep
;;   timer, local timestamp bookmarks (`m'), finished triage, RSS/URL subscribe
;;   & OPML 2.0 import/export commands.
;; - Centered GPU Omnibox quick-jump (`J') with category badges and GPU
;;   `transient' control panel (`M-x egaf-podcast-dispatch' / `?').
;; - Native clickable `*Podcast Shownotes*' (`N'), `*Podcast Transcript*'
;;   (`L'), and `*Podcast Notes*' (`X' full Org export) buffers,
;;   `egaf-podcast-mode-line-mode', `org-mode' `podcast:' timestamp links
;;   (`O' insert, `C' ±20s clip capture + `egaf-podcast-capture-hook'), and
;;   `bookmark.el' support.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-podcast-api)

(declare-function egaf-podcast "egaf-podcast" ())
(declare-function egaf-podcast-sidebar "egaf-podcast" ())
(declare-function egaf-podcast--cycle-theme "egaf-podcast" (app))
(declare-function egaf-podcast--cycle-font "egaf-podcast" (app))
(declare-function egaf-podcast--open-player-tab "egaf-podcast" (app tab))
(declare-function egaf-podcast-ui-apply-style "egaf-podcast-ui"
                  (app &optional theme font-preset))
(declare-function egaf-podcast-ui-toggle-settings "egaf-podcast-ui" (app))
(declare-function egaf-podcast-ui--select-nav "egaf-podcast-ui" (app target))
(declare-function egaf-podcast-ui--open-podcast "egaf-podcast-ui" (app podcast))
(declare-function egaf-podcast-ui--open-episode-player "egaf-podcast-ui"
                  (app ep &optional source-list tab auto-play))
(declare-function egaf-podcast-ui--open-add-feed "egaf-podcast-ui" (app))
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-link-store-props "ol" (&rest plist))

(defvar egaf-podcast-seek-backward-seconds)
(defvar egaf-podcast-seek-forward-seconds)
(defvar egaf-podcast-font-presets)
(defvar egaf-podcast-notes-file)
(defvar egaf-podcast-summarize-function)

(defvar egaf-podcast-capture-hook nil
  "Abnormal hook run with clip plist `(:episode :sec :time :link :excerpt :org)'.")

(defcustom egaf-podcast-mode-line-max-width 46
  "Maximum character width of the `egaf-podcast-mode-line-mode' indicator."
  :type 'integer
  :group 'egaf-podcast)

(defcustom egaf-podcast-mode-line-show-transcript t
  "When non-nil, show active transcript text in `egaf-podcast-mode-line-mode'."
  :type 'boolean
  :group 'egaf-podcast)

(defvar egaf-podcast--mode-line-string ""
  "Cached propertized mode-line string rendered by `egaf-podcast-mode-line-mode'.")
(put 'egaf-podcast--mode-line-string 'risky-local-variable t)

(defvar egaf-podcast--quitting nil
  "Non-nil while `egaf-podcast-quit' is tearing down client buffers and `mpv'.")

(defvar-keymap egaf-podcast-map
  :doc "User-customizable sparse keymap for `egaf-podcast' buffers.
Bindings added here via `keymap-set' take precedence over built-in shortcuts."
  "?" #'egaf-podcast-dispatch
  "V" #'egaf-podcast-set-speed
  "z" #'egaf-podcast-set-sleep-timer
  "i" #'egaf-podcast-play-inbox
  "I" #'egaf-podcast-import-opml
  "P" #'egaf-podcast-export-opml
  "o" #'egaf-podcast
  "b" #'egaf-podcast-sidebar
  "w" #'egaf-podcast-copy-timestamp
  "T" #'egaf-podcast-mode-line-mode
  "<" #'egaf-podcast-prev-chapter
  ">" #'egaf-podcast-next-chapter)

;;;; Headless & GUI Instance Resolution

(defun egaf-podcast-app (&optional ensure)
  "Return live `egaf-podcast' `egaf-app' instance, or nil when inactive.
When ENSURE is `'gui' or `:gui', opens or promotes the GUI window.
When ENSURE is any other non-nil value (such as t), silently starts
`egaf-podcast' in headless background mode if not already running."
  (let ((active (or (egaf-app-find 'egaf-podcast)
                    (egaf-app-find 'egaf-podcast-sidebar))))
    (cond
     ((memq ensure '(gui :gui))
      (egaf-app-ensure 'egaf-podcast))
     (active
      active)
     (ensure
      (egaf-app-ensure 'egaf-podcast :headless t))
     (t nil))))

(defun egaf-podcast--client (app)
  "Return `egaf-podcast-client' attached to APP."
  (and app (egaf-untracked (egaf-get app :client))))

(defun egaf-podcast--truncate-str (str max-len)
  "Truncate STR cleanly to MAX-LEN characters with ellipsis."
  (let ((s (string-trim (or str ""))))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

;;;; 1. Pure-Data Domain Queries

(defun egaf-podcast-current-episode (&optional app)
  "Return pure-data plist snapshot of the active podcast episode, or nil."
  (when-let* ((a (or app (egaf-podcast-app t)))
              (ep (egaf-untracked (egaf-get a :current-episode))))
    (list :eid (plist-get ep :eid)
          :pid (plist-get ep :pid)
          :feed-url (or (plist-get ep :feed-url) "")
          :title (or (plist-get ep :title) "")
          :podcast-title (or (plist-get ep :podcast-title) "")
          :play-state (egaf-untracked (egaf-get a :play-state))
          :pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))
          :duration (float (or (egaf-untracked (egaf-get a :dur-sec)) 0.0))
          :speed (float (or (egaf-untracked (egaf-get a :playback-speed)) 1.0))
          :volume (float (or (egaf-untracked (egaf-get a :volume)) 75.0))
          :muted (not (null (egaf-untracked (egaf-get a :muted))))
          :trim-silence (not (null (egaf-untracked (egaf-get a :trim-silence))))
          :voice-boost (not (null (egaf-untracked (egaf-get a :voice-boost))))
          :favorited (not (null (plist-get ep :favorited)))
          :is-finished (not (null (plist-get ep :is-finished)))
          :audio-url (or (plist-get ep :audio-url) "")
          :cover (or (plist-get ep :cover) ""))))

(defun egaf-podcast-current-transcript-line (&optional app)
  "Return pure-data plist for the active transcript segment, or nil."
  (when-let* ((a (or app (egaf-podcast-app t)))
              (lines (egaf-untracked (egaf-get a :transcript-lines))))
    (let* ((pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0)))
           (idx (egaf-podcast-api-active-transcript-index lines pos)))
      (when (and (>= idx 0) (< idx (length lines)))
        (let ((entry (nth idx lines)))
          (list :text (cdr entry)
                :sec (car entry)
                :index idx))))))

(defun egaf-podcast-queue (&optional app)
  "Return list of episode plists in the active podcast playback queue."
  (when-let* ((a (or app (egaf-podcast-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :queue)))))

(defun egaf-podcast-subscriptions (&optional app)
  "Return list of subscribed open-RSS podcast plists loaded in `egaf-podcast'."
  (when-let* ((a (or app (egaf-podcast-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :subscriptions)))))

;;;; 2. Interactive Playback, DSP, RSS & OPML Commands

(defun egaf-podcast-play-pause ()
  "Toggle podcast playback globally from any Emacs buffer."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-toggle-play (egaf-podcast--client a) a)))

(defun egaf-podcast-play ()
  "Start or resume podcast playback idempotently."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (unless (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
      (egaf-podcast-api-toggle-play (egaf-podcast--client a) a))))

(defun egaf-podcast-pause ()
  "Pause podcast playback idempotently if currently playing."
  (interactive)
  (let ((a (egaf-podcast-app nil)))
    (when (and a (eq (egaf-untracked (egaf-get a :play-state)) 'playing))
      (egaf-podcast-api-toggle-play (egaf-podcast--client a) a))))

(defun egaf-podcast-next ()
  "Skip to the next episode in the podcast queue."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-step (egaf-podcast--client a) a 1)))

(defun egaf-podcast-prev ()
  "Return to the previous episode in the podcast queue."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-step (egaf-podcast--client a) a -1)))

(defun egaf-podcast-seek (seconds &optional relative)
  "Seek podcast playback to SECONDS (or by delta when RELATIVE is non-nil)."
  (interactive "n跳转秒数: ")
  (let ((a (egaf-podcast-app t)))
    (if relative
        (egaf-podcast-api-seek-relative (egaf-podcast--client a) a seconds)
      (egaf-podcast-api-seek (egaf-podcast--client a) a seconds))))

(defun egaf-podcast-seek-backward ()
  "Rewind playback by `egaf-podcast-seek-backward-seconds' (default 15s)."
  (interactive)
  (let ((a (egaf-podcast-app t))
        (step (float (or (and (boundp 'egaf-podcast-seek-backward-seconds)
                              egaf-podcast-seek-backward-seconds)
                         15.0))))
    (egaf-podcast-api-seek-relative (egaf-podcast--client a) a (- step))))

(defun egaf-podcast-seek-forward ()
  "Advance playback by `egaf-podcast-seek-forward-seconds' (default 30s)."
  (interactive)
  (let ((a (egaf-podcast-app t))
        (step (float (or (and (boundp 'egaf-podcast-seek-forward-seconds)
                              egaf-podcast-seek-forward-seconds)
                         30.0))))
    (egaf-podcast-api-seek-relative (egaf-podcast--client a) a step)))

(defun egaf-podcast-prev-chapter ()
  "Seek to the previous Shownotes chapter of the active episode."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-step-chapter (egaf-podcast--client a) a -1)))

(defun egaf-podcast-next-chapter ()
  "Seek to the next Shownotes chapter of the active episode."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-step-chapter (egaf-podcast--client a) a 1)))

(defun egaf-podcast-toggle-mute ()
  "Toggle audio mute state globally."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-toggle-mute (egaf-podcast--client a) a)))

(defun egaf-podcast-toggle-trim-silence ()
  "Toggle native `mpv' silence-trimming DSP filter (`silenceremove')."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ts (not (egaf-untracked (egaf-get a :trim-silence))))
         (vb (egaf-untracked (egaf-get a :voice-boost))))
    (egaf-podcast-api-set-audio-filters (egaf-podcast--client a) a ts vb)))

(defun egaf-podcast-toggle-voice-boost ()
  "Toggle native `mpv' podcast vocal compressor & presence boost filter."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ts (egaf-untracked (egaf-get a :trim-silence)))
         (vb (not (egaf-untracked (egaf-get a :voice-boost)))))
    (egaf-podcast-api-set-audio-filters (egaf-podcast--client a) a ts vb)))

(defun egaf-podcast-set-volume (percent)
  "Set podcast playback volume to PERCENT (`0..100')."
  (interactive "n设置音量 (0-100): ")
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-set-volume (egaf-podcast--client a) a percent)))

(defun egaf-podcast-set-speed (speed)
  "Set podcast playback speed multiplier SPEED (`0.5..3.0')."
  (interactive
   (list (string-to-number
          (completing-read "播放倍速: "
                           '("0.8" "1.0" "1.25" "1.5" "1.75" "2.0" "2.5")
                           nil nil nil nil "1.25"))))
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-set-speed (egaf-podcast--client a) a speed)))

(defun egaf-podcast-set-font (preset)
  "Switch `egaf-podcast' typography to font combination PRESET."
  (interactive
   (let* ((entries (or egaf-podcast-font-presets egaf-typography-presets))
          (choices
           (cl-loop for (sym . pl) in entries
                    for hint = (or (plist-get pl :hint) (plist-get pl :desc) "")
                    collect (cons (if (string-empty-p hint)
                                      (format "%s (%s)" (plist-get pl :label) sym)
                                    (format "%s : %s (%s)"
                                            (plist-get pl :label) hint sym))
                                  sym)))
          (picked (completing-read "选择播客排版字体: "
                                   (mapcar #'car choices) nil t)))
     (list (or (alist-get picked choices nil nil #'equal) 'wenkai))))
  (let* ((a (egaf-podcast-app 'gui))
         (raw (if (or (symbolp preset) (consp preset))
                  preset
                (intern (format "%s" preset))))
         (norm (if (symbolp raw) (egaf-normalize-typography-id raw) raw))
         (meta (egaf-typography-preset norm))
         (hint (or (plist-get meta :hint) (plist-get meta :desc) "")))
    (when a
      (egaf-podcast-ui-apply-style a nil norm)
      (egaf-podcast-api-save-local-queue a)
      (egaf-podcast-api-notify
       a (if (string-empty-p hint)
             (format "已切换字体：%s" (or (plist-get meta :label) norm))
           (format "已切换字体：%s（%s）"
                   (or (plist-get meta :label) norm) hint))
       'info 1.8))))

(defun egaf-podcast-set-sleep-timer (&optional mode)
  "Configure sleep timer MODE (`nil', `after-episode', or minutes integer)."
  (interactive
   (let ((choice (completing-read
                  "睡眠定时: "
                  '("本集播完暂停" "15 分钟" "30 分钟" "45 分钟" "60 分钟" "关闭定时")
                  nil t)))
     (list (pcase choice
             ("本集播完暂停" 'after-episode)
             ("15 分钟" 15)
             ("30 分钟" 30)
             ("45 分钟" 45)
             ("60 分钟" 60)
             (_ nil)))))
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-set-sleep (egaf-podcast--client a) a mode)))

(defun egaf-podcast-favorite-current ()
  "Toggle local favorite bookmark status on the currently active episode."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (if-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
        (egaf-podcast-api-toggle-favorite (egaf-podcast--client a) a ep)
      (message "当前没有正在收听的播客单集"))))

(defun egaf-podcast-bookmark-current ()
  "Mark the current playback timestamp as a local episode bookmark."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (egaf-podcast-api-add-bookmark (egaf-podcast--client a) a)))

(defun egaf-podcast-mark-current-finished ()
  "Toggle finished status on the currently active episode."
  (interactive)
  (let ((a (egaf-podcast-app t)))
    (if-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
        (egaf-podcast-api-mark-finished
         (egaf-podcast--client a) a ep (not (plist-get ep :is-finished)))
      (message "当前没有正在收听的播客单集"))))

(defun egaf-podcast-add-feed (&optional url)
  "Subscribe to RSS feed URL (or open the GUI subscription modal when nil)."
  (interactive)
  (if (and (stringp url) (not (string-empty-p (string-trim url))))
      (let ((a (egaf-podcast-app t)))
        (egaf-podcast-api-add-feed (egaf-podcast--client a) a url))
    (let ((a (egaf-podcast-app 'gui)))
      (when a
        (egaf-podcast-ui--open-add-feed a)))))

(defun egaf-podcast-import-opml (&optional file)
  "Import open-RSS podcast subscriptions from OPML 2.0 FILE."
  (interactive
   (list (read-file-name "导入 OPML 订阅文件: " nil nil t nil
                         (lambda (f)
                           (or (file-directory-p f)
                               (string-match-p "\\.\\(opml\\|xml\\)\\'" f))))))
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((a (egaf-podcast-app t)))
      (egaf-podcast-api-import-opml (egaf-podcast--client a) a file))))

(defun egaf-podcast-export-opml (&optional file)
  "Export local RSS subscriptions to OPML 2.0 FILE."
  (interactive
   (list (read-file-name "导出 OPML 到文件: "
                         "~/" "egaf-podcast-subscriptions.opml" nil
                         "egaf-podcast-subscriptions.opml")))
  (let ((target (or (and (stringp file) (not (string-empty-p file)) file)
                    (expand-file-name "subscriptions.opml"
                                      (egaf-podcast-api--local-dir))))
        (a (egaf-podcast-app t)))
    (egaf-podcast-api-export-opml (egaf-podcast--client a) a target)))

(defun egaf-podcast-play-url (url-or-eid)
  "Play any public audio URL, RSS feed, or public share URL-OR-EID directly."
  (interactive "s播客单集链接或 RSS 地址: ")
  (let ((a (egaf-podcast-app t)))
    (if (or (string-prefix-p "http://" url-or-eid)
            (string-prefix-p "https://" url-or-eid))
        (egaf-podcast-api-add-feed (egaf-podcast--client a) a url-or-eid)
      (egaf-podcast-api-play-by-id (egaf-podcast--client a) a url-or-eid))))

(defun egaf-podcast-play-inbox ()
  "Play the newest episode from the local open-RSS subscription inbox."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (cl (egaf-podcast--client a))
         (inbox (egaf-untracked (egaf-get a :inbox))))
    (if inbox
        (egaf-podcast-api-play-episode cl a (car inbox) inbox)
      (egaf-podcast-api-load-home cl a)
      (message "正在同步开放 RSS 订阅收件箱…"))))

(defun egaf-podcast--omnibox-items (app)
  "Build searchable Omnibox candidate items across chapters, bookmarks & library."
  (let ((out nil)
        (seen (make-hash-table :test #'equal)))
    ;; 1. Current episode chapters
    (dolist (ch (egaf-untracked (egaf-get app :current-chapters)))
      (push (list :kind 'chapter
                  :badge "章节"
                  :title (format "[%s] %s" (plist-get ch :time)
                                 (plist-get ch :label))
                  :sub "当前单集章节 · 回车跳秒"
                  :sec (plist-get ch :sec))
            out))
    ;; 2. Cross-episode timestamp bookmarks
    (dolist (bm (egaf-untracked (egaf-get app :all-bookmarks)))
      (let* ((ep (plist-get bm :episode))
             (sec (or (plist-get bm :sec) 0))
             (lbl (string-trim (or (plist-get bm :label) ""))))
        (push (list :kind 'bookmark
                    :badge "书签"
                    :title (format "★ [%s] %s"
                                   (egaf-podcast-api-format-sec sec)
                                   (if (string-empty-p lbl)
                                       (or (and ep (plist-get ep :title)) "")
                                     lbl))
                    :sub (or (and ep (plist-get ep :podcast-title)) "时间点书签")
                    :eid (plist-get bm :eid)
                    :sec sec
                    :object ep)
              out)))
    ;; 3. Play queue
    (dolist (ep (egaf-untracked (egaf-get app :queue)))
      (let ((k (concat "ep:" (plist-get ep :eid))))
        (unless (gethash k seen)
          (puthash k t seen)
          (push (list :kind 'episode :badge "待播"
                      :title (plist-get ep :title)
                      :sub (format "%s · %s"
                                   (or (plist-get ep :podcast-title) "")
                                   (or (plist-get ep :duration-str) ""))
                      :object ep)
                out))))
    ;; 4. Subscriptions
    (dolist (pod (egaf-untracked (egaf-get app :subscriptions)))
      (let ((k (concat "pod:" (plist-get pod :pid))))
        (unless (gethash k seen)
          (puthash k t seen)
          (push (list :kind 'podcast
                      :badge (if (plist-get pod :starred) "星标" "订阅")
                      :title (plist-get pod :title)
                      :sub (format "%s · %d 集" (or (plist-get pod :author) "")
                                   (or (plist-get pod :episode-count) 0))
                      :object pod)
                out))))
    ;; 5. Inbox, Favorites & History
    (dolist (src (list (cons "更新" (egaf-untracked (egaf-get app :inbox)))
                       (cons "收藏" (egaf-untracked (egaf-get app :favorites)))
                       (cons "历史" (egaf-untracked (egaf-get app :history)))))
      (dolist (ep (cdr src))
        (let ((k (concat "ep:" (plist-get ep :eid))))
          (unless (gethash k seen)
            (puthash k t seen)
            (push (list :kind 'episode :badge (car src)
                        :title (plist-get ep :title)
                        :sub (format "%s · %s"
                                     (or (plist-get ep :podcast-title) "")
                                     (or (plist-get ep :duration-str) ""))
                        :object ep)
                  out)))))
    (nreverse out)))

(defun egaf-podcast-quick-jump ()
  "Open centered GPU Omnibox across chapters, bookmarks, queue & subscriptions."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (cl (egaf-podcast--client a))
         (all-items (egaf-podcast--omnibox-items a))
         (cap-items (lambda (lst)
                      (if (> (length lst) 60) (cl-subseq lst 0 60) lst))))
    (egaf-ui-omnibox-open
     :name 'egaf-podcast-omnibox
     :host-app (when (and a (not (egaf-headless-p a))) a)
     :placeholder "搜索章节、书签、待播队列、已订阅播客，或输入新词搜公开目录…"
     :empty-text "无本机匹配项（按 RET 可在公开播客目录中搜索）"
     :footer-hint "RET 播放/跳转 · C-n/C-p 选择"
     :items (funcall cap-items all-items)
     :status-fn
     (lambda (q n searching)
       (cond
        (searching "搜索中…")
        ((string-empty-p (string-trim (or q "")))
         (format "显示前 %d / 共 %d 项（输入关键词过滤全部）"
                 n (length all-items)))
        (t (format "匹配 %d 项" n))))
     :query-fn
     (lambda (q deliver)
       (let* ((trimmed (string-trim (or q "")))
              (lq (downcase trimmed))
              (hits (if (string-empty-p lq)
                        all-items
                      (cl-remove-if-not
                       (lambda (it)
                         (or (string-search lq (downcase
                                                (or (plist-get it :title) "")))
                             (string-search lq (downcase
                                                (or (plist-get it :sub) "")))
                             (string-search lq (downcase
                                                (or (plist-get it :badge) "")))))
                       all-items))))
         (funcall deliver
                  (append (funcall cap-items hits)
                          (when (not (string-empty-p trimmed))
                            (list (list :kind 'web-search
                                        :badge "目录"
                                        :title (format "在开放播客目录中搜索「%s」"
                                                       trimmed)
                                        :sub "直连公开 RSS 目录"
                                        :query trimmed)))))))
     :render-item
     (lambda (it _idx _sel st _papp _commit)
       (list
        (egaf-box :flex-shrink 0.0
          (egaf-ui-badge (or (plist-get it :badge) "") :size 'xs
                         :variant (if (memq (plist-get it :kind)
                                            '(chapter bookmark))
                                      'info 'neutral)
                         :style st))
        (egaf-hstack :flex 1.0 :gap 6.0 :align 'center :overflow 'hidden
          (egaf-text (or (plist-get it :title) "") :width 'fill :size 12.5
                     :weight 'medium
                     :color (egaf-style-get st :text) :ellipsis t))
        (egaf-text (or (plist-get it :sub) "") :size 11.0 :max-width 190.0
                   :flex-shrink 0.0
                   :color (egaf-style-get st :text-muted) :ellipsis t)))
     :on-select
     (lambda (it &rest _)
       (when it
         (pcase (plist-get it :kind)
           ('chapter
            (egaf-podcast-api-seek cl a (plist-get it :sec))
            (egaf-podcast-play))
           ('bookmark
            (let ((ep (plist-get it :object))
                  (sec (plist-get it :sec)))
              (if (and ep (not (string-empty-p
                                (or (plist-get ep :audio-url) ""))))
                  (egaf-podcast-api-play-episode cl a ep nil sec)
                (egaf-podcast-api-play-by-id cl a (plist-get it :eid) sec))))
           ('podcast
            (let ((gui (egaf-podcast-app 'gui)))
              (egaf-podcast-ui--open-podcast gui (plist-get it :object))))
           ('web-search
            (let ((gui (egaf-podcast-app 'gui)))
              (egaf-podcast-api-search
               (egaf-podcast--client gui) gui (plist-get it :query))))
           ('episode
            (egaf-podcast-api-play-episode cl a (plist-get it :object)))))))))

(defun egaf-podcast-goto (view)
  "Open or focus `egaf-podcast' GUI at VIEW (`discover', `subscriptions', etc.)."
  (interactive
   (list (intern (completing-read
                  "跳转播客视图: "
                  '("discover" "charts" "categories" "podcasts"
                    "subscriptions" "profile" "settings"
                    "history" "favorites" "bookmarks" "downloads")
                  nil t))))
  (let ((a (egaf-podcast-app 'gui)))
    (when a
      (egaf-podcast-ui--select-nav a view))))

(defun egaf-podcast-settings ()
  "Open the `egaf-podcast' graphical preferences view."
  (interactive)
  (egaf-podcast-goto 'settings))

(defun egaf-podcast-quit ()
  "Sync progress, stop background `mpv', and close `egaf-podcast' buffers."
  (interactive)
  (let ((egaf-podcast--quitting t))
    (when (bound-and-true-p egaf-podcast-mode-line-mode)
      (egaf-podcast-mode-line-mode -1))
    (dolist (sym '(egaf-podcast egaf-podcast-sidebar))
      (when-let* ((a (egaf-app-find sym)))
        (let ((cl (egaf-podcast--client a))
              (buf (egaf-app-buffer a)))
          (egaf-podcast-api--record-progress cl a t)
          (egaf-podcast-api-quit-mpv cl)
          (egaf-unmount a)
          (when (buffer-live-p buf)
            (kill-buffer buf)))))
    (message "已退出播客客户端并停止后台播放")))

;;;; 3. Native Emacs Shownotes / Transcript / Org Notes Buffers & Mode-Line

(defun egaf-podcast--seek-timestamp-on-line ()
  "Seek `egaf-podcast' to timestamp property or `[MM:SS]' on current line."
  (let* ((prop (get-text-property (line-beginning-position) 'egaf-podcast-sec))
         (line (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position)))
         (sec (or prop
                  (and (string-match
                        "\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)"
                        line)
                       (egaf-podcast-api-parse-timestamp-str
                        (match-string 1 line))))))
    (if (numberp sec)
        (progn
          (egaf-podcast-seek sec)
          (egaf-podcast-play)
          (message "已跳转至 %s" (egaf-podcast-api-format-sec sec)))
      (message "当前行没有可跳转的时间戳"))))

(defun egaf-podcast-shownotes-buffer ()
  "Open current Shownotes in `*Podcast Shownotes*' (`RET' seeks)."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (message "当前没有选中的播客单集")
      (let* ((clean (egaf-podcast-api-clean-shownotes (plist-get ep :shownotes)))
             (chapters (or (egaf-untracked (egaf-get a :current-chapters))
                           (egaf-podcast-api-extract-timestamps
                            clean (plist-get ep :duration))))
             (km (make-sparse-keymap))
             (body
              (concat
               (propertize (or (plist-get ep :title) "") 'face 'bold) "\n"
               (propertize (format "%s · %s · 时长 %s\n"
                                   (or (plist-get ep :podcast-title) "")
                                   (or (plist-get ep :pub-date) "")
                                   (or (plist-get ep :duration-str) ""))
                           'face 'shadow)
               (make-string 56 ?─) "\n"
               (if chapters
                   (concat
                    (propertize "章节时间点（按 RET 跳秒起播）\n" 'face 'bold)
                    (mapconcat
                     (lambda (ch)
                       (propertize
                        (format "  [%s]  %s"
                                (plist-get ch :time)
                                (plist-get ch :label))
                        'egaf-podcast-sec (plist-get ch :sec)))
                     chapters "\n")
                    "\n" (make-string 56 ?─) "\n\n")
                 "\n")
               (if (string-empty-p clean) "（本集暂无 Shownotes）" clean)
               "\n")))
        (keymap-set km "RET"
                    (lambda () (interactive) (egaf-podcast--seek-timestamp-on-line)))
        (keymap-set km "SPC" #'egaf-podcast-play-pause)
        (keymap-set km "O" #'egaf-podcast-org-insert-link)
        (egaf-open-text-view
         "*Podcast Shownotes*"
         body
         :keymap km
         :header-line
         "播客 Shownotes · RET 跳转时间戳 · SPC 播放/暂停 · O 插入 Org 链接 · q 关闭")))))

(defun egaf-podcast-transcript-buffer ()
  "Open timestamped transcript in `*Podcast Transcript*' (`RET' seeks)."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode))))
         (lines (and a (egaf-untracked (egaf-get a :transcript-lines)))))
    (cond
     ((null ep)
      (message "当前没有选中的播客单集"))
     ((null lines)
      (message "当前单集暂无本地文稿，可在播放页文稿面板点击「启动语音转写」"))
     (t
      (let* ((pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0)))
             (active-idx (max 0 (egaf-podcast-api-active-transcript-index
                                 lines pos)))
             (km (make-sparse-keymap))
             (idx 0)
             (formatted
              (mapconcat
               (lambda (seg)
                 (let* ((cur-p (= idx active-idx))
                        (row (format "[%s]  %s"
                                     (egaf-podcast-api-format-sec (car seg))
                                     (cdr seg))))
                   (setq idx (1+ idx))
                   (propertize row
                               'egaf-podcast-sec (car seg)
                               'face (if cur-p 'bold 'default))))
               lines "\n")))
        (keymap-set km "RET"
                    (lambda () (interactive) (egaf-podcast--seek-timestamp-on-line)))
        (keymap-set km "SPC" #'egaf-podcast-play-pause)
        (keymap-set km "O" #'egaf-podcast-org-insert-link)
        (egaf-open-text-view
         "*Podcast Transcript*"
         (concat (propertize (format "%s : %s\n\n"
                                     (or (plist-get ep :podcast-title) "")
                                     (or (plist-get ep :title) ""))
                             'face 'bold)
                 formatted "\n")
         :keymap km
         :line (+ 3 active-idx)
         :header-line
         "时间轴文稿 · RET 跳秒起播 · SPC 播放/暂停 · O 插入 Org 链接 · q 关闭"))))))

(defun egaf-podcast-copy-timestamp ()
  "Copy current episode URL/title and timestamp reference to `kill-ring'."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (message "当前没有正在收听的播客单集")
      (let* ((pos (round (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))))
             (ts (egaf-podcast-api-format-sec pos))
             (tl (egaf-podcast-current-transcript-line a))
             (snippet (and tl (plist-get tl :text)))
             (link (let ((s (or (plist-get ep :share-url) ""))
                         (au (or (plist-get ep :audio-url) "")))
                     (cond ((not (string-empty-p s)) (concat " " s))
                           ((not (string-empty-p au)) (concat " " au))
                           (t ""))))
             (str (format "%s《%s》[%s]%s%s"
                          (or (plist-get ep :podcast-title) "")
                          (or (plist-get ep :title) "")
                          ts
                          (if snippet (format " 「%s」" snippet) "")
                          link)))
        (kill-new str)
        (message "已复制时间戳引用：%s" str)))))

(defun egaf-podcast--format-org-link (ep pos &optional quote-text)
  "Format Org `[[podcast:episode:EID@POS][...]]' link string for EP at POS."
  (let* ((eid (plist-get ep :eid))
         (sec (round (float (or pos 0.0))))
         (ts (egaf-podcast-api-format-sec sec))
         (desc (format "%s · %s [%s]%s"
                       (or (plist-get ep :podcast-title) "播客")
                       (egaf-podcast--truncate-str (plist-get ep :title) 28)
                       ts
                       (if (and (stringp quote-text)
                                (not (string-empty-p quote-text)))
                           (format " %s"
                                   (egaf-podcast--truncate-str quote-text 26))
                         ""))))
    (format "[[podcast:episode:%s@%d][%s]]" eid sec desc)))

(defun egaf-podcast-copy-org-link (&optional sec quote-text ep-override)
  "Copy Org `[[podcast:episode:<eid>@<sec>][...]]' link to `kill-ring'."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (or ep-override
                 (and a (egaf-untracked (egaf-get a :current-episode))))))
    (if (null ep)
        (message "当前没有正在播放的播客单集")
      (let* ((pos (or sec (egaf-untracked (egaf-get a :pos-sec)) 0.0))
             (q (or quote-text
                    (when-let* ((tl (and (null ep-override)
                                         (egaf-podcast-current-transcript-line a))))
                      (plist-get tl :text))))
             (link (egaf-podcast--format-org-link ep pos q)))
        (kill-new link)
        (egaf-podcast-api-notify
         a "已复制 Org 时间戳链接，可直接 C-y 粘贴" 'success 2.0)
        (message "已复制 Org 链接：%s" link)
        link))))

(defun egaf-podcast-org-open-link (path)
  "Follow an Org `podcast:' link PATH (`episode:<eid>@<sec>' or `podcast:<pid>')."
  (let ((a (egaf-podcast-app t)))
    (cond
     ((string-match "\\`podcast:\\([^@]+\\)" path)
      (let ((gui (egaf-podcast-app 'gui)))
        (egaf-set gui :nav 'podcast-detail)
        (egaf-podcast-api-open-podcast
         (egaf-podcast--client gui) gui (match-string 1 path))))
     ((string-match "\\`\\(?:episode:\\)?\\([^@]+\\)\\(?:@\\([0-9.]+\\)\\)?" path)
      (let* ((raw-id (match-string 1 path))
             (sec (and (match-string 2 path)
                       (string-to-number (match-string 2 path))))
             (eid (if (string-match-p "\\`[0-9a-fA-F]\\{24\\}\\'" raw-id)
                      (concat "https://www.xiaoyuzhoufm.com/episode/" raw-id)
                    raw-id)))
        (if (string-prefix-p "http" eid)
            (egaf-podcast-api-add-feed (egaf-podcast--client a) a eid)
          (egaf-podcast-api-play-by-id (egaf-podcast--client a) a eid sec))))
     (t
      (user-error "无法解析播客 Org 链接: %s" path)))))

(defun egaf-podcast-org-insert-link (&optional no-quote)
  "Insert an Org `[[podcast:episode:<eid>@<sec>][...]]' timestamp link at point.
With prefix arg NO-QUOTE, omit any active transcript quote."
  (interactive "P")
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (user-error "当前没有正在播放的播客单集")
      (let* ((pos (egaf-untracked (egaf-get a :pos-sec)))
             (tl (and (not no-quote) (egaf-podcast-current-transcript-line a)))
             (link (egaf-podcast--format-org-link
                    ep pos (and tl (plist-get tl :text)))))
        (if (or buffer-read-only (derived-mode-p 'egaf-mode))
            (progn
              (kill-new link)
              (when a
                (egaf-podcast-api-notify
                 a "已复制 Org 时间戳链接，可直接 C-y 粘贴" 'success 2.0))
              (unless noninteractive
                (message "已复制 Org 链接：%s" link))
              link)
          (insert link)
          link)))))

(defun egaf-podcast-org-store-link ()
  "Store an Org `podcast:' link for the active `egaf-podcast' episode or buffer."
  (when (or (derived-mode-p 'egaf-mode)
            (string-prefix-p "*Podcast " (buffer-name)))
    (when-let* ((a (egaf-podcast-app nil))
                (ep (egaf-untracked (egaf-get a :current-episode)))
                (eid (plist-get ep :eid)))
      (let* ((pos (round (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))))
             (ts (egaf-podcast-api-format-sec pos))
             (desc (format "%s · %s [%s]"
                           (or (plist-get ep :podcast-title) "播客")
                           (egaf-podcast--truncate-str (plist-get ep :title) 32)
                           ts)))
        (when (fboundp 'org-link-store-props)
          (org-link-store-props
           :type "podcast"
           :link (format "podcast:episode:%s@%d" eid pos)
           :description desc)
          t)))))

(defun egaf-podcast-capture-clip (&optional sec quote-text)
  "Append ±20s transcript excerpt & Org link to `egaf-podcast-notes-file'."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (message "当前没有正在播放的播客单集")
      (let* ((notes-path (expand-file-name
                          (or (and (boundp 'egaf-podcast-notes-file)
                                   (stringp egaf-podcast-notes-file)
                                   egaf-podcast-notes-file)
                              (expand-file-name "notes.org"
                                                (egaf-podcast-api--local-dir)))))
             (eid (plist-get ep :eid))
             (pos (float (or sec (egaf-untracked (egaf-get a :pos-sec)) 0.0)))
             (pos-int (round pos))
             (ts (egaf-podcast-api-format-sec pos-int))
             (tlines (egaf-untracked (egaf-get a :transcript-lines)))
             (excerpt
              (cond
               ((and (stringp quote-text) (not (string-empty-p quote-text)))
                quote-text)
               (tlines
                (let* ((lo (max 0.0 (- pos 20.0)))
                       (hi (+ pos 20.0))
                       (near (cl-loop for seg in tlines
                                      when (and (>= (car seg) lo)
                                                (<= (car seg) hi))
                                      collect (cdr seg))))
                  (if near
                      (string-join near "\n")
                    (or (plist-get (egaf-podcast-current-transcript-line a)
                                   :text)
                        ""))))
               (t "")))
             (link (egaf-podcast--format-org-link ep pos-int nil))
             (entry (concat
                     (format "* %s · %s [%s]\n"
                             (or (plist-get ep :podcast-title) "播客")
                             (or (plist-get ep :title) "")
                             ts)
                     (format "  - 链接: [[podcast:episode:%s@%d][%s @ %s]]\n"
                             eid pos-int (or (plist-get ep :title) "单集") ts)
                     (format "  - 记录时间: %s\n"
                             (format-time-string "[%Y-%m-%d %a %H:%M]"))
                     (if (not (string-empty-p (string-trim excerpt)))
                         (format "  #+begin_quote\n  %s\n  #+end_quote\n"
                                 (replace-regexp-in-string
                                  "\n" "\n  " (string-trim excerpt)))
                       "")
                     "\n"))
             (payload (list :episode ep :sec pos-int :time ts
                            :link link :excerpt excerpt :org entry)))
        (make-directory (file-name-directory notes-path) t)
        (let ((coding-system-for-write 'utf-8-unix))
          (write-region entry nil notes-path t 'silent))
        (kill-new entry)
        (egaf-podcast-api-add-bookmark
         (egaf-podcast--client a) a
         (when (not (string-empty-p (string-trim excerpt)))
           (egaf-podcast--truncate-str (car (split-string excerpt "\n" t)) 40)))
        (run-hook-with-args 'egaf-podcast-capture-hook payload)
        (egaf-podcast-api-notify
         a (format "已摘录 [%s] 至 %s 与剪贴板"
                   ts (file-name-nondirectory notes-path))
         'success 2.2)
        payload))))

(defun egaf-podcast-export-notes (&optional file)
  "Export current episode Shownotes, chapters, bookmarks & transcript to Org.
When FILE is non-nil, writes to FILE; otherwise opens `*Podcast Notes*'."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (user-error "当前没有选中的播客单集")
      (let* ((eid (plist-get ep :eid))
             (title (or (plist-get ep :title) "未命名单集"))
             (pod (or (plist-get ep :podcast-title) ""))
             (clean (egaf-podcast-api-clean-shownotes (plist-get ep :shownotes)))
             (chs (or (egaf-untracked (egaf-get a :current-chapters))
                      (egaf-podcast-api-extract-timestamps
                       clean (plist-get ep :duration))))
             (bms (egaf-untracked (egaf-get a :bookmarks)))
             (tlines (egaf-untracked (egaf-get a :transcript-lines)))
             (doc
              (concat
               (format "#+TITLE: %s : %s\n" pod title)
               (format "#+DATE: %s\n"
                       (or (plist-get ep :pub-date)
                           (format-time-string "%Y-%m-%d")))
               (format "#+PROPERTY: PODCAST_EID %s\n\n" eid)
               (format "- 节目：%s\n- 单集：[[podcast:episode:%s@0][%s]]\n- 时长：%s\n\n"
                       pod eid title (or (plist-get ep :duration-str) ""))
               (when chs
                 (concat "* 章节时间点\n"
                         (mapconcat
                          (lambda (ch)
                            (format "- [[podcast:episode:%s@%d][%s]] %s"
                                    eid (round (plist-get ch :sec))
                                    (plist-get ch :time) (plist-get ch :label)))
                          chs "\n")
                         "\n\n"))
               (when bms
                 (concat "* 本地书签节点\n"
                         (mapconcat
                          (lambda (bm)
                            (let ((s (round (float (or (plist-get bm :sec) 0))))
                                  (lbl (string-trim (or (plist-get bm :label) ""))))
                              (format "- [[podcast:episode:%s@%d][%s]]%s"
                                      eid s (egaf-podcast-api-format-sec s)
                                      (if (string-empty-p lbl) ""
                                        (concat " " lbl)))))
                          bms "\n")
                         "\n\n"))
               "* Shownotes\n"
               (if (string-empty-p clean) "（无）" clean)
               "\n\n"
               (when tlines
                 (concat "* 时间轴文稿\n"
                         (mapconcat
                          (lambda (seg)
                            (let ((s (round (car seg))))
                              (format "- [[podcast:episode:%s@%d][%s]] %s"
                                      eid s (egaf-podcast-api-format-sec s)
                                      (cdr seg))))
                          tlines "\n")
                         "\n")))))
        (if (and (stringp file) (not (string-empty-p file)))
            (progn
              (with-temp-buffer
                (insert doc)
                (write-region (point-min) (point-max)
                              (expand-file-name file) nil 'silent))
              (message "已导出播客 Org 笔记至 %s" file))
          (egaf-open-text-view
           "*Podcast Notes*" doc
           :mode (if (fboundp 'org-mode) #'org-mode #'special-mode)
           :header-line
           "播客单集 Org 笔记 · C-c C-o 跳秒播放 · C-x C-w 保存文件 · q 关闭"))))))

(defun egaf-podcast-summarize-current ()
  "Run optional `egaf-podcast-summarize-function' on active episode & transcript."
  (interactive)
  (let* ((a (egaf-podcast-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode))))
         (tlines (and a (egaf-untracked (egaf-get a :transcript-lines)))))
    (cond
     ((null ep) (user-error "当前没有选中的播客单集"))
     ((not (and (boundp 'egaf-podcast-summarize-function)
                (functionp egaf-podcast-summarize-function)))
      (message
       "可配置 `egaf-podcast-summarize-function' 接入自定义摘要（参数: EPISODE TRANSCRIPT-LINES）"))
     (t
      (funcall egaf-podcast-summarize-function ep tlines)))))

(with-eval-after-load 'ol
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters "podcast"
                             :follow #'egaf-podcast-org-open-link
                             :store #'egaf-podcast-org-store-link)))

(defun egaf-podcast--refresh-mode-line (&optional app)
  "Recompute `egaf-podcast--mode-line-string' from live APP state."
  (let* ((a (or app (egaf-podcast-app nil)))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (setq egaf-podcast--mode-line-string "")
      (let* ((playing (eq (egaf-untracked (egaf-get a :play-state)) 'playing))
             (vol (float (or (egaf-untracked (egaf-get a :volume)) 75.0)))
             (muted (or (egaf-untracked (egaf-get a :muted)) (<= vol 0.0)))
             (icon (cond (muted "🔇") (playing "▶") (t "⏸")))
             (pos (egaf-podcast-api-format-sec
                   (egaf-untracked (egaf-get a :pos-sec))))
             (spd (float (or (egaf-untracked (egaf-get a :playback-speed)) 1.0)))
             (tl (and egaf-podcast-mode-line-show-transcript
                      (egaf-podcast-current-transcript-line a)))
             (raw (format " 🎙%s %s [%s%s]%s "
                          icon
                          (egaf-podcast--truncate-str (plist-get ep :title) 18)
                          pos
                          (if (/= spd 1.0)
                              (format "·%s" (egaf-podcast-api-format-speed spd))
                            "")
                          (if tl
                              (format " %s"
                                      (egaf-podcast--truncate-str
                                       (plist-get tl :text) 14))
                            "")))
             (km (make-sparse-keymap)))
        (keymap-set km "<mode-line> <mouse-1>" #'egaf-podcast-play-pause)
        (keymap-set km "<mode-line> <mouse-3>" #'egaf-podcast)
        (setq egaf-podcast--mode-line-string
              (propertize
               (egaf-podcast--truncate-str raw egaf-podcast-mode-line-max-width)
               'mouse-face 'mode-line-highlight
               'help-echo "左键: 播放/暂停 · 右键: 打开播客客户端"
               'local-map km))))
    (force-mode-line-update t)))

(define-minor-mode egaf-podcast-mode-line-mode
  "Toggle live clickable podcast progress in `global-mode-string'."
  :global t
  :require 'egaf-podcast
  :group 'egaf-podcast
  (if egaf-podcast-mode-line-mode
      (progn
        (or global-mode-string (setq global-mode-string '("")))
        (unless (memq 'egaf-podcast--mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(egaf-podcast--mode-line-string))))
        (add-hook 'egaf-podcast-state-change-hook
                  #'egaf-podcast--refresh-mode-line)
        (egaf-podcast--refresh-mode-line (egaf-podcast-app t)))
    (remove-hook 'egaf-podcast-state-change-hook
                 #'egaf-podcast--refresh-mode-line)
    (setq global-mode-string
          (delq 'egaf-podcast--mode-line-string global-mode-string)
          egaf-podcast--mode-line-string "")
    (force-mode-line-update t)))

;;;; 4. Declarative Actions, Queries, Bookmarks & Centered GPU Command Panel

(defun egaf-podcast--bookmark-make (app)
  "Construct native Emacs `bookmark.el' record for APP."
  (let* ((nav (egaf-untracked (egaf-get app :nav)))
         (ep (egaf-untracked (egaf-get app :current-episode)))
         (pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))))
    (cons (if ep
              (format "播客: %s [%s]" (plist-get ep :title)
                      (egaf-podcast-api-format-sec pos))
            (format "播客 (%s)" nav))
          (list (cons 'nav nav)
                (cons 'eid (and ep (plist-get ep :eid)))
                (cons 'pos pos)))))

(defun egaf-podcast--bookmark-jump (app rec)
  "Restore `egaf-podcast' APP state from Emacs bookmark record REC."
  (when-let* ((nav (alist-get 'nav rec)))
    (egaf-set app :nav nav))
  (when-let* ((eid (alist-get 'eid rec)))
    (egaf-podcast-api-play-by-id
     (egaf-podcast--client app) app eid (alist-get 'pos rec))))

(defun egaf-podcast--actions ()
  "Return declarative `:actions' catalog for `egaf-podcast'."
  (list
   (list :play-pause
         (lambda (a) (egaf-podcast-api-toggle-play (egaf-podcast--client a) a))
         :doc "播放 / 暂停当前单集" :keys "SPC")
   (list :play (lambda (_a) (egaf-podcast-play)) :doc "开始或继续播放")
   (list :pause (lambda (_a) (egaf-podcast-pause)) :doc "暂停播放")
   (list :next
         (lambda (a) (egaf-podcast-api-step (egaf-podcast--client a) a 1))
         :doc "下一集" :keys "n")
   (list :prev
         (lambda (a) (egaf-podcast-api-step (egaf-podcast--client a) a -1))
         :doc "上一集" :keys "p")
   (list :seek-backward
         (lambda (_a) (egaf-podcast-seek-backward))
         :doc "快退 15 秒" :keys "[")
   (list :seek-forward
         (lambda (_a) (egaf-podcast-seek-forward))
         :doc "快进 30 秒" :keys "]")
   (list :seek
         (lambda (a sec &optional rel)
           (if rel
               (egaf-podcast-api-seek-relative (egaf-podcast--client a) a sec)
             (egaf-podcast-api-seek (egaf-podcast--client a) a sec)))
         :doc "跳转到指定秒数（或相对偏移）")
   (list :prev-chapter
         (lambda (a)
           (egaf-podcast-api-step-chapter (egaf-podcast--client a) a -1))
         :doc "跳转上一章节" :keys "{")
   (list :next-chapter
         (lambda (a)
           (egaf-podcast-api-step-chapter (egaf-podcast--client a) a 1))
         :doc "跳转下一章节" :keys "}")
   (list :toggle-mute
         (lambda (_a) (egaf-podcast-toggle-mute))
         :doc "静音 / 取消静音" :keys "M")
   (list :toggle-trim-silence
         (lambda (_a) (egaf-podcast-toggle-trim-silence))
         :doc "开关 mpv 静音跳过滤镜" :keys "S")
   (list :toggle-voice-boost
         (lambda (_a) (egaf-podcast-toggle-voice-boost))
         :doc "开关 mpv 人声增强滤镜" :keys "B")
   (list :toggle-audio-panel
         (lambda (a) (egaf-update a :audio-popover-open #'not))
         :doc "打开音量与音频增强面板" :keys "A")
   (list :cycle-speed
         (lambda (a) (egaf-podcast-api-cycle-speed (egaf-podcast--client a) a))
         :doc "循环切换播客倍速 (0.8x..2.5x)" :keys "v")
   (list :set-speed
         (lambda (a sp)
           (egaf-podcast-api-set-speed (egaf-podcast--client a) a sp))
         :doc "设置播放倍速 `(0.5..3.0)'")
   (list :cycle-theme
         #'egaf-podcast--cycle-theme
         :doc "循环切换原生 / 浅色 / 深空主题" :keys "t")
   (list :cycle-font
         #'egaf-podcast--cycle-font
         :doc "循环切换内置中英文字体组合" :keys "F")
   (list :refresh
         (lambda (a)
           (let ((cl (egaf-podcast--client a)))
             (egaf-podcast-api-clear-cache cl)
             (egaf-podcast-api-load-home cl a t)))
         :doc "强制刷新 RSS 订阅与发现目录" :keys "g")
   (list :focus-search
         (lambda (a)
           (let ((gui (if (egaf-headless-p a) (egaf-podcast-app 'gui) a)))
             (when gui (egaf-focus gui 'pod-search-input))))
         :doc "聚焦顶部播客与单集搜索框" :keys "/")
   (list :set-font
         (lambda (a preset)
           (let ((spec (if (or (symbolp preset) (consp preset))
                           preset
                         (intern (format "%s" preset)))))
             (egaf-podcast-ui-apply-style a nil spec)
             (egaf-podcast-api-save-local-queue a)))
         :doc "切换到指定中英文字体组合")
   (list :open-settings
         (lambda (a)
           (if (egaf-headless-p a)
               (egaf-podcast-settings)
             (egaf-podcast-ui-toggle-settings a)))
         :doc "打开或关闭播客偏好设置视图" :keys ",")
   (list :adjust-volume
         (lambda (a d)
           (egaf-podcast-api-adjust-volume (egaf-podcast--client a) a d))
         :doc "增减音量百分比")
   (list :favorite-current
         (lambda (_a) (egaf-podcast-favorite-current))
         :doc "收藏 / 取消收藏当前单集" :keys "f")
   (list :bookmark-current
         (lambda (_a) (egaf-podcast-bookmark-current))
         :doc "将当前秒标记为本地时间点书签" :keys "m")
   (list :mark-finished
         (lambda (_a) (egaf-podcast-mark-current-finished))
         :doc "标记当前单集为已听完 / 未听")
   (list :add-feed
         (lambda (a &optional url)
           (if url
               (egaf-podcast-api-add-feed (egaf-podcast--client a) a url)
             (egaf-podcast-ui--open-add-feed a)))
         :doc "添加 RSS 订阅源或打开 OPML 窗口" :keys "a")
   (list :toggle-player
         (lambda (a)
           (let ((open (not (egaf-untracked (egaf-get a :player-open)))))
             (when open
               (when-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
                 (egaf-podcast-api-load-episode-extras
                  (egaf-podcast--client a) a ep)))
             (egaf-set a :player-open open)))
         :doc "展开 / 收起单集全屏波形播放页" :keys "e")
   (list :toggle-notes
         (lambda (a) (egaf-podcast--open-player-tab a 'shownotes))
         :doc "打开单集播放页（节目简介与章节时间点）" :keys "s")
   (list :toggle-transcript
         (lambda (a) (egaf-podcast--open-player-tab a 'transcript))
         :doc "打开单集播放页（时间轴文稿）" :keys "l")
   (list :toggle-queue
         (lambda (a) (egaf-update a :queue-open #'not))
         :doc "开关待播列表抽屉" :keys "u")
   (list :shownotes-buffer
         (lambda (_a) (egaf-podcast-shownotes-buffer))
         :doc "在 Emacs 原生 Buffer 中打开 Shownotes（RET 跳秒）" :keys "N")
   (list :transcript-buffer
         (lambda (_a) (egaf-podcast-transcript-buffer))
         :doc "在 Emacs 原生 Buffer 中打开时间轴文稿（RET 跳秒）" :keys "L")
   (list :export-notes
         (lambda (_a) (egaf-podcast-export-notes))
         :doc "导出整集 Org 笔记（章节 / 书签 / 文稿）" :keys "X")
   (list :org-insert-link
         (lambda (_a) (egaf-podcast-org-insert-link))
         :doc "在当前 Buffer 插入播客 Org 时间戳链接" :keys "O")
   (list :capture-clip
         (lambda (_a) (egaf-podcast-capture-clip))
         :doc "一键摘录当前时间点与 ±20s 文稿到 Org 笔记" :keys "C")
   (list :quick-jump
         (lambda (_a) (egaf-podcast-quick-jump))
         :doc "呼出全局 Omnibox 快搜章节/书签/队列/订阅" :keys "J")
   (list :goto
         (lambda (_a view) (egaf-podcast-goto view))
         :doc "跳转指定导航视图")
   (list :quit
         (lambda (_a) (egaf-podcast-quit))
         :doc "保存进度、停止 mpv 并退出客户端" :keys "Q")))

(defun egaf-podcast--queries ()
  "Return declarative domain `:queries' catalog for `egaf-podcast'."
  (list
   (list :current-episode #'egaf-podcast-current-episode
         :doc "当前单集快照 `(:eid :pid :title :podcast-title :pos :duration :speed :play-state ...)'")
   (list :current-transcript #'egaf-podcast-current-transcript-line
         :doc "当前秒数对应的时间轴文稿句 `(:text :sec :index)'")
   (list :queue #'egaf-podcast-queue
         :doc "当前待播队列单集列表")
   (list :subscriptions #'egaf-podcast-subscriptions
         :doc "本机已订阅开放 RSS 播客列表")))

(defun egaf-podcast--transient-banner (app)
  "Render live Now-Playing podcast banner for `egaf-podcast-dispatch'."
  (let* ((a (or app (egaf-podcast-app nil)))
         (ep (and a (egaf-podcast-current-episode a))))
    (if (null ep)
        "EGAF Podcast · 免登录开放协议播客客户端（RSS / Podcasting 2.0 / OPML）"
      (let* ((muted (or (plist-get ep :muted) (<= (plist-get ep :volume) 0.0)))
             (vol-str (if muted
                          "已静音"
                        (format "音量 %.0f%%" (plist-get ep :volume)))))
        (format "%s %s · 《%s》  [%s / %s · %s · %s]"
                (if (eq (plist-get ep :play-state) 'playing) "▶" "⏸")
                (plist-get ep :podcast-title)
                (egaf-podcast--truncate-str (plist-get ep :title) 28)
                (egaf-podcast-api-format-sec (plist-get ep :pos))
                (egaf-podcast-api-format-sec (plist-get ep :duration))
                (egaf-podcast-api-format-speed (plist-get ep :speed))
                vol-str)))))

(egaf-ui-define-transient egaf-podcast-dispatch egaf-podcast
  "Open the centered GPU podcast command panel from any buffer."
  :banner #'egaf-podcast--transient-banner
  (("播客播放"
    ("SPC" "播放 / 暂停"         :action :play-pause :transient t)
    ("["   "快退 15 秒"          :action :seek-backward :transient t)
    ("]"   "快进 30 秒"          :action :seek-forward :transient t)
    ("{"   "上一章节"            :action :prev-chapter :transient t)
    ("}"   "下一章节"            :action :next-chapter :transient t)
    ("n"   "下一集"              :action :next :transient t)
    ("p"   "上一集"              :action :prev :transient t))
   ("音量、声学与打点"
    ("A" "音量与音频增强面板"    :action :toggle-audio-panel)
    ("M" "静音开关"              :action :toggle-mute :transient t)
    ("-" "音量 -5%"              :action :adjust-volume :args (-5) :transient t)
    ("=" "音量 +5%"              :action :adjust-volume :args (5) :transient t)
    ("v" "循环切换倍速"          :action :cycle-speed :transient t)
    ("V" "指定播放倍速"          #'egaf-podcast-set-speed)
    ("S" "开关静音跳过 (Trim)"   :action :toggle-trim-silence :transient t)
    ("B" "开关人声增强 (Boost)"  :action :toggle-voice-boost :transient t)
    ("z" "睡眠定时关闭"          #'egaf-podcast-set-sleep-timer)
    ("f" "收藏 / 取消收藏单集"   :action :favorite-current :transient t)
    ("m" "打当前秒时间点书签"    :action :bookmark-current :transient t))
   ("开放 RSS 与 OPML"
    ("a" "管理 RSS / 公开链接"   :action :add-feed)
    ("i" "播放最新订阅更新"      #'egaf-podcast-play-inbox)
    ("I" "导入 OPML 订阅文件"    #'egaf-podcast-import-opml)
    ("P" "导出 OPML 订阅备份"    #'egaf-podcast-export-opml)
    ("g" "刷新订阅与发现目录"    :action :refresh :transient t)))
  (("播客视图"
    ("o" "打开播客主界面"        #'egaf-podcast)
    ("b" "侧边迷你播放器开关"    #'egaf-podcast-sidebar)
    ("/" "聚焦顶部搜索框"        :action :focus-search)
    ("J" "Omnibox 全局快搜跳转"  :action :quick-jump)
    ("e" "单集全屏波形播放页"    :action :toggle-player)
    ("s" "单集节目简介与章节"    :action :toggle-notes)
    ("l" "单集时间轴逐字稿"      :action :toggle-transcript)
    ("u" "待播列表抽屉"          :action :toggle-queue)
    ("1" "发现 · 精选/榜单/分类" :action :goto :args (discover))
    ("2" "订阅 · RSS 更新收件箱" :action :goto :args (subscriptions))
    ("3" "我的 · 统计/书签/离线" :action :goto :args (profile)))
   ("外观与 Emacs 知识联动"
    ("t"       "切换外观主题"         :action :cycle-theme :transient t)
    ("F"       "切换中英文字体组合"   :action :cycle-font :transient t)
    (","       "偏好设置（外观/音频/存储）" :action :open-settings)
    ("T"       "开关 Mode-Line 播放状态" #'egaf-podcast-mode-line-mode :transient t)
    ("C"       "一键摘录片段到 Org"   :action :capture-clip)
    ("O"       "插入/复制 Org 链接"   :action :org-insert-link)
    ("X"       "导出整集 Org 笔记"    :action :export-notes)
    ("N"       "Shownotes Buffer (RET 跳秒)" :action :shownotes-buffer)
    ("L"       "时间轴文稿 Buffer (RET 跳秒)" :action :transcript-buffer)
    ("w"       "复制当前时间戳引用"   #'egaf-podcast-copy-timestamp)
    ("C-x C-q" "原位编辑队列/收藏"    #'egaf-dom-toggle-edit)
    ("Q"       "退出客户端 (停 mpv)"  :action :quit))))

(provide 'egaf-podcast-emacs)
;;; egaf-podcast-emacs.el ends here
