;;; egaf-telegram.el --- Declarative GPU Telegram Desktop client for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.1
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Package-Requires: ((emacs "29.1") (egfx "0.2.27") (egaf "0.1.20"))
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
;; Default typography preset symbol (`system', `wenkai', `sarasa-geek', etc.).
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
;; Side-window width in character columns for `egaf-telegram-sidebar' (default 42).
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
;; Function: egaf-telegram-mark-read ()
;; Send explicit read receipt (`viewMessages') for the active conversation.
;;;###autoload (autoload 'egaf-telegram-mark-read "egaf-telegram" nil t)
;;
;; Function: egaf-telegram-chat-buffer ()
;; Project active Telegram conversation into a native Emacs buffer (`RET' replies).
;;;###autoload (autoload 'egaf-telegram-chat-buffer "egaf-telegram" nil t)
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
Defaults to `emacs' (OKLCH single-hue host theme); also supports official
Telegram Desktop `tg-night' and `tg-day' palettes."
  :type '(choice (const :tag "Follow Emacs Host Theme" emacs)
                 (const :tag "Telegram Night Blue" tg-night)
                 (const :tag "Telegram Classic Day" tg-day))
  :group 'egaf-telegram)

(defcustom egaf-telegram-font-presets
  '((system
     :label "原生苹方"
     :desc "SF Pro × PingFang SC"
     :sans "SF Pro Text, Helvetica Neue, PingFang SC, Segoe UI, Microsoft YaHei UI, Inter, Noto Sans CJK SC"
     :num "SF Pro Text, Helvetica Neue, PingFang SC, Segoe UI, Inter"
     :mono "SF Mono, JetBrains Mono, PragmataPro, Menlo")
    (wenkai
     :label "霞鹜文楷"
     :desc "Avenir × 霞鹜文楷"
     :sans "Avenir Next, Helvetica Neue, LXGW WenKai@1.05, PingFang SC, Microsoft YaHei UI, Noto Sans CJK SC"
     :num "Avenir Next, Helvetica Neue, LXGW WenKai@1.04, PingFang SC"
     :mono "PragmataPro, LXGW WenKai Mono, JetBrains Mono, Menlo")
    (sarasa-geek
     :label "极客更纱"
     :desc "Inter × 更纱黑体"
     :sans "Inter, Helvetica Neue, Sarasa UI SC, Sarasa Gothic SC, PingFang SC, Noto Sans CJK SC"
     :num "Inter, Helvetica Neue, Sarasa UI SC, PingFang SC"
     :mono "JetBrains Mono, Sarasa Mono SC, PragmataPro, Menlo"))
  "Curated proportional CJK × Latin typography stacks for `egaf-telegram'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'egaf-telegram)

(defcustom egaf-telegram-default-font 'system
  "Default typography preset symbol from `egaf-telegram-font-presets'."
  :type '(choice (const :tag "原生苹方" system)
                 (const :tag "霞鹜文楷" wenkai)
                 (const :tag "极客更纱" sarasa-geek)
                 symbol)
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

