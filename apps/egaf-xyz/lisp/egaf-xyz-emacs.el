;;; egaf-xyz-emacs.el --- Programmable Elisp API & Emacs bridges for egaf-xyz -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Programmable Elisp domain API and Emacs ecosystem integration for `egaf-xyz':
;; - Headless-capable background controller (`egaf-xyz-app' / `:headless t')
;;   driving `mpv.sock' and persistent Xiaoyuzhou workers without opening a GUI
;;   window, promoting seamlessly when `M-x egaf-xyz' opens.
;; - Pure-data queries (`egaf-xyz-current-episode',
;;   `egaf-xyz-current-transcript-line', `egaf-xyz-queue',
;;   `egaf-xyz-subscriptions').
;; - Transport, `-15s'/`+30s' podcast seek, speed (`0.8x..2.0x+'), sleep timer,
;;   high-energy clap marker, and direct URL/inbox playback commands.
;; - Magit-style `transient' control panel (`M-x egaf-xyz-dispatch' / `?').
;; - Native clickable `*Xiaoyuzhou Shownotes*' (`N') and
;;   `*Xiaoyuzhou Transcript*' (`L') buffers (`RET' seeks timestamp),
;;   `egaf-xyz-mode-line-mode', `org-mode' `xyz:' timestamp links, and
;;   `bookmark.el' support.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-xyz-api)

(declare-function egaf-xyz "egaf-xyz" ())
(declare-function egaf-xyz-sidebar "egaf-xyz" ())
(declare-function egaf-xyz--cycle-font "egaf-xyz" (app))
(declare-function egaf-xyz-ui-apply-style "egaf-xyz-ui" (app &optional theme font-preset))
(declare-function egaf-xyz-ui--select-nav "egaf-xyz-ui" (app target))
(declare-function egaf-xyz-ui--open-episode-player "egaf-xyz-ui"
                  (app ep &optional source-list tab auto-play))
(declare-function org-link-set-parameters "ol" (type &rest parameters))

(defvar egaf-xyz-seek-backward-seconds)
(defvar egaf-xyz-seek-forward-seconds)
(defvar egaf-xyz-font-presets)

(defcustom egaf-xyz-mode-line-max-width 46
  "Maximum character width of the `egaf-xyz-mode-line-mode' indicator."
  :type 'integer
  :group 'egaf-xyz)

(defcustom egaf-xyz-mode-line-show-transcript t
  "When non-nil, show active transcript text in `egaf-xyz-mode-line-mode'."
  :type 'boolean
  :group 'egaf-xyz)

(defvar egaf-xyz--mode-line-string ""
  "Cached propertized mode-line string rendered by `egaf-xyz-mode-line-mode'.")
(put 'egaf-xyz--mode-line-string 'risky-local-variable t)

(defvar egaf-xyz--quitting nil
  "Non-nil while `egaf-xyz-quit' is tearing down client buffers and `mpv'.")

(defvar-keymap egaf-xyz-map
  :doc "User-customizable sparse keymap for `egaf-xyz' buffers.
Bindings added here via `keymap-set' take precedence over built-in shortcuts."
  "?" #'egaf-xyz-dispatch
  "N" #'egaf-xyz-shownotes-buffer
  "L" #'egaf-xyz-transcript-buffer
  "O" #'egaf-xyz-org-insert-link
  "w" #'egaf-xyz-copy-timestamp
  "f" #'egaf-xyz-favorite-current
  "m" #'egaf-xyz-clap-current
  "Q" #'egaf-xyz-quit)

;;;; Headless & GUI Instance Resolution

(defun egaf-xyz-app (&optional ensure)
  "Return live `egaf-xyz' `egaf-app' instance, or nil when inactive.
When ENSURE is `'gui' or `:gui', opens or promotes the GUI window.
When ENSURE is any other non-nil value (such as t), silently starts
`egaf-xyz' in headless background mode if not already running."
  (let ((active (or (egaf-app-find 'egaf-xyz)
                    (egaf-app-find 'egaf-xyz-sidebar))))
    (cond
     ((memq ensure '(gui :gui))
      (egaf-app-ensure 'egaf-xyz))
     (active
      active)
     (ensure
      (egaf-app-ensure 'egaf-xyz :headless t))
     (t nil))))

(defun egaf-xyz--client (app)
  "Return `egaf-xyz-client' attached to APP."
  (and app (egaf-untracked (egaf-get app :client))))

(defun egaf-xyz--truncate-str (str max-len)
  "Truncate STR cleanly to MAX-LEN characters with ellipsis."
  (let ((s (string-trim (or str ""))))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

;;;; 1. Pure-Data Domain Queries

(defun egaf-xyz-current-episode (&optional app)
  "Return pure-data plist snapshot of the active Xiaoyuzhou episode, or nil."
  (when-let* ((a (or app (egaf-xyz-app t)))
              (ep (egaf-untracked (egaf-get a :current-episode))))
    (list :eid (plist-get ep :eid)
          :pid (plist-get ep :pid)
          :title (or (plist-get ep :title) "")
          :podcast-title (or (plist-get ep :podcast-title) "")
          :play-state (egaf-untracked (egaf-get a :play-state))
          :pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))
          :duration (float (or (egaf-untracked (egaf-get a :dur-sec)) 0.0))
          :speed (float (or (egaf-untracked (egaf-get a :playback-speed)) 1.0))
          :volume (float (or (egaf-untracked (egaf-get a :volume)) 75.0))
          :favorited (not (null (plist-get ep :favorited)))
          :cover (or (plist-get ep :cover) ""))))

(defun egaf-xyz-current-transcript-line (&optional app)
  "Return pure-data plist for the active transcript segment, or nil."
  (when-let* ((a (or app (egaf-xyz-app t)))
              (lines (egaf-untracked (egaf-get a :transcript-lines))))
    (let* ((pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0)))
           (idx (egaf-xyz-api-active-transcript-index lines pos)))
      (when (and (>= idx 0) (< idx (length lines)))
        (let ((entry (nth idx lines)))
          (list :text (cdr entry)
                :sec (car entry)
                :index idx))))))

