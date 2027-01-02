;;; egaf-telegram.el --- Declarative GPU Telegram Desktop client for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.8
;; URL: https://github.com/emacs-gfx/egaf-telegram
;; Package-Requires: ((emacs "29.1") (egfx "0.2.41") (egaf "0.1.41"))
;; Keywords: comm, chat, telegram, applications, gui, egaf
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Full-featured, 1:1 Telegram Desktop GPU client built declaratively on `egaf'
;; and `egfx' over official TDLib (`libtdjson') for stock GNU Emacs 29.1+.
;;
;; Features an isolated TDLib database (`~/.emacs.d/egaf-telegram/'), zero-dep
;; ISO/IEC 18004 QR Code scan login and Phone/2FA authentication, SOCKS5/HTTP
;; proxy switching, Chat Folders rail, Supergroup Forum Topics, dual-side
;; message bubbles with rich formatted entities, reply quotes, forwards,
;; interactive Polls, 36-bar 5-bit voice waveforms (`mpv'), photo Lightbox,
;; document progress rings, Emoji Reactions, multiline `RET'-to-send / `S-RET'
;; newline composer (`C-c '' Emacs buffer sync), Stealth Ghost Read mode,
;; Spatial Text-DOM (`C-s', `M-w', `C-x C-q'), and `org-mode' `tg:' links.
;;
;; Public API
;;
;; Load this package with (require 'egaf-telegram).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-telegram-default-theme
;; Default visual palette (`emacs' host OKLCH theme, `tg-night', or `tg-day').
;;
;; Variable: egaf-telegram-font-presets
;; Alist of CJK x Latin typography combinations available in `egaf-telegram'.
;;
;; Variable: egaf-telegram-default-font
;; Default typography preset symbol (`wenkai', `source-sans', `source-serif', `sarasa', `emacs', or `system').
;;
;; Variable: egaf-telegram-ret-behavior
;; Composer `RET' key behavior (`send' directly or `newline').
;;
;; Variable: egaf-telegram-auto-read
;; Non-nil automatically sends read receipts when opening chats (`nil' = Ghost Read).
;;
;; Variable: egaf-telegram-notify-mentions
;; Non-nil shows notifications on incoming unmuted messages and mentions.
;;
;; Variable: egaf-telegram-sidebar-columns
;; Side-window width spec (`auto' or columns/dp/ratio via `egaf-resolve-dim') for `egaf-telegram-sidebar'.
;;
;; Variable: egaf-telegram-state-dir
;; Isolated directory storing TDLib database, downloaded media, and `0600' settings.
;;
;; Variable: egaf-telegram-python-program
;; Python 3.8+ executable name or path running `scripts/tdlib-worker.py'.
;;
;; Variable: egaf-telegram-mpv-program
;; `mpv' executable name or path used for voice note and video playback.
;;
;; Variable: egaf-telegram-ffmpeg-program
;; `ffmpeg' executable name or path used for in-window GPU video frame decoding.
;;
;; Variable: egaf-telegram-tdjson-library
;; Optional explicit path to `libtdjson' (nil auto-discovers `~/td/tdlib' / Homebrew).
;;
;; Variable: egaf-telegram-mode-line-max-width
;; Maximum character width of the `egaf-telegram-mode-line-mode' unread badge.
;;
;; Variable: egaf-telegram-map
;; User-customizable sparse keymap for `egaf-telegram' buffers.
;;
;; Hook: egaf-telegram-state-change-hook
;; Normal hook run with `(APP)' when chats, unread counts, or voice state change.
;;
;; Hook: egaf-telegram-new-message-hook
;; Abnormal hook run with `(MESSAGE-PLIST)' when an incoming message arrives.
;;
;; Function: egaf-telegram ()
;; Open the graphical Telegram Desktop client inside Emacs.
;;;###autoload (autoload 'egaf-telegram "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-sidebar ()
;; Toggle the compact docked Telegram side-window client beside code buffers.
;;;###autoload (autoload 'egaf-telegram-sidebar "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-dispatch ()
;; Open the centered EGAF GPU Command & Help Palette for `egaf-telegram'.
;;;###autoload (autoload 'egaf-telegram-dispatch "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-search (&optional initial-query)
;; Open the centered EGAF GPU Telegram Chat Switcher Omnibox.
;;;###autoload (autoload 'egaf-telegram-search "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-app (&optional ensure)
;; Return live `egaf-telegram' `egaf-app' (or start headlessly when ENSURE is t).
;;;###autoload (autoload 'egaf-telegram-app "egaf-telegram" nil nil)
;;
;; Function: egaf-telegram-current-chat (&optional app)
;; Return pure-data plist snapshot of the active Telegram conversation, or nil.
;;;###autoload (autoload 'egaf-telegram-current-chat "egaf-telegram" nil nil)
;;
;; Function: egaf-telegram-unread-chats (&optional app)
;; Return list of chat plists currently holding unread messages.
;;;###autoload (autoload 'egaf-telegram-unread-chats "egaf-telegram" nil nil)
;;
;; Function: egaf-telegram-messages (&optional app)
;; Return list of loaded message plists in the active conversation.
;;;###autoload (autoload 'egaf-telegram-messages "egaf-telegram" nil nil)
;;
;; Function: egaf-telegram-send-message (chat-id text)
;; Send TEXT to Telegram CHAT-ID asynchronously.
;;;###autoload (autoload 'egaf-telegram-send-message "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-send-region (beg end)
;; Send active Emacs buffer region `[BEG..END)' to a chosen Telegram chat.
;;;###autoload (autoload 'egaf-telegram-send-region "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-send-buffer ()
;; Send current Emacs buffer text or visited file to a chosen Telegram chat.
;;;###autoload (autoload 'egaf-telegram-send-buffer "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-send-file (file)
;; Send local FILE (or Dired file at point) to a chosen Telegram chat.
;;;###autoload (autoload 'egaf-telegram-send-file "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-mark-read ()
;; Send explicit read receipt (`viewMessages') for the active conversation.
;;;###autoload (autoload 'egaf-telegram-mark-read "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-chat-buffer ()
;; Project active Telegram conversation into a native Emacs buffer (`RET' replies).
;;;###autoload (autoload 'egaf-telegram-chat-buffer "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-export-chat (&optional file format-kind only-marked)
;; Export active Telegram conversation (or marked messages) to Org or Markdown.
;;;###autoload (autoload 'egaf-telegram-export-chat "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-org-insert-link (&optional msg)
;; Insert or copy an Org `[[tg:chat:<cid>/msg:<mid>][...]]' link for MSG.
;;;###autoload (autoload 'egaf-telegram-org-insert-link "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-org-open-link (path)
;; Follow an Org `tg:' link PATH (`chat:<cid>' or `chat:<cid>/msg:<mid>').
;;
;; Function: egaf-telegram-mode-line-mode (&optional arg)
;; Toggle live unread Telegram badge in `global-mode-string'.
;;;###autoload (autoload 'egaf-telegram-mode-line-mode "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-quit ()
;; Stop TDLib worker, `mpv' voice playback, and close `egaf-telegram' buffers.
;;;###autoload (autoload 'egaf-telegram-quit "egaf-telegram" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    (file-truename load-file-name))
                               (locate-library "egaf-telegram")
                               buffer-file-name))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-telegram-api)
(require 'egaf-telegram-dom)
(require 'egaf-telegram-ui)
(require 'egaf-telegram-emacs)

(defgroup egaf-telegram nil
  "Declarative GPU Telegram Desktop client built on EGAF and TDLib."
  :group 'applications
  :prefix "egaf-telegram-")

(defcustom egaf-telegram-default-theme 'emacs
  "Default visual palette for `egaf-telegram'.
Defaults to `emacs' (OKLCH single-hue native Emacs theme); also supports
official Telegram Desktop `tg-night' and `tg-day' palettes."
  :type '(choice (const :tag "原生（跟随 Emacs 主题）" emacs)
                 (const :tag "暗夜（Telegram 夜间）" tg-night)
                 (const :tag "浅色（Telegram 亮色）" tg-day))
  :group 'egaf-telegram)

(defcustom egaf-telegram-font-presets egaf-typography-presets
  "Curated CJK x Latin typography presets available in `egaf-telegram'.
Defaults to `egaf-typography-presets' so all EGAF applications share a unified
optically balanced font matrix."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf-telegram)

(defcustom egaf-telegram-default-font 'wenkai
  "Default typography preset symbol from `egaf-telegram-font-presets'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (同步当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 symbol
                 plist)
  :group 'egaf-telegram)

(defcustom egaf-telegram-ret-behavior 'send
  "Behavior of `RET' inside the multiline Telegram message composer.
When `send' (default, matching Telegram Desktop), `RET' sends immediately and
`S-RET' / `C-j' inserts a newline.  When `newline', `RET' inserts a newline
and `C-c C-c' / `C-RET' sends."
  :type '(choice (const :tag "RET sends, S-RET / C-j inserts newline" send)
                 (const :tag "RET inserts newline, C-c C-c sends" newline))
  :group 'egaf-telegram)

(defcustom egaf-telegram-auto-read t
  "When non-nil, opening or viewing a chat sends TDLib `viewMessages' receipts.
Set to nil (or toggle Ghost Read inside the header) to browse without marking
messages as read until pressing `R'."
  :type 'boolean
  :group 'egaf-telegram)

(defcustom egaf-telegram-notify-mentions t
  "When non-nil, display notifications for incoming unmuted messages."
  :type 'boolean
  :group 'egaf-telegram)

(defcustom egaf-telegram-sidebar-columns 'auto
  "Side-window width specification for `egaf-telegram-sidebar'.
Supports `'auto' (default ~356 dp), character column integers (e.g. `42'),
frame ratios (`0.28'), or `(dp . N)' / `(px . N)' via `egaf-resolve-dim'."
  :type '(choice (const :tag "Auto (~356 dp)" auto)
                 (integer :tag "Character columns")
                 (float :tag "Frame ratio or em")
                 sexp)
  :group 'egaf-telegram)

(defcustom egaf-telegram-state-dir (locate-user-emacs-file "egaf-telegram")
  "Isolated directory storing TDLib database, files, QR PNGs, and settings.
Kept separate from `~/.telega' to prevent TDLib file-lock contention."
  :type 'directory
  :group 'egaf-telegram)

(defcustom egaf-telegram-python-program "python3"
  "Python 3.8+ executable running `scripts/tdlib-worker.py'."
  :type 'string
  :group 'egaf-telegram)

(defcustom egaf-telegram-mpv-program "mpv"
  "`mpv' executable used for voice note and video playback."
  :type 'string
  :group 'egaf-telegram)

(defcustom egaf-telegram-ffmpeg-program "ffmpeg"
  "`ffmpeg' executable used for 24 FPS in-window GPU video and GIF playback."
  :type 'string
  :group 'egaf-telegram)

(defcustom egaf-telegram-tdjson-library nil
  "Optional explicit path to `libtdjson' shared library.
When nil, automatically discovers `~/td/tdlib/lib', Homebrew, and system paths."
  :type '(choice (const :tag "Auto-discover" nil)
                 file)
  :group 'egaf-telegram)

;;;; Initial State, Lifecycle & Unified Escape Stack

(defun egaf-telegram--saved-bool (saved key default)
  "Read boolean KEY from SAVED plist (`:false' -> nil), else DEFAULT."
  (if (plist-member saved key)
      (not (memq (plist-get saved key) '(nil :false)))
    default))

(defun egaf-telegram--resolve-sidebar-columns ()
  "Resolve `egaf-telegram-sidebar-columns' into Emacs side-window column count."
  (let ((spec egaf-telegram-sidebar-columns))
    (cond
     ((and (integerp spec) (> spec 0)) spec)
     ((and (floatp spec) (> spec 0.0) (< spec 1.0)) spec)
     (t
      (let* ((dp (egaf-resolve-dim spec :axis 'x :default-dp 356.0
                                   :min-dp 260.0 :max-dp 640.0))
             (cw (max 6.0 (float (or (and (not noninteractive) (frame-char-width)) 8)))))
        (max 28 (round (/ dp cw))))))))

(defun egaf-telegram--effective-theme (saved)
  "Resolve startup theme from SAVED settings, global appearance, or default."
  (let* ((s-th (and (stringp (plist-get saved :theme))
                    (intern (plist-get saved :theme))))
         (g-prefs (and (null s-th)
                       (not noninteractive)
                       (not (eq egfx-default-backend 'mock))
                       (fboundp 'egaf-load-global-appearance)
                       (egaf-load-global-appearance)))
         (g-th (plist-get g-prefs :palette)))
    (cond
     ((memq s-th '(emacs tg-night tg-day)) s-th)
     ((memq g-th '(emacs tg-night tg-day)) g-th)
     ((eq g-th 'daylight) 'tg-day)
     ((memq g-th '(cosmos night dark)) 'tg-night)
     (t egaf-telegram-default-theme))))

(defun egaf-telegram--startup-palette ()
  "Resolve persisted or default palette before Frame 0 mounts."
  (egaf-telegram-ui-palette
   (egaf-telegram--effective-theme (egaf-telegram-api-load-settings))))

(defun egaf-telegram--parse-saved-font (raw &optional global-fallback)
  "Resolve persisted RAW font string (`\"pair:L|C\"' or symbol) into preset spec."
  (let ((presets (or egaf-telegram-font-presets egaf-typography-presets)))
    (cond
     ((and (stringp raw) (string-prefix-p "pair:" raw))
      (let ((parts (split-string (substring raw 5) "|")))
        (egaf-typography-pair (or (nth 0 parts) "PragmataPro")
                              (or (nth 1 parts) "LXGW WenKai"))))
     ((stringp raw)
      (let* ((sym (intern raw))
             (norm (if (assq sym presets) sym (egaf-normalize-typography-id sym))))
        (if (assq norm presets) norm (egaf-normalize-typography-id egaf-telegram-default-font))))
     ((and (consp global-fallback) (keywordp (car global-fallback)))
      global-fallback)
     ((and (symbolp global-fallback)
           (assq (egaf-normalize-typography-id global-fallback) presets))
      (egaf-normalize-typography-id global-fallback))
     (t (egaf-normalize-typography-id egaf-telegram-default-font)))))

(defun egaf-telegram--startup-typography ()
  "Resolve persisted or default typography before Frame 0 mounts."
  (let* ((saved (egaf-telegram-api-load-settings))
         (g-prefs (and (not (plist-get saved :font_preset))
                       (not noninteractive)
                       (not (eq egfx-default-backend 'mock))
                       (fboundp 'egaf-load-global-appearance)
                       (egaf-load-global-appearance)))
         (fp (egaf-telegram--parse-saved-font
              (plist-get saved :font_preset)
              (plist-get g-prefs :typography))))
    (egaf-telegram-ui-typography-spec fp)))

(defun egaf-telegram--initial-state ()
  "Construct initial reactive state plist for `egaf-telegram'."
  (let* ((mock-p (or noninteractive (eq egfx-default-backend 'mock)))
         (has-session (and (not mock-p) (egaf-telegram-api-has-local-session-p)))
         (ui-cache (and has-session (egaf-telegram-api-load-ui-cache)))
         (c-chats (plist-get ui-cache :chats))
         (c-folders (plist-get ui-cache :folders))
         (c-cid (plist-get ui-cache :active-chat-id))
         (c-chat (or (plist-get ui-cache :active-chat)
                     (and c-cid
                          (cl-find c-cid c-chats
                                   :key (lambda (c) (plist-get c :id))
                                   :test #'eql))))
         (c-tid (or (plist-get ui-cache :active-topic-id) 0))
         (c-msgs (plist-get ui-cache :messages))
         (c-pinned (plist-get ui-cache :pinned-message))
         (c-topics (plist-get ui-cache :topics))
         (saved (egaf-telegram-api-load-settings))
         (g-prefs (and (not noninteractive)
                       (not (eq egfx-default-backend 'mock))
                       (fboundp 'egaf-load-global-appearance)
                       (egaf-load-global-appearance)))
         (th (egaf-telegram--effective-theme saved))
         (fp (egaf-telegram--parse-saved-font
              (plist-get saved :font_preset)
              (plist-get g-prefs :typography)))
         (s-ret (and (stringp (plist-get saved :ret_behavior))
                     (intern (plist-get saved :ret_behavior))))
         (ret-b (if (memq s-ret '(send newline)) s-ret egaf-telegram-ret-behavior))
         (auto-r (egaf-telegram--saved-bool saved :auto_read egaf-telegram-auto-read))
         (ext-tr (egaf-telegram--saved-bool saved :external_translate nil))
         (rail-open (egaf-telegram--saved-bool saved :folder_rail_open t))
         (win-w (or (and (not noninteractive)
                         (window-live-p (selected-window))
                         (window-pixel-width (selected-window)))
                    (frame-pixel-width)))
         (eff-sc (max 0.5 (float (if (and (boundp 'egaf-scale) (numberp egaf-scale))
                                     egaf-scale
                                   1.0))))
         (info-open (and (>= (/ (float (or win-w 0)) eff-sc) 1060.0)
                         (egaf-telegram--saved-bool saved :info_open nil)))
         (notify-m (egaf-telegram--saved-bool saved :notify_mentions egaf-telegram-notify-mentions))
         (pmode (or (plist-get saved :proxy_mode) "direct"))
         (pserver (or (plist-get saved :proxy_server) "127.0.0.1"))
         (pport (or (plist-get saved :proxy_port) 7890))
         (puser (or (plist-get saved :proxy_username) ""))
         (ppass (or (plist-get saved :proxy_password) ""))
         (psec  (or (plist-get saved :proxy_secret) ""))
         (client (egaf-telegram-api-shared-client mock-p)))
    (when (and c-cid c-msgs)
      (puthash (cons c-cid c-tid)
               (list :messages c-msgs
                     :has-older (> (length c-msgs) 5)
                     :pinned-message c-pinned
                     :topics c-topics)
               (egaf-telegram-client-chat-cache client)))
    (list :client client
          :theme th
          :font-preset fp
          :ret-behavior ret-b
          :auto-read auto-r
          :external-translate ext-tr
          :folder-rail-open rail-open
          :info-open info-open
          :info-tab 'media
          :notify-mentions notify-m
          :proxy-mode pmode
          :proxy-server pserver
          :proxy-port pport
          :proxy-port-str (number-to-string pport)
          :proxy-username puser
          :proxy-password ppass
          :proxy-secret psec
          :proxy-latency ""
          :demo-mode nil
          :tab 'chats
          :settings-modal-open nil
          :contacts-modal-open nil
          :calls-modal-open nil
          :nav-drawer-open nil
          :sidebar-view 'chats
          :search-scope 'chats
          :global-msg-hits nil
          :contacts nil
          :contact-search ""
          :calls nil
          :profile-modal-open nil
          :my-first-name ""
          :my-last-name ""
          :my-bio ""
          :create-chat-kind nil
          :create-chat-title ""
          :create-chat-desc ""
          :create-chat-is-forum nil
          :create-chat-member-ids nil
          :edit-chat-modal-open nil
          :edit-chat-title ""
          :edit-chat-desc ""
          :invite-member-modal-open nil
          :invite-member-ids nil
          :topic-modal-open nil
          :topic-new-name ""
          :common-groups nil
          :folder-modal-open nil
          :folder-edit-id 0
          :folder-edit-title ""
          :folder-inc-contacts nil
          :folder-inc-non-contacts nil
          :folder-inc-groups t
          :folder-inc-channels nil
          :folder-inc-bots nil
          :folder-exc-muted nil
          :folder-exc-read nil
          :folder-inc-cids nil
          :category-unreads (plist-get ui-cache :category-unreads)
          :storage-stats nil
          :sessions-modal-open nil
          :active-sessions nil
          :mobile-pane (if c-chat 'conversation 'chats)
          :auth-state (if (or mock-p has-session) 'ready 'initializing)
          :auth-error ""
          :auth-phone ""
          :auth-code ""
          :auth-password ""
          :password-hint ""
          :qr-link ""
          :qr-path ""
          :connection-state 'ready
          :me (plist-get ui-cache :me)
          :active-folder "main"
          :folders c-folders
          :has-folders (not (null c-folders))
          :chats c-chats
          :main-unread (or (plist-get ui-cache :main-unread) 0)
          :archived-total (or (plist-get ui-cache :archived-total) 0)
          :archived-unread (or (plist-get ui-cache :archived-unread) 0)
          :chat-search ""
          :active-chat-id (and c-chat (plist-get c-chat :id))
          :active-chat c-chat
          :has-active-chat (not (null c-chat))
          :active-chat-can-send
          (if c-chat (egaf-telegram-api--json-bool (plist-get c-chat :can_send)) t)
          :active-chat-kind (or (and c-chat (plist-get c-chat :kind)) "private")
          :active-chat-muted
          (and c-chat (egaf-telegram-api--json-bool (plist-get c-chat :is_muted)))
          :active-chat-username (or (and c-chat (plist-get c-chat :username)) "")
          :active-topic-id c-tid
          :topics c-topics
          :messages c-msgs
          :msg-limit 60
          :msg-win-range nil
          :messages-loading nil
          :last-read-inbox-id 0
          :has-older (> (length c-msgs) 5)
          :older-loading nil
          :scrolled-up nil
          :viewing-history-slice nil
          :pinned-message c-pinned
          :pinned-hidden nil
          :pinned-list-open nil
          :pinned-list-items nil
          :jump-date-open nil
          :jump-date-str ""
          :selected-msg-id nil
          :flash-msg-id nil
          :marked-msg-ids nil
          :revealed-spoilers nil
          :translations nil
          :transcriptions nil
          :reaction-picker-msg nil
          :reaction-who-open nil
          :reaction-who-items nil
          :draft (or (and c-chat (plist-get c-chat :draft)) "")
          :silent-send nil
          :recording-voice nil
          :recording-sec 0.0
          :completion-open nil
          :completion-prefix ""
          :completion-items nil
          :completion-idx 0
          :attach-modal-open nil
          :attach-paths nil
          :attach-path ""
          :attach-caption ""
          :attach-as-photo t
          :attach-spoiler nil
          :attach-silent nil
          :sticker-set-open nil
          :sticker-set-data nil
          :scheduled-queue-open nil
          :scheduled-messages nil
          :reply-to nil
          :editing-msg nil
          :emoji-open nil
          :picker-tab 'emoji
          :picker-stickers nil
          :picker-gifs nil
          :schedule-modal-open nil
          :poll-modal-open nil
          :poll-question ""
          :poll-opt-1 ""
          :poll-opt-2 ""
          :poll-opt-3 ""
          :poll-opt-4 ""
          :poll-anonymous t
          :poll-multiple nil
          :join-modal-open nil
          :join-target ""
          :thread-modal-open nil
          :thread-root-msg nil
          :thread-messages nil
          :chat-search-open nil
          :chat-search-query ""
          :chat-search-hits nil
          :chat-search-idx 0
          :chat-profile nil
          :shared-items nil
          :forward-msg nil
          :forward-no-quote nil
          :forward-search ""
          :media-open nil
          :media-items nil
          :media-idx 0
          :media-zoom 1.0
          :media-rotation 0.0
          :media-pan-x 0.0
          :media-pan-y 0.0
          :media-video-playing nil
          :media-video-frame ""
          :media-video-pos 0.0
          :media-video-dur 0.0
          :media-video-w 640
          :media-video-h 360
          :media-video-speed 1.0
          :media-video-muted nil
          :media-video-loop nil
          :lightbox-msg nil
          :lightbox-items nil
          :lightbox-idx 0
          :voice-msg nil
          :voice-playing nil
          :voice-pos 0.0
          :voice-dur 0.0
          :voice-speed 1.0
          :loading (not (consp c-chats)))))

(defun egaf-telegram--ensure-gui-on-attach (app)
  "Select initial conversation when headless `egaf-telegram' attaches a GUI view."
  (when (and (egaf-live-p app)
             (memq (egaf-app-name app) '(egaf-telegram egaf-telegram-sidebar))
             (egaf-has-view-p app))
    (when-let* ((cl (egaf-untracked (egaf-get app :client))))
      (egaf-telegram-api-ensure-gui-chat cl app))))

(add-hook 'egaf-app-mount-hook #'egaf-telegram--ensure-gui-on-attach)

(defun egaf-telegram--on-mount (app)
  "Attach APP to shared TDLib client, sync sibling state, or bootstrap worker."
  (let* ((th (egaf-untracked (egaf-get app :theme)))
         (fp (egaf-untracked (egaf-get app :font-preset)))
         (cl (egaf-untracked (egaf-get app :client)))
         (already-live (egaf-telegram-api-attach-app cl app)))
    (egaf-telegram-ui-apply-style app th fp)
    (egaf-telegram--setup-dnd app)
    (if already-live
        (progn
          (egaf-telegram-api-mirror-from-sibling cl app)
          (when (egaf-has-view-p app)
            (egaf-telegram-api-ensure-gui-chat cl app)
            (when (consp (egaf-untracked (egaf-get app :messages)))
              (egaf-telegram-api-scroll-bottom app))))
      (when (and (egaf-has-view-p app)
                 (consp (egaf-untracked (egaf-get app :messages))))
        (egaf-telegram-api-scroll-bottom app))
      (egaf-telegram-api-bootstrap cl app))))

(defun egaf-telegram--on-unmount (app)
  "Flush settings/cache and shut down TDLib worker when last instance unmounts."
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (egaf-telegram-api-flush-settings app)
    (egaf-telegram-api-save-ui-cache app t)
    (egaf-telegram-api-detach-app cl app)
    (when (and (not (bound-and-true-p egaf-telegram--quitting))
               (not (bound-and-true-p egaf-telegram-mode-line-mode))
               (null (egaf-app-find 'egaf-telegram))
               (null (egaf-app-find 'egaf-telegram-sidebar)))
      (egaf-telegram-api-stop cl))))

(defun egaf-telegram--kill-emacs-cleanup ()
  "Flush UI caches/settings and stop TDLib worker cleanly when Emacs exits."
  (let ((stopped nil))
    (dolist (sym '(egaf-telegram egaf-telegram-sidebar))
      (when-let* ((a (egaf-app-find sym))
                  (cl (egaf-untracked (egaf-get a :client))))
        (egaf-telegram-api-flush-settings a)
        (egaf-telegram-api-save-ui-cache a t)
        (unless stopped
          (egaf-telegram-api-stop cl)
          (setq stopped t))))))

(add-hook 'kill-emacs-hook #'egaf-telegram--kill-emacs-cleanup)

(defun egaf-telegram--on-escape (app)
  "Dismiss topmost Telegram overlay, fullscreen viewer, modal, or compose."
  (cond
   ((or (egaf-untracked (egaf-get app :media-open))
        (egaf-untracked (egaf-get app :lightbox-msg)))
    (egaf-telegram-api-close-media-viewer app)
    t)
   ((egaf-untracked (egaf-get app :reaction-picker-msg))
    (egaf-set app :reaction-picker-msg nil)
    t)
   ((egaf-untracked (egaf-get app :reaction-who-open))
    (egaf-set app :reaction-who-open nil)
    t)
   ((egaf-untracked (egaf-get app :sticker-set-open))
    (egaf-set app :sticker-set-open nil)
    t)
   ((egaf-untracked (egaf-get app :attach-modal-open))
    (egaf-batch
      (egaf-set app :attach-modal-open nil)
      (egaf-set app :attach-paths nil)
      (egaf-set app :attach-path ""))
    t)
   ((egaf-untracked (egaf-get app :scheduled-queue-open))
    (egaf-set app :scheduled-queue-open nil)
    t)
   ((egaf-untracked (egaf-get app :pinned-list-open))
    (egaf-set app :pinned-list-open nil)
    t)
   ((egaf-untracked (egaf-get app :jump-date-open))
    (egaf-set app :jump-date-open nil)
    t)
   ((egaf-untracked (egaf-get app :folder-modal-open))
    (egaf-set app :folder-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :edit-chat-modal-open))
    (egaf-set app :edit-chat-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :invite-member-modal-open))
    (egaf-set app :invite-member-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :topic-modal-open))
    (egaf-set app :topic-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :sessions-modal-open))
    (egaf-set app :sessions-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :recording-voice))
    (egaf-telegram-api-stop-voice-recording
     (egaf-untracked (egaf-get app :client)) app nil)
    t)
   ((egaf-untracked (egaf-get app :completion-open))
    (egaf-batch
      (egaf-set app :completion-open nil)
      (egaf-set app :completion-items nil))
    t)
   ((egaf-untracked (egaf-get app :schedule-modal-open))
    (egaf-set app :schedule-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :poll-modal-open))
    (egaf-set app :poll-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :join-modal-open))
    (egaf-set app :join-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :thread-modal-open))
    (egaf-batch
      (egaf-set app :thread-modal-open nil)
      (egaf-set app :thread-root-msg nil)
      (egaf-set app :thread-messages nil))
    t)
   ((egaf-untracked (egaf-get app :forward-msg))
    (egaf-batch
      (egaf-set app :forward-msg nil)
      (egaf-set app :forward-search ""))
    t)
   ((egaf-untracked (egaf-get app :profile-modal-open))
    (egaf-set app :profile-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :create-chat-kind))
    (egaf-set app :create-chat-kind nil)
    t)
   ((egaf-untracked (egaf-get app :contacts-modal-open))
    (egaf-set app :contacts-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :calls-modal-open))
    (egaf-set app :calls-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :settings-modal-open))
    (egaf-set app :settings-modal-open nil)
    t)
   ((egaf-untracked (egaf-get app :nav-drawer-open))
    (egaf-set app :nav-drawer-open nil)
    t)
   ((consp (egaf-untracked (egaf-get app :marked-msg-ids)))
    (egaf-set app :marked-msg-ids nil)
    t)
   ((not (eq (egaf-untracked (egaf-get app :sidebar-view)) 'chats))
    (egaf-batch
      (egaf-set app :sidebar-view 'chats)
      (egaf-set app :chat-search "")
      (egaf-set app :global-msg-hits nil))
    (egaf-telegram-api-load-chats (egaf-untracked (egaf-get app :client)) app "main")
    t)
   ((egaf-untracked (egaf-get app :emoji-open))
    (egaf-set app :emoji-open nil)
    t)
   ((egaf-untracked (egaf-get app :chat-search-open))
    (egaf-set app :chat-search-open nil)
    t)
   ((or (egaf-untracked (egaf-get app :reply-to))
        (egaf-untracked (egaf-get app :editing-msg)))
    (egaf-batch
      (egaf-set app :reply-to nil)
      (when (egaf-untracked (egaf-get app :editing-msg))
        (egaf-set app :editing-msg nil)
        (egaf-set app :draft "")))
    t)
   ((eq (egaf-untracked (egaf-get app :tab)) 'settings)
    (egaf-set app :tab 'chats)
    (egaf-set app :settings-modal-open nil)
    t)
   ((and (egaf-untracked (egaf-get app :info-open))
         (null (egaf-layout-rect app 'tg-info-dock)))
    (egaf-set app :info-open nil)
    t)
   ((and (eq (egaf-untracked (egaf-get app :mobile-pane)) 'conversation)
         (egaf-layout-rect app 'tg-btn-back-chats))
    (egaf-set app :mobile-pane 'chats)
    t)
   (t nil)))

(defun egaf-telegram--shortcuts ()
  "Return parameterized folder shortcuts alist for `egaf-telegram'."
  (list
   (cons "1" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "main")))
   (cons "2" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "unread")))
   (cons "3" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "archive")))))

(egaf-defapp egaf-telegram
  :doc "Open the graphical Telegram Desktop client inside Emacs."
  :buffer "*egaf-telegram*"
  :width 1240 :height 800
  :palette (egaf-telegram--startup-palette)
  :typography (egaf-telegram--startup-typography)
  :keymap egaf-telegram-map
  :actions (egaf-telegram--actions)
  :queries (egaf-telegram--queries)
  :bookmark-make #'egaf-telegram--bookmark-make
  :bookmark-jump #'egaf-telegram--bookmark-jump
  :state #'egaf-telegram--initial-state
  :render #'egaf-telegram-ui-render
  :on-mount #'egaf-telegram--on-mount
  :on-unmount #'egaf-telegram--on-unmount
  :on-escape #'egaf-telegram--on-escape
  :shortcuts (egaf-telegram--shortcuts))

(egaf-defapp egaf-telegram-sidebar
  :doc "Toggle the compact docked Telegram side-window client beside code buffers."
  :buffer "*egaf-telegram-sidebar*"
  :side 'right
  :side-width (egaf-telegram--resolve-sidebar-columns)
  :toggle t
  :palette (egaf-telegram--startup-palette)
  :typography (egaf-telegram--startup-typography)
  :keymap egaf-telegram-map
  :actions (egaf-telegram--actions)
  :queries (egaf-telegram--queries)
  :state #'egaf-telegram--initial-state
  :render #'egaf-telegram-ui-render-sidebar
  :on-mount #'egaf-telegram--on-mount
  :on-unmount #'egaf-telegram--on-unmount
  :on-escape #'egaf-telegram--on-escape
  :shortcuts (egaf-telegram--shortcuts))

(provide 'egaf-telegram)
;;; egaf-telegram.el ends here