(defcustom egaf-telegram-sidebar-columns 42
  "Side-window width in character columns for `egaf-telegram-sidebar'."
  :type 'integer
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

(defun egaf-telegram--initial-state ()
  "Construct initial reactive state plist for `egaf-telegram'."
  (let* ((mock-p (or noninteractive (eq egfx-default-backend 'mock)))
         (saved (egaf-telegram-api-load-settings))
         (s-th (and (stringp (plist-get saved :theme))
                    (intern (plist-get saved :theme))))
         (th (if (memq s-th '(emacs tg-night tg-day))
                 s-th
               egaf-telegram-default-theme))
         (s-fp (and (stringp (plist-get saved :font_preset))
                    (intern (plist-get saved :font_preset))))
         (fp (if (and s-fp (assq s-fp egaf-telegram-font-presets))
                 s-fp
               egaf-telegram-default-font))
         (s-ret (and (stringp (plist-get saved :ret_behavior))
                     (intern (plist-get saved :ret_behavior))))
         (ret-b (if (memq s-ret '(send newline)) s-ret egaf-telegram-ret-behavior))
         (auto-r (egaf-telegram--saved-bool saved :auto_read egaf-telegram-auto-read))
         (rail-open (egaf-telegram--saved-bool saved :folder_rail_open t))
         (info-open (egaf-telegram--saved-bool saved :info_open nil))
         (pmode (or (plist-get saved :proxy_mode) "direct"))
         (pserver (or (plist-get saved :proxy_server) "127.0.0.1"))
         (pport (or (plist-get saved :proxy_port) 7890))
         (client (egaf-telegram-client-create :mock-p mock-p)))
    (list :client client
          :theme th
          :font-preset fp
          :ret-behavior ret-b
          :auto-read auto-r
          :folder-rail-open rail-open
          :info-open info-open
          :info-tab 'media
          :proxy-mode pmode
          :proxy-server pserver
          :proxy-port pport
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
          :mobile-pane 'chats
          :auth-state (if mock-p 'ready 'initializing)
          :auth-error ""
          :auth-phone ""
          :auth-code ""
          :auth-password ""
          :password-hint ""
          :qr-link ""
          :qr-path ""
          :connection-state 'ready
          :me nil
          :active-folder "main"
          :folders nil
          :has-folders nil
          :chats nil
          :main-unread 0
          :archived-total 0
          :archived-unread 0
          :chat-search ""
          :active-chat-id nil
          :active-chat nil
          :has-active-chat nil
          :active-chat-can-send t
          :active-chat-kind "private"
          :active-chat-muted nil
          :active-chat-username ""
          :active-topic-id 0
          :topics nil
          :messages nil
          :msg-limit 60
          :messages-loading nil
          :last-read-inbox-id 0
          :has-older nil
          :older-loading nil
          :scrolled-up nil
          :pinned-message nil
          :pinned-hidden nil
          :selected-msg-id nil
          :flash-msg-id nil
          :marked-msg-ids nil
          :revealed-spoilers nil
          :draft ""
          :silent-send nil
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
          :loading t)))

(defun egaf-telegram--on-mount (app)
  "Apply configured palette/typography and bootstrap TDLib worker for APP."
  (egaf-telegram-ui-apply-style
   app
   (egaf-untracked (egaf-get app :theme))
   (egaf-untracked (egaf-get app :font-preset)))
  (egaf-telegram-api-bootstrap (egaf-untracked (egaf-get app :client)) app))

(defun egaf-telegram--on-unmount (app)
  "Cleanly shut down TDLib worker and `mpv' when last instance unmounts."
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (when (and (not (bound-and-true-p egaf-telegram--quitting))
               (not (bound-and-true-p egaf-telegram-mode-line-mode))
               (null (egaf-app-find 'egaf-telegram))
               (null (egaf-app-find 'egaf-telegram-sidebar)))
      (egaf-telegram-api-stop cl))))

(defun egaf-telegram--on-escape (app)
  "Dismiss topmost Telegram overlay, fullscreen viewer, modal, or compose."
  (cond
   ((or (egaf-untracked (egaf-get app :media-open))
        (egaf-untracked (egaf-get app :lightbox-msg)))
    (egaf-telegram-api-close-media-viewer app)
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
    (egaf-set app :forward-msg nil)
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
  "Return non-conflicting keyboard shortcuts alist for `egaf-telegram'."
  (list
   (cons "/" (lambda (a) (egaf-focus a 'tg-chat-search)))
   (cons "1" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "main")))
   (cons "2" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "unread")))
   (cons "3" (lambda (a)
               (egaf-set a :tab 'chats)
               (egaf-telegram-api-load-chats (egaf-untracked (egaf-get a :client)) a "archive")))
   (cons "g" (lambda (a)
               (let ((cl (egaf-untracked (egaf-get a :client)))
                     (cid (egaf-untracked (egaf-get a :active-chat-id))))
                 (egaf-telegram-api-load-chats cl a)
                 (when cid (egaf-telegram-api-select-chat cl a cid)))))))

(egaf-defapp egaf-telegram
  :doc "Open the graphical Telegram Desktop client inside Emacs."
  :buffer "*egaf-telegram*"
  :width 1240 :height 800
  :palette (egaf-telegram-ui-palette egaf-telegram-default-theme)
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
  :side-width egaf-telegram-sidebar-columns
  :toggle t
  :palette (egaf-telegram-ui-palette egaf-telegram-default-theme)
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