(defun egaf-xyz-queue (&optional app)
  "Return list of episode plists in the active Xiaoyuzhou playback queue."
  (when-let* ((a (or app (egaf-xyz-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :queue)))))

(defun egaf-xyz-subscriptions (&optional app)
  "Return list of subscribed podcast plists loaded in `egaf-xyz'."
  (when-let* ((a (or app (egaf-xyz-app t))))
    (copy-sequence (egaf-untracked (egaf-get a :subscriptions)))))

;;;; 2. Interactive Playback & Podcast Commands

(defun egaf-xyz-play-pause ()
  "Toggle Xiaoyuzhou playback globally from any Emacs buffer."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-toggle-play (egaf-xyz--client a) a)))

(defun egaf-xyz-play ()
  "Start or resume Xiaoyuzhou playback idempotently."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (unless (eq (egaf-untracked (egaf-get a :play-state)) 'playing)
      (egaf-xyz-api-toggle-play (egaf-xyz--client a) a))))

(defun egaf-xyz-pause ()
  "Pause Xiaoyuzhou playback idempotently if currently playing."
  (interactive)
  (let ((a (egaf-xyz-app nil)))
    (when (and a (eq (egaf-untracked (egaf-get a :play-state)) 'playing))
      (egaf-xyz-api-toggle-play (egaf-xyz--client a) a))))

(defun egaf-xyz-next ()
  "Skip to the next episode in the Xiaoyuzhou queue."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-step (egaf-xyz--client a) a 1)))

(defun egaf-xyz-prev ()
  "Return to the previous episode in the Xiaoyuzhou queue."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-step (egaf-xyz--client a) a -1)))

(defun egaf-xyz-seek (seconds &optional relative)
  "Seek Xiaoyuzhou playback to SECONDS (or by delta when RELATIVE is non-nil)."
  (interactive "n跳转秒数: ")
  (let ((a (egaf-xyz-app t)))
    (if relative
        (egaf-xyz-api-seek-relative (egaf-xyz--client a) a seconds)
      (egaf-xyz-api-seek (egaf-xyz--client a) a seconds))))

(defun egaf-xyz-seek-backward ()
  "Rewind playback by `egaf-xyz-seek-backward-seconds' (default 15s)."
  (interactive)
  (let ((a (egaf-xyz-app t))
        (step (float (or (and (boundp 'egaf-xyz-seek-backward-seconds)
                              egaf-xyz-seek-backward-seconds)
                         15.0))))
    (egaf-xyz-api-seek-relative (egaf-xyz--client a) a (- step))))

(defun egaf-xyz-seek-forward ()
  "Advance playback by `egaf-xyz-seek-forward-seconds' (default 30s)."
  (interactive)
  (let ((a (egaf-xyz-app t))
        (step (float (or (and (boundp 'egaf-xyz-seek-forward-seconds)
                              egaf-xyz-seek-forward-seconds)
                         30.0))))
    (egaf-xyz-api-seek-relative (egaf-xyz--client a) a step)))

(defun egaf-xyz-set-volume (percent)
  "Set Xiaoyuzhou playback volume to PERCENT (`0..100')."
  (interactive "n设置音量 (0-100): ")
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-set-volume (egaf-xyz--client a) a percent)))

(defun egaf-xyz-set-speed (speed)
  "Set Xiaoyuzhou podcast playback speed multiplier SPEED (`0.5..3.0')."
  (interactive
   (list (string-to-number
          (completing-read "播放倍速: "
                           '("0.8" "1.0" "1.25" "1.5" "1.75" "2.0" "2.5")
                           nil nil nil nil "1.25"))))
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-set-speed (egaf-xyz--client a) a speed)))

(defun egaf-xyz-set-font (preset)
  "Switch `egaf-xyz' typography to font combination PRESET."
  (interactive
   (let* ((choices
           (cl-loop for (sym . pl) in egaf-xyz-font-presets
                    collect (cons (format "%s — %s (%s)"
                                          (plist-get pl :label)
                                          (plist-get pl :desc)
                                          sym)
                                  sym)))
          (picked (completing-read "选择小宇宙字体组合: "
                                   (mapcar #'car choices) nil t)))
     (list (or (alist-get picked choices nil nil #'equal) 'wenkai))))
  (let* ((a (egaf-xyz-app 'gui))
         (sym (if (symbolp preset) preset (intern (format "%s" preset))))
         (meta (alist-get sym egaf-xyz-font-presets)))
    (when a
      (egaf-xyz-ui-apply-style a nil sym)
      (egaf-xyz-api-save-local-queue a)
      (egaf-xyz-api-notify
       a (format "已切换字体：%s（%s）"
                 (or (plist-get meta :label) sym)
                 (or (plist-get meta :desc) ""))
       'info 1.8))))

(defun egaf-xyz-set-sleep-timer (&optional mode)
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
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-set-sleep (egaf-xyz--client a) a mode)))

(defun egaf-xyz-favorite-current ()
  "Toggle favorite bookmark status on the currently active episode."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (if-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
        (egaf-xyz-api-toggle-favorite (egaf-xyz--client a) a ep)
      (message "当前没有正在收听的小宇宙单集"))))

(defun egaf-xyz-clap-current ()
  "Mark the current playback timestamp as a high-energy moment (`精彩时间点')."
  (interactive)
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-create-clap (egaf-xyz--client a) a)))

(defun egaf-xyz-play-url (url-or-eid)
  "Play any Xiaoyuzhou episode URL-OR-EID directly (works as guest)."
  (interactive "s小宇宙单集链接或 EID: ")
  (let ((a (egaf-xyz-app t)))
    (egaf-xyz-api-play-by-id (egaf-xyz--client a) a url-or-eid)))

(defun egaf-xyz-play-inbox ()
  "Play the newest episode from the user's subscription inbox."
  (interactive)
  (let* ((a (egaf-xyz-app t))
         (cl (egaf-xyz--client a))
         (inbox (egaf-untracked (egaf-get a :inbox))))
    (if inbox
        (egaf-xyz-api-play-episode cl a (car inbox) inbox)
      (egaf-xyz-api-load-home cl a)
      (message "正在同步小宇宙订阅收件箱…"))))

(defun egaf-xyz-goto (view)
  "Open or focus `egaf-xyz' GUI at VIEW (`discover', `subscriptions', etc.)."
  (interactive
   (list (intern (completing-read
                  "跳转小宇宙视图: "
                  '("discover" "subscriptions" "profile"
                    "history" "favorites" "downloads")
                  nil t))))
  (let ((a (egaf-xyz-app 'gui)))
    (when a
      (egaf-xyz-ui--select-nav a view))))

(defun egaf-xyz-quit ()
  "Sync progress, stop background `mpv', and close `egaf-xyz' buffers."
  (interactive)
  (let ((egaf-xyz--quitting t))
    (when (bound-and-true-p egaf-xyz-mode-line-mode)
      (egaf-xyz-mode-line-mode -1))
    (dolist (sym '(egaf-xyz egaf-xyz-sidebar))
      (when-let* ((a (egaf-app-find sym)))
        (let ((cl (egaf-xyz--client a))
              (buf (egaf-app-buffer a)))
          (egaf-xyz-api--record-progress cl a t)
          (egaf-xyz-api-quit-mpv cl)
          (egaf-unmount a)
          (when (buffer-live-p buf)
            (kill-buffer buf)))))
    (message "已退出小宇宙客户端并停止后台播放")))

;;;; 3. Native Emacs Shownotes / Transcript Buffers, Org Links & Mode-Line

(defun egaf-xyz--seek-timestamp-on-line ()
  "Seek `egaf-xyz' to timestamp property or `[MM:SS]' on current line."
  (let* ((prop (get-text-property (line-beginning-position) 'egaf-xyz-sec))
         (line (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
         (sec (or prop
                  (and (string-match "\\([0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\)" line)
                       (egaf-xyz-api-parse-timestamp-str (match-string 1 line))))))
    (if (numberp sec)
        (progn
          (egaf-xyz-seek sec)
          (egaf-xyz-play)
          (message "已跳转至 %s" (egaf-xyz-api-format-sec sec)))
      (message "当前行没有可跳转的时间戳"))))

(defun egaf-xyz-shownotes-buffer ()
  "Open current Shownotes in `*Xiaoyuzhou Shownotes*' (`RET' seeks)."
  (interactive)
  (let* ((a (egaf-xyz-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (message "当前没有选中的小宇宙单集")
      (let* ((clean (egaf-xyz-api-clean-shownotes (plist-get ep :shownotes)))
             (chapters (egaf-xyz-api-extract-timestamps clean (plist-get ep :duration)))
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
                        'egaf-xyz-sec (plist-get ch :sec)))
                     chapters "\n")
                    "\n" (make-string 56 ?─) "\n\n")
                 "\n")
               (if (string-empty-p clean) "（本集暂无 Shownotes）" clean)
               "\n")))
        (keymap-set km "RET" (lambda () (interactive) (egaf-xyz--seek-timestamp-on-line)))
        (keymap-set km "SPC" #'egaf-xyz-play-pause)
        (keymap-set km "O" #'egaf-xyz-org-insert-link)
        (egaf-open-text-view
         "*Xiaoyuzhou Shownotes*"
         body
         :keymap km
         :header-line "小宇宙 Shownotes · RET 跳转时间戳 · SPC 播放/暂停 · O 插入 Org 链接 · q 关闭")))))

(defun egaf-xyz-transcript-buffer ()
  "Open timestamped transcript in `*Xiaoyuzhou Transcript*' (`RET' seeks)."
  (interactive)
  (let* ((a (egaf-xyz-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode))))
         (lines (and a (egaf-untracked (egaf-get a :transcript-lines)))))
    (cond
     ((null ep)
      (message "当前没有选中的小宇宙单集"))
     ((null lines)
      (message "当前单集暂无官方文稿，可在客户端文稿抽屉点击「启动语音转写」"))
     (t
      (let* ((pos (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0)))
             (active-idx (max 0 (egaf-xyz-api-active-transcript-index lines pos)))
             (km (make-sparse-keymap))
             (idx 0)
             (formatted
              (mapconcat
               (lambda (seg)
                 (let* ((cur-p (= idx active-idx))
                        (row (format "[%s]  %s"
                                     (egaf-xyz-api-format-sec (car seg))
                                     (cdr seg))))
                   (setq idx (1+ idx))
                   (propertize row
                               'egaf-xyz-sec (car seg)
                               'face (if cur-p 'bold 'default))))
               lines "\n")))
        (keymap-set km "RET" (lambda () (interactive) (egaf-xyz--seek-timestamp-on-line)))
        (keymap-set km "SPC" #'egaf-xyz-play-pause)
        (keymap-set km "O" #'egaf-xyz-org-insert-link)
        (egaf-open-text-view
         "*Xiaoyuzhou Transcript*"
         (concat (propertize (format "%s — %s\n\n"
                                     (or (plist-get ep :podcast-title) "")
                                     (or (plist-get ep :title) ""))
                             'face 'bold)
                 formatted "\n")
         :keymap km
         :line (+ 3 active-idx)
         :header-line "小宇宙时间轴文稿 · RET 跳秒起播 · SPC 播放/暂停 · O 插入 Org 链接 · q 关闭"))))))

(defun egaf-xyz-copy-timestamp ()
  "Copy current episode URL and timestamp reference to `kill-ring'."
  (interactive)
  (let* ((a (egaf-xyz-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (message "当前没有正在收听的小宇宙单集")
      (let* ((pos (round (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))))
             (ts (egaf-xyz-api-format-sec pos))
             (tl (egaf-xyz-current-transcript-line a))
             (snippet (and tl (plist-get tl :text)))
             (str (format "%s《%s》[%s]%s https://www.xiaoyuzhoufm.com/episode/%s"
                          (or (plist-get ep :podcast-title) "")
                          (or (plist-get ep :title) "")
                          ts
                          (if snippet (format " 「%s」" snippet) "")
                          (plist-get ep :eid))))
        (kill-new str)
        (message "已复制时间戳引用：%s" str)))))

(defun egaf-xyz-org-open-link (path)
  "Follow an Org `xyz:' link PATH (`episode:<eid>@<sec>' or `podcast:<pid>')."
  (let ((a (egaf-xyz-app t)))
    (cond
     ((string-match "\\`podcast:\\([0-9a-fA-F]+\\)" path)
      (let ((gui (egaf-xyz-app 'gui)))
        (egaf-set gui :nav 'podcast-detail)
        (egaf-xyz-api-open-podcast (egaf-xyz--client gui) gui (match-string 1 path))))
     ((string-match "\\`\\(?:episode:\\)?\\([0-9a-fA-F]+\\)\\(?:@\\([0-9.]+\\)\\)?" path)
      (let ((eid (match-string 1 path))
            (sec (and (match-string 2 path)
                      (string-to-number (match-string 2 path)))))
        (egaf-xyz-api-play-by-id (egaf-xyz--client a) a eid sec)))
     (t
      (user-error "无法解析小宇宙 Org 链接: %s" path)))))

(defun egaf-xyz-org-insert-link (&optional no-quote)
  "Insert an Org `[[xyz:episode:<eid>@<sec>][...]]' timestamp link at point.
With prefix arg NO-QUOTE, omit any active transcript quote."
  (interactive "P")
  (let* ((a (egaf-xyz-app t))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (user-error "当前没有正在播放的小宇宙单集")
      (let* ((eid (plist-get ep :eid))
             (pos (round (float (or (egaf-untracked (egaf-get a :pos-sec)) 0.0))))
             (ts (egaf-xyz-api-format-sec pos))
             (tl (and (not no-quote) (egaf-xyz-current-transcript-line a)))
             (desc (format "%s · %s [%s]%s"
                           (or (plist-get ep :podcast-title) "小宇宙")
                           (egaf-xyz--truncate-str (plist-get ep :title) 28)
                           ts
                           (if tl
                               (format " %s" (egaf-xyz--truncate-str (plist-get tl :text) 24))
                             ""))))
        (insert (format "[[xyz:episode:%s@%d][%s]]" eid pos desc))))))

(with-eval-after-load 'ol
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters "xyz" :follow #'egaf-xyz-org-open-link)))

(defun egaf-xyz--refresh-mode-line (&optional app)
  "Recompute `egaf-xyz--mode-line-string' from live APP state."
  (let* ((a (or app (egaf-xyz-app nil)))
         (ep (and a (egaf-untracked (egaf-get a :current-episode)))))
    (if (null ep)
        (setq egaf-xyz--mode-line-string "")
      (let* ((playing (eq (egaf-untracked (egaf-get a :play-state)) 'playing))
             (icon (if playing "▶" "⏸"))
             (pos (egaf-xyz-api-format-sec (egaf-untracked (egaf-get a :pos-sec))))
             (spd (float (or (egaf-untracked (egaf-get a :playback-speed)) 1.0)))
             (tl (and egaf-xyz-mode-line-show-transcript
                      (egaf-xyz-current-transcript-line a)))
             (raw (format " 🪐%s %s [%s%s]%s "
                          icon
                          (egaf-xyz--truncate-str (plist-get ep :title) 18)
                          pos
                          (if (/= spd 1.0) (format "·%.2gx" spd) "")
                          (if tl
                              (format " %s" (egaf-xyz--truncate-str (plist-get tl :text) 14))
                            "")))
             (km (make-sparse-keymap)))
        (keymap-set km "<mode-line> <mouse-1>" #'egaf-xyz-play-pause)
        (keymap-set km "<mode-line> <mouse-3>" #'egaf-xyz)
        (setq egaf-xyz--mode-line-string
              (propertize (egaf-xyz--truncate-str raw egaf-xyz-mode-line-max-width)
                          'mouse-face 'mode-line-highlight
                          'help-echo "左键: 播放/暂停 · 右键: 打开小宇宙客户端"
                          'local-map km))))
    (force-mode-line-update t)))

(define-minor-mode egaf-xyz-mode-line-mode
  "Toggle live clickable Xiaoyuzhou podcast progress in `global-mode-string'."
  :global t
  :require 'egaf-xyz
  :group 'egaf-xyz
  (if egaf-xyz-mode-line-mode
      (progn
        (or global-mode-string (setq global-mode-string '("")))
        (unless (memq 'egaf-xyz--mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(egaf-xyz--mode-line-string))))
        (add-hook 'egaf-xyz-state-change-hook #'egaf-xyz--refresh-mode-line)
        (egaf-xyz--refresh-mode-line (egaf-xyz-app t)))
    (remove-hook 'egaf-xyz-state-change-hook #'egaf-xyz--refresh-mode-line)
    (setq global-mode-string (delq 'egaf-xyz--mode-line-string global-mode-string)
          egaf-xyz--mode-line-string "")
    (force-mode-line-update t)))

;;;; 4. Declarative Actions, Queries, Bookmarks & Magit-Style Transient

(defun egaf-xyz--bookmark-make (app)
  "Construct native Emacs `bookmark.el' record for APP."
  (let* ((nav (egaf-untracked (egaf-get app :nav)))
         (ep (egaf-untracked (egaf-get app :current-episode)))
         (pos (round (float (or (egaf-untracked (egaf-get app :pos-sec)) 0.0)))))
    (cons (if ep
              (format "小宇宙: %s [%s]" (plist-get ep :title) (egaf-xyz-api-format-sec pos))
            (format "小宇宙 (%s)" nav))
          (list (cons 'nav nav)
                (cons 'eid (and ep (plist-get ep :eid)))
                (cons 'pos pos)))))

(defun egaf-xyz--bookmark-jump (app rec)
  "Restore `egaf-xyz' APP state from Emacs bookmark record REC."
  (when-let* ((nav (alist-get 'nav rec)))
    (egaf-set app :nav nav))
  (when-let* ((eid (alist-get 'eid rec)))
    (egaf-xyz-api-play-by-id (egaf-xyz--client app) app eid (alist-get 'pos rec))))

(defun egaf-xyz--actions ()
  "Return declarative `:actions' catalog for `egaf-xyz'."
  (list
   (list :play-pause
         (lambda (a) (egaf-xyz-api-toggle-play (egaf-xyz--client a) a))
         :doc "播放 / 暂停当前单集" :keys "SPC")
   (list :play (lambda (_a) (egaf-xyz-play)) :doc "开始或继续播放")
   (list :pause (lambda (_a) (egaf-xyz-pause)) :doc "暂停播放")
   (list :next
         (lambda (a) (egaf-xyz-api-step (egaf-xyz--client a) a 1))
         :doc "下一集" :keys "n")
   (list :prev
         (lambda (a) (egaf-xyz-api-step (egaf-xyz--client a) a -1))
         :doc "上一集" :keys "p")
   (list :seek-backward
         (lambda (_a) (egaf-xyz-seek-backward))
         :doc "快退 15 秒" :keys "[")
   (list :seek-forward
         (lambda (_a) (egaf-xyz-seek-forward))
         :doc "快进 30 秒" :keys "]")
   (list :seek
         (lambda (a sec &optional rel)
           (if rel
               (egaf-xyz-api-seek-relative (egaf-xyz--client a) a sec)
             (egaf-xyz-api-seek (egaf-xyz--client a) a sec)))
         :doc "跳转到指定秒数（或相对偏移）")
   (list :cycle-speed
         (lambda (a) (egaf-xyz-api-cycle-speed (egaf-xyz--client a) a))
         :doc "循环切换播客倍速 (1.0x..2.0x)" :keys "v")
   (list :set-speed
         (lambda (a sp) (egaf-xyz-api-set-speed (egaf-xyz--client a) a sp))
         :doc "设置播放倍速 `(0.5..3.0)'")
   (list :cycle-font
         #'egaf-xyz--cycle-font
         :doc "循环切换内置中英文字体组合" :keys "F")
   (list :set-font
         (lambda (a preset)
           (let ((sym (if (symbolp preset) preset (intern (format "%s" preset)))))
             (egaf-xyz-ui-apply-style a nil sym)
             (egaf-xyz-api-save-local-queue a)))
         :doc "切换到指定中英文字体组合")
   (list :adjust-volume
         (lambda (a d) (egaf-xyz-api-adjust-volume (egaf-xyz--client a) a d))
         :doc "增减音量百分比")
   (list :favorite-current
         (lambda (_a) (egaf-xyz-favorite-current))
         :doc "收藏 / 取消收藏当前单集" :keys "f")
   (list :clap-current
         (lambda (_a) (egaf-xyz-clap-current))
         :doc "标记当前秒数为精彩时间点" :keys "m")
   (list :toggle-player
         (lambda (a)
           (let ((open (not (egaf-untracked (egaf-get a :player-open)))))
             (when open
               (when-let* ((ep (egaf-untracked (egaf-get a :current-episode))))
                 (egaf-xyz-api-load-episode-extras (egaf-xyz--client a) a ep)))
             (egaf-set a :player-open open)))
         :doc "展开 / 收起单集全屏高能波形播放页" :keys "e")
   (list :toggle-notes
         (lambda (a)
           (if (and (egaf-untracked (egaf-get a :player-open))
                    (eq (egaf-untracked (egaf-get a :player-tab)) 'shownotes))
               (egaf-set a :player-open nil)
             (egaf-xyz-ui--open-episode-player
              a (egaf-untracked (egaf-get a :current-episode)) nil 'shownotes)))
         :doc "打开单集播放页（节目简介与章节时间点）" :keys "s")
   (list :toggle-comments
         (lambda (a)
           (if (and (egaf-untracked (egaf-get a :player-open))
                    (eq (egaf-untracked (egaf-get a :player-tab)) 'comments))
               (egaf-set a :player-open nil)
             (egaf-xyz-ui--open-episode-player
              a (egaf-untracked (egaf-get a :current-episode)) nil 'comments)))
         :doc "打开单集播放页（听友评论区）" :keys "c")
   (list :toggle-queue
         (lambda (a) (egaf-update a :queue-open #'not))
         :doc "开关待播列表抽屉" :keys "u")
   (list :shownotes-buffer
         (lambda (_a) (egaf-xyz-shownotes-buffer))
         :doc "在 Emacs 原生 Buffer 中打开 Shownotes（RET 跳秒）" :keys "N")
   (list :transcript-buffer
         (lambda (_a) (egaf-xyz-transcript-buffer))
         :doc "在 Emacs 原生 Buffer 中打开时间轴文稿（RET 跳秒）" :keys "L")
   (list :org-insert-link
         (lambda (_a) (egaf-xyz-org-insert-link))
         :doc "在当前 Buffer 插入小宇宙 Org 时间戳链接" :keys "O")
   (list :goto
         (lambda (_a view) (egaf-xyz-goto view))
         :doc "跳转指定导航视图")
   (list :quit
         (lambda (_a) (egaf-xyz-quit))
         :doc "同步进度、停止 mpv 并退出客户端" :keys "Q")))

(defun egaf-xyz--queries ()
  "Return declarative domain `:queries' catalog for `egaf-xyz'."
  (list
   (list :current-episode #'egaf-xyz-current-episode
         :doc "当前单集快照 `(:eid :pid :title :podcast-title :pos :duration :speed :play-state ...)'")
   (list :current-transcript #'egaf-xyz-current-transcript-line
         :doc "当前秒数对应的时间轴文稿句 `(:text :sec :index)'")
   (list :queue #'egaf-xyz-queue
         :doc "当前待播队列单集列表")
   (list :subscriptions #'egaf-xyz-subscriptions
         :doc "已订阅播客节目列表")))

(defun egaf-xyz--transient-banner (app)
  "Render live Now-Playing podcast banner for `egaf-xyz-dispatch'."
  (let* ((a (or app (egaf-xyz-app nil)))
         (ep (and a (egaf-xyz-current-episode a))))
    (if (null ep)
        "小宇宙 FM (Xiaoyuzhou Podcast) · 就绪（可一键播收件箱、粘链接点播或打开桌面客户端）"
      (format "%s %s · 《%s》  [%s / %s · %.2gx · 音量 %.0f%%]"
              (if (eq (plist-get ep :play-state) 'playing) "▶" "⏸")
              (plist-get ep :podcast-title)
              (egaf-xyz--truncate-str (plist-get ep :title) 30)
              (egaf-xyz-api-format-sec (plist-get ep :pos))
              (egaf-xyz-api-format-sec (plist-get ep :duration))
              (plist-get ep :speed)
              (plist-get ep :volume)))))

(egaf-ui-define-transient egaf-xyz-dispatch egaf-xyz
  "Open the Magit-style Xiaoyuzhou FM podcast control panel from any buffer."
  :banner #'egaf-xyz--transient-banner
  (("播客播放"
    ("SPC" "播放 / 暂停"       :action :play-pause :transient t)
    ("["   "快退 15 秒"        #'egaf-xyz-seek-backward :transient t)
    ("]"   "快进 30 秒"        #'egaf-xyz-seek-forward :transient t)
    ("n"   "下一集"            :action :next :transient t)
    ("p"   "上一集"            :action :prev :transient t)
    ("-"   "音量 -5%"          :action :adjust-volume :args (-5) :transient t)
    ("="   "音量 +5%"          :action :adjust-volume :args (5) :transient t))
   ("倍速与打点"
    ("v" "循环切换倍速"        :action :cycle-speed :transient t)
    ("V" "选择指定倍速"        #'egaf-xyz-set-speed :transient t)
    ("z" "睡眠定时关闭"        #'egaf-xyz-set-sleep-timer)
    ("f" "收藏当前单集"        #'egaf-xyz-favorite-current :transient t)
    ("m" "标记精彩时间点"      #'egaf-xyz-clap-current :transient t))
   ("一键收听"
    ("i" "播放最新订阅更新"    #'egaf-xyz-play-inbox)
    ("l" "粘贴单集链接直接听"  #'egaf-xyz-play-url)))
  (("小宇宙视图"
    ("o" "打开小宇宙主界面"      #'egaf-xyz)
    ("e" "单集高能波形播放页"    :action :toggle-player)
    ("b" "侧边迷你播放器开关"    #'egaf-xyz-sidebar)
    ("s" "单集简介与章节时间点"  :action :toggle-notes)
    ("c" "单集听友评论区"        :action :toggle-comments)
    ("u" "待播列表抽屉"          :action :toggle-queue)
    ("1" "发现 · 编辑精选与榜单" :action :goto :args (discover))
    ("2" "订阅 · 星球架与更新流" :action :goto :args (subscriptions))
    ("3" "个人 · 收听里程与贴纸" :action :goto :args (profile))
    ("x" "退出客户端 (停 mpv)"   #'egaf-xyz-quit))
   ("Emacs 笔记联动"
    ("N" "Shownotes Buffer (RET 跳秒)" #'egaf-xyz-shownotes-buffer)
    ("L" "时间轴文稿 Buffer (RET 跳秒)" #'egaf-xyz-transcript-buffer)
    ("O" "插入 Org 时间戳链接"         #'egaf-xyz-org-insert-link)
    ("w" "复制当前时间戳引用"          #'egaf-xyz-copy-timestamp)
    ("E" "原位编辑待播队列 (C-x C-q)"  #'egaf-dom-toggle-edit)
    ("F" "切换中英文字体组合"          #'egaf-xyz-set-font)
    ("M" "开关 Mode-Line 播放状态"     #'egaf-xyz-mode-line-mode :transient t))))

(provide 'egaf-xyz-emacs)
;;; egaf-xyz-emacs.el ends here
