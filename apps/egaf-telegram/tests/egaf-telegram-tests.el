;;; egaf-telegram-tests.el --- Acceptance & sub-ms performance tests for egaf-telegram -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-telegram)

(ert-deftest egaf-telegram-test-desktop-clicks-fullscreen-media-features-and-perf ()
  "Verify mode-line, sub-ms isolation, fullscreen media/video, and features."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-dbl nil)
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-click
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click)
                           cap-dbl (plist-get args :on-double-click)
                           cap-resize (plist-get args :on-resize)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-telegram))
               (app (egaf-buffer-app buf)))
          (unwind-protect
              (cl-flet ((click-id (id)
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                              (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                              (funcall cap-click (list :type 'click        :button 'left :x cx :y cy)))))
                        (resize-to (w h)
                          (egfx-configure (egaf-canvas-of app) :width w :height h)
                          (when (functionp cap-resize)
                            (funcall cap-resize (egaf-canvas-of app) w h))))
                ;; 0. Native Emacs mode-line preservation gate
                (should (buffer-live-p buf))
                (should (buffer-local-value 'mode-line-format buf))
                (should-not (eq (window-parameter (selected-window) 'mode-line-format) 'none))
                (should (egaf-live-p app))
                (should (eq (egaf-get app :theme) 'emacs))
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (should (eq (egaf-style-get (egaf-style app) :typography) 'wenkai))
                (should (string-match-p "PragmataPro"
                                        (or (egaf-style-get (egaf-style app) :font-sans) "")))
                (should (string-match-p "LXGW WenKai"
                                        (or (egaf-style-get (egaf-style app) :font-sans) "")))
                (should (egaf-layout-rect app 'tg-btn-font))
                (should (null (egaf-layout-audit app)))

                ;; 1. Sub-millisecond Composer Signal Isolation Benchmark
                ;; Typing in composer must NOT mark root-dirty or rebuild timeline/chat-list!
                (egaf-focus app 'tg-composer-input)
                (let ((raw-before (egaf-app-raw-tree app))
                      (t0 (float-time)))
                  (dotimes (_ 16)
                    (egaf-editable-type app 'tg-composer-input "a"))
                  (let ((avg-ms (/ (* (- (float-time) t0) 1000.0) 16.0)))
                    ;; Root raw-tree stayed eq (0 root rebuilds across 16 keystrokes!)
                    (should (eq (egaf-app-raw-tree app) raw-before))
                    (should (< avg-ms (if (getenv "CI") 30.0 5.0)))))
                (egaf-set app :draft "")

                ;; 2. Cycle all 3 themes (`emacs` -> `tg-night` -> `tg-day` -> `emacs`)
                (dolist (expected '(tg-night tg-day emacs))
                  (click-id 'tg-rail-theme)
                  (should (eq (egaf-get app :theme) expected))
                  (should (null (egaf-layout-audit app))))

                ;; 3. Folder rail, Jump to Next Unread (`u`) & Forum Topic filtering
                (should (eql (egaf-get app :active-chat-id) 777001))
                (click-id 'tg-topic-12)
                (should (= (egaf-get app :active-topic-id) 12))
                (should (= (length (egaf-get app :messages)) 1))
                (click-id 'tg-topic-0)
                (should (= (egaf-get app :active-topic-id) 0))
                (should (>= (length (egaf-get app :messages)) 6))

                ;; 4. 100% Full-Viewport Cinema Media Gallery & Video Transport Controls
                (click-id 'tg-media-106)
                (should (eq (egaf-get app :media-open) t))
                (let ((vr (egaf-layout-rect app 'tg-media-viewer)))
                  (should vr)
                  (should (= (round (nth 2 vr)) 1240))
                  (should (= (round (nth 3 vr)) 800)))
                ;; Occluded 2-pane workspace underneath is omitted for sub-ms 24 FPS playback!
                (should (null (egaf-layout-rect app 'tg-chat-list-pane)))
                (should (egaf-layout-rect app 'tg-video-transport))
                (should (egaf-layout-rect app 'tg-video-scrubber))
                (should (egaf-layout-rect app 'tg-media-filmstrip))
                (should (null (egaf-layout-audit app)))
                ;; Video controls: speed, mute, zoom, rotate, next media in gallery
                (click-id 'tg-btn-video-speed)
                (should (< (abs (- (egaf-get app :media-video-speed) 1.25)) 0.01))
                (click-id 'tg-btn-video-mute)
                (should (eq (egaf-get app :media-video-muted) t))
                (click-id 'tg-btn-media-zoom-in)
                (should (< (abs (- (egaf-get app :media-zoom) 1.25)) 0.01))
                (click-id 'tg-btn-media-rotate)
                (should (= (round (egaf-get app :media-rotation)) 90))
                (click-id 'tg-btn-media-next)
                (should (= (egaf-get app :media-idx) 1))
                (should (= (round (egaf-get app :media-zoom)) 1))
                (should (null (egaf-layout-audit app)))
                (egaf-dismiss-or-escape app)
                (should (null (egaf-get app :media-open)))
                (should (egaf-layout-rect app 'tg-chat-list-pane))

                ;; 5. Message Single-Click Geometry Invariance, Double-Click Reply, Thread Modal, Batch Bar & `↓` FAB
                (egaf-scroll-into-view app 'tg-msg-scroll 'tg-msg-102 24.0 nil)
                (let ((r-before (egaf-layout-rect app 'tg-msg-102))
                      (rc-before (egaf-app-render-count app)))
                  (click-id 'tg-msg-102)
                  ;; Single left-click NEVER resizes, outlines, or re-renders message bubbles,
                  ;; while updating `:selected-msg-id` for keyboard actions!
                  (should (equal (egaf-layout-rect app 'tg-msg-102) r-before))
                  (should (= (egaf-app-render-count app) rc-before))
                  (should (eql (egaf-get app :selected-msg-id) 102))
                  ;; Double-click immediately activates Reply to message 102!
                  (let ((cx (+ (nth 0 r-before) (* 0.5 (nth 2 r-before))))
                        (cy (+ (nth 1 r-before) (* 0.5 (nth 3 r-before)))))
                    (funcall cap-dbl (list :type 'double-click :button 'left :clicks 2 :x cx :y cy))
                    (should (eql (plist-get (egaf-get app :reply-to) :id) 102))
                    (should (egaf-layout-rect app 'tg-btn-cancel-reply))
                    (click-id 'tg-btn-cancel-reply)
                    (should (null (egaf-get app :reply-to)))
                    ;; Right-click opens Telegram Context Menu without resizing bubble,
                    ;; and clicking popup menu item ("Copy Text" = item 8) succeeds with 0 arity error!
                    (funcall cap-down (list :type 'pointer-down :button 'right :x cx :y cy))
                    (should (equal (egaf-layout-rect app 'tg-msg-102) r-before))
                    (should (egaf-layout-rect app 'egaf-popup-item-0))
                    (click-id 'egaf-popup-item-8)
                    (should (string-match-p "EGAF 0\\.1\\.17" (or (car kill-ring) "")))))
                (click-id 'tg-thread-btn-102)
                (should (eq (egaf-get app :thread-modal-open) t))
                (should (egaf-layout-rect app 'tg-thread-modal))
                (should (= (length (egaf-get app :thread-messages)) 1))
                (should (null (egaf-layout-audit app)))
                (egaf-dismiss-or-escape app)
                (should (null (egaf-get app :thread-modal-open)))

                (egaf-telegram-api-toggle-mark-message app 102)
                (egaf-telegram-api-toggle-mark-message app 104)
                (should (egaf-layout-rect app 'tg-batch-bar))
                (should (null (egaf-layout-audit app)))
                (egaf-dismiss-or-escape app)
                (should (null (egaf-get app :marked-msg-ids)))

                (egaf-set app :scrolled-up t)
                (should (egaf-layout-rect app 'tg-btn-scroll-bottom))
                (click-id 'tg-btn-scroll-bottom)
                (should (null (egaf-get app :scrolled-up)))

                ;; 6. Tabbed `Emoji · Stickers · GIFs` Picker, Create Poll & Dice
                (click-id 'tg-btn-emoji)
                (should (eq (egaf-get app :emoji-open) t))
                (click-id 'tg-picker-tab-stickers)
                (should (eq (egaf-get app :picker-tab) 'stickers))
                (let ((cnt-before (length (egaf-get app :messages))))
                  (click-id 'tg-pick-sticker-0)
                  (should (null (egaf-get app :emoji-open)))
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before))))

                (egaf-app-call app :create-poll)
                (should (eq (egaf-get app :poll-modal-open) t))
                (egaf-set app :poll-question "Favorite EGAF backend?")
                (egaf-set app :poll-opt-1 "Metal 120Hz")
                (egaf-set app :poll-opt-2 "Vulkan / D3D11")
                (let ((cnt-before (length (egaf-get app :messages))))
                  (click-id 'tg-btn-submit-poll)
                  (should (null (egaf-get app :poll-modal-open)))
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before))))

                (let ((cnt-before (length (egaf-get app :messages))))
                  (egaf-telegram-api-send-dice (egaf-get app :client) app "🎲")
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before)))
                  (should (null (egaf-layout-audit app))))

                ;; 7. Rich TDLib Content Types (VideoNote, AnimatedEmoji, Contact, Location, Call, Quote)
                (let ((now 1798300800))
                  (egaf-set
                   app :messages
                   (append
                    (egaf-get app :messages)
                    (list
                     (list :id 810 :chat_id 777001 :sender_id 2002 :sender_name "Marco"
                           :is_outgoing nil :date now :delivery "incoming" :preview "Video note"
                           :content '(:kind "video_note" :duration 12 :width 240 :height 240 :thumb nil :file nil))
                     (list :id 811 :chat_id 777001 :sender_id 2002 :sender_name "Marco"
                           :is_outgoing nil :date now :delivery "incoming" :preview "🔥"
                           :content '(:kind "animated_emoji" :emoji "🔥" :width 128 :height 128 :file nil))
                     (list :id 812 :chat_id 777001 :sender_id 2003 :sender_name "Elena"
                           :is_outgoing nil :date now :delivery "incoming" :preview "Contact"
                           :content '(:kind "contact" :full_name "Linus Torvalds" :phone_number "+1 503 555 0199" :user_id 777002))
                     (list :id 813 :chat_id 777001 :sender_id 2003 :sender_name "Elena"
                           :is_outgoing nil :date now :delivery "incoming" :preview "Location"
                           :content '(:kind "location" :latitude 37.7749 :longitude -122.4194 :venue_title "San Francisco" :venue_address "Market St"))
                     (list :id 814 :chat_id 777001 :sender_id 2003 :sender_name "Elena"
                           :is_outgoing nil :date now :delivery "incoming" :preview "Call"
                           :content '(:kind "call" :duration 185 :is_video t :is_missed nil))
                     (list :id 815 :chat_id 777001 :sender_id 2003 :sender_name "Elena"
                           :is_outgoing nil :date now :delivery "incoming" :preview "Quote"
                           :content '(:kind "text" :text "Quoted architecture invariant"
                                      :entities ((:start 0 :end 29 :kind "quote" :extra "")))))))
                  (should (egaf-layout-rect app 'tg-vnote-810))
                  (should (null (egaf-layout-audit app))))

                ;; 8. Inline Bot Keyboard (`777005`), Voice, Channel Poll & Long URL Wrapping
                (click-id 'tg-chat-777005)
                (should (eql (egaf-get app :active-chat-id) 777005))
                (should (egaf-layout-rect app 'tg-ik-601-0-0))
                (click-id 'tg-ik-601-0-0)
                (should (null (egaf-layout-audit app)))

                (click-id 'tg-chat--1001889900)
                (should (egaf-layout-rect app 'tg-channel-footer))
                (click-id 'tg-poll-402-1)
                (let* ((poll-msg (cl-find 402 (egaf-get app :messages)
                                          :key (lambda (m) (plist-get m :id))))
                       (opt1 (nth 1 (plist-get (plist-get poll-msg :content) :options))))
                  (should (plist-get opt1 :is_chosen)))

                (click-id 'tg-chat-777002)
                (let ((before-cnt (length (egaf-get app :messages)))
                      (url-str "https://emacs-gfx.github.io/egaf/declarative-components-and-reactive-signals-reference-guide-for-desktop-applications"))
                  (egaf-focus app 'tg-composer-input)
                  (egaf-editable-type app 'tg-composer-input "Line 1")
                  (egaf-dispatch-key app "S-RET")
                  (egaf-editable-type app 'tg-composer-input url-str)
                  (egaf-dispatch-key app "RET")
                  (should (equal (egaf-get app :draft) ""))
                  (should (= (length (egaf-get app :messages)) (1+ before-cnt)))
                  (should (null (egaf-layout-audit app))))

                ;; 9. Centered Floating Modals (`Contacts`, `Calls`, `Settings`) & Responsive Splits
                (click-id 'tg-btn-menu)
                (should (equal (mapcar #'round (egaf-layout-rect app 'tg-nav-drawer))
                               '(0 0 284 800)))
                (click-id 'tg-nav-contacts)
                (should (egaf-layout-rect app 'tg-contacts-modal))
                (should (egaf-layout-rect app 'tg-chat-list-pane))
                (should (null (egaf-layout-audit app)))
                (egaf-dismiss-or-escape app)

                (click-id 'tg-btn-menu)
                (click-id 'tg-nav-calls)
                (should (egaf-layout-rect app 'tg-calls-modal))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-btn-calls-close)

                (click-id 'tg-btn-menu)
                (click-id 'tg-nav-settings)
                (should (egaf-layout-rect app 'tg-settings-modal))
                (should (null (egaf-layout-audit app)))
                (click-id 'egaf-set-typo-source-sans)
                (should (eq (egaf-get app :font-preset) 'source-sans))
                (should (eq (egaf-style-get (egaf-style app) :typography) 'source-sans))
                (click-id 'egaf-set-typo-wenkai)
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (should (null (egaf-layout-audit app)))
                (egaf-dismiss-or-escape app)

                (resize-to 820 760)
                (should (egaf-layout-rect app 'tg-compact-folders))
                (should (null (egaf-layout-audit app)))

                (resize-to 500 760)
                (should (egaf-layout-rect app 'tg-btn-back-chats))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-btn-back-chats)
                (should (egaf-layout-rect app 'tg-chat-list-pane))
                (should (null (egaf-layout-audit app)))

                ;; 10. Pin Group via Right-Click Context Menu, Header `⋮` Menu, Info Dock & Omnibox `C-c j`
                (resize-to 1240 800)
                (let ((r777004 (egaf-layout-rect app 'tg-chat-777004)))
                  (should r777004)
                  (should-not (plist-get (cl-find 777004 (egaf-get app :chats)
                                                  :key (lambda (c) (plist-get c :id)))
                                         :is_pinned))
                  ;; Right-click group `777004` ("Rust & wgpu Systems") -> click `Pin to Top` (`egaf-popup-item-0`)
                  (let ((cx (+ (nth 0 r777004) (* 0.5 (nth 2 r777004))))
                        (cy (+ (nth 1 r777004) (* 0.5 (nth 3 r777004)))))
                    (funcall cap-down (list :type 'pointer-down :button 'right :x cx :y cy))
                    (should (egaf-layout-rect app 'egaf-popup-item-0))
                    (click-id 'egaf-popup-item-0)))
                (let ((pinned-ids (mapcar (lambda (c) (plist-get c :id))
                                          (cl-remove-if-not (lambda (c) (plist-get c :is_pinned))
                                                            (egaf-get app :chats)))))
                  (should (memql 777004 pinned-ids)))
                ;; Click group `777004` and unpin via Header `⋮` (`tg-btn-chat-more` -> `egaf-popup-item-0`)
                (click-id 'tg-chat-777004)
                (should (eql (egaf-get app :active-chat-id) 777004))
                (click-id 'tg-btn-chat-more)
                (should (egaf-layout-rect app 'egaf-popup-item-0))
                (click-id 'egaf-popup-item-0)
                (should-not (plist-get (egaf-get app :active-chat) :is_pinned))
                ;; Pin & unpin via `:toggle-pin-chat` (`p`) and Right Info Pane (`tg-info-btn-pin`)
                (egaf-app-call app :toggle-pin-chat)
                (should (plist-get (egaf-get app :active-chat) :is_pinned))
                (click-id 'tg-btn-info)
                (should (egaf-layout-rect app 'tg-info-btn-pin))
                (click-id 'tg-info-btn-pin)
                (should-not (plist-get (egaf-get app :active-chat) :is_pinned))
                (click-id 'tg-btn-close-info)

                ;; Forward modal search + Forward Without Quote (`:send_copy`)
                (egaf-app-call app :forward)
                (should (egaf-get app :forward-msg))
                (egaf-set app :forward-no-quote t)
                (egaf-set app :forward-search "Saved")
                (click-id 'tg-fwd-target-777000)
                (should (null (egaf-get app :forward-msg)))
                (click-id 'tg-chat-777000)
                (should (equal (plist-get (car (last (egaf-get app :messages))) :forward_from) ""))

                ;; Draft persistence across chat switch
                (click-id 'tg-chat-777002)
                (egaf-focus app 'tg-composer-input)
                (egaf-editable-type app 'tg-composer-input "Unsent draft check")
                (click-id 'tg-chat-777001)
                (should (equal (plist-get (cl-find 777002 (egaf-get app :chats)
                                                   :key (lambda (c) (plist-get c :id)))
                                          :draft)
                               "Unsent draft check"))
                (click-id 'tg-chat-777002)
                (should (equal (egaf-get app :draft) "Unsent draft check"))
                (egaf-set app :draft "")

                ;; Centered GPU Omnibox (`egaf-telegram-search` / `C-c j`) render & selection
                (let ((pop (egaf-telegram-search "Emacs")))
                  (unwind-protect
                      (progn
                        (should (egaf-popup-live-p pop))
                        (let ((papp (egaf-popup-app pop)))
                          (should (egaf-live-p papp))
                          (should (> (length (egaf-get papp :items)) 0))
                          (let ((km (current-local-map)))
                            (ignore km))
                          (egaf-telegram-api-select-chat
                           (egaf-get app :client) app
                           (plist-get (car (egaf-get papp :items)) :id))))
                    (when (egaf-popup-live-p pop)
                      (egaf-popup-close pop))))
                (should (eql (egaf-get app :active-chat-id) 777001))

                ;; Pin & Unpin Message via Pinned Banner menu (`tg-btn-pinned-menu`)
                (should (egaf-layout-rect app 'tg-pinned-banner))
                (click-id 'tg-btn-pinned-menu)
                (should (egaf-layout-rect app 'egaf-popup-item-1))
                (click-id 'egaf-popup-item-1)
                (should (null (egaf-get app :pinned-message)))

                ;; Delete active bot chat (`777005`) cleans up list and advances active chat
                (click-id 'tg-chat-777005)
                (should (eql (egaf-get app :active-chat-id) 777005))
                (egaf-telegram-api-delete-chat (egaf-get app :client) app 777005 nil)
                (should-not (eql (egaf-get app :active-chat-id) 777005))
                (should-not (cl-find 777005 (egaf-get app :chats)
                                     :key (lambda (c) (plist-get c :id))))

                ;; 11. Queries, Spatial DOM, Native Buffer & Org Links
                (click-id 'tg-chat-777002)
                (egaf-dom-ensure-synced app)
                (should (> (length (egaf-dom-items 'chats app)) 0))
                (should (> (length (egaf-dom-items 'messages app)) 0))
                (with-temp-buffer
                  (egaf-telegram-org-insert-link)
                  (should (string-match-p "\\[\\[tg:chat:" (buffer-string))))
                (egaf-telegram-chat-buffer)
                (when-let* ((cbuf (get-buffer "*Telegram Chat: Alice Chen*")))
                  (should (buffer-live-p cbuf))
                  (kill-buffer cbuf)))
            (when (buffer-live-p buf)
              (egaf-unmount app)
              (kill-buffer buf))))))))

(ert-deftest egaf-telegram-test-video-frame-streamer-pipeline ()
  "Verify `scripts/video-frame-stream.py' decodes MJPEG ring frames via ffmpeg."
  (let ((ffmpeg (executable-find "ffmpeg"))
        (py (executable-find "python3"))
        (script (egaf-telegram-api--video-stream-script)))
    (when (and ffmpeg py script)
      (let* ((tmp-dir (make-temp-file "egaf-tg-vidtest-" t))
             (sample-mp4 (expand-file-name "sample.mp4" tmp-dir))
             (ring-dir (expand-file-name "ring" tmp-dir)))
        (unwind-protect
            (when (zerop (call-process
                          ffmpeg nil nil nil
                          "-hide_banner" "-loglevel" "error" "-y"
                          "-f" "lavfi" "-i" "color=c=navy:s=320x180:d=0.6:r=12"
                          "-pix_fmt" "yuv420p" sample-mp4))
              (with-temp-buffer
                (should (zerop (call-process
                                py nil (current-buffer) nil
                                script "--input" sample-mp4
                                "--out-dir" ring-dir "--fps" "12")))
                (let ((out (buffer-string)))
                  (should (string-match-p "^META " out))
                  (should (string-match-p "^FRAME " out))
                  (should (string-match-p "^EOF" out))
                  (should (consp (directory-files ring-dir t "\\.jpg\\'"))))))
          (ignore-errors (delete-directory tmp-dir t)))))))

(ert-deftest egaf-telegram-test-tdlib-worker-media-and-unlisted-chat-isolation ()
  "Verify `tdlib-worker.py' never downloads unlisted/sidebar/full-res media unprompted."
  (let ((py (executable-find "python3"))
        (script (egaf-telegram-api--worker-script)))
    (should py)
    (should (and script (file-exists-p script)))
    (let ((tmp-dir (make-temp-file "egaf-tg-isotest-" t)))
      (unwind-protect
          (with-temp-buffer
            (let ((code
                   (call-process
                    py nil (current-buffer) nil
                    "-c"
                    "
import importlib.util, io, json, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location('tdw', sys.argv[1])
tdw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tdw)

class FakeTd:
    def __init__(self):
        self.sent = []
    def send(self, q):
        self.sent.append(q)

w = tdw.TelegramWorker(Path(sys.argv[2]), tdjson_lib='/nonexistent/libtdjson.dylib')
fake = FakeTd()
w.td = fake
w.auth_state = 'ready'
out_buf = io.StringIO()
sys.stdout = out_buf

def mk_file(fid, size=200000):
    return {
        '@type': 'file',
        'id': fid,
        'size': size,
        'expected_size': size,
        'local': {'path': '', 'is_downloading_active': False, 'is_downloading_completed': False, 'downloaded_size': 0},
        'remote': {'id': f'rem_{fid}'},
    }

def mk_photo_msg(mid, cid, mid_fid, big_fid, sender_uid=0):
    return {
        '@type': 'message',
        'id': mid,
        'chat_id': cid,
        'date': 1798300000,
        'sender_id': {'@type': 'messageSenderUser', 'user_id': sender_uid} if sender_uid else {'@type': 'messageSenderChat', 'chat_id': cid},
        'content': {
            '@type': 'messagePhoto',
            'caption': {'@type': 'formattedText', 'text': 'cat', 'entities': []},
            'photo': {
                'sizes': [
                    {'type': 'x', 'width': 800, 'height': 600, 'photo': mk_file(mid_fid, 120000)},
                    {'type': 'w', 'width': 2560, 'height': 1920, 'photo': mk_file(big_fid, 900000)},
                ]
            },
        },
    }

# 1. Unlisted forwarded-source channel (positions=[] like @unlisted_feed) must trigger ZERO downloads & ZERO patches!
w._process_td_object({
    '@type': 'updateNewChat',
    'chat': {
        'id': -100999,
        'title': 'Unlisted_Feed',
        'type': {'@type': 'chatTypeSupergroup', 'supergroup_id': 999, 'is_channel': True},
        'positions': [],
        'photo': {'small': mk_file(101, 8000)},
        'last_message': mk_photo_msg(724, -100999, 102, 103),
    },
})
w._process_td_object({
    '@type': 'updateChatLastMessage',
    'chat_id': -100999,
    'positions': [],
    'last_message': mk_photo_msg(724, -100999, 102, 103),
})
w._process_td_object({
    '@type': 'updateNewMessage',
    'message': mk_photo_msg(725, -100999, 104, 105),
})
assert not w._chats_dirty, 'unlisted chat marked _chats_dirty'
assert -100999 not in w._patched_chats, 'unlisted chat leaked into _patched_chats'
assert [q for q in fake.sent if q.get('@type') == 'downloadFile'] == [], f'unlisted leaked downloads: {fake.sent}'

# 2. Listed sidebar chat (unopened) downloads ONLY its small chat avatar (201), NEVER last_message photo or background updateNewMessage media!
w._process_td_object({'@type': 'updateUser', 'user': {'id': 42, 'first_name': 'Bob', 'profile_photo': {'small': mk_file(299, 8000)}}})
w._process_td_object({
    '@type': 'updateNewChat',
    'chat': {
        'id': -100100,
        'title': 'Tech_Updates',
        'type': {'@type': 'chatTypeSupergroup', 'supergroup_id': 100, 'is_channel': True},
        'positions': [{'list': {'@type': 'chatListMain'}, 'order': '9000', 'is_pinned': False}],
        'photo': {'small': mk_file(201, 8000)},
        'last_message': mk_photo_msg(10, -100100, 202, 203, sender_uid=42),
    },
})
snap = w.snapshot_chats('main')
assert len(snap['chats']) == 1
dl_ids = [q['file_id'] for q in fake.sent if q.get('@type') == 'downloadFile']
assert dl_ids == [201], f'sidebar snapshot downloaded non-avatar files: {dl_ids}'

fake.sent.clear()
w._process_td_object({
    '@type': 'updateNewMessage',
    'message': mk_photo_msg(11, -100100, 204, 205, sender_uid=42),
})
dl_ids = [q['file_id'] for q in fake.sent if q.get('@type') == 'downloadFile']
assert dl_ids == [], f'background inactive chat message downloaded files: {dl_ids}'

# 3. Active open chat downloads ONLY inline bubble preview (302 + sender avatar 299), NEVER full-res 303, GIF mp4 305, video_note mp4 307, or voice ogg 308!
w.active_chat_id = -100100
fake.sent.clear()
w._normalize_message(mk_photo_msg(12, -100100, 302, 303, sender_uid=42))
w._normalize_message({
    '@type': 'message', 'id': 13, 'chat_id': -100100, 'date': 1798300001,
    'sender_id': {'@type': 'messageSenderUser', 'user_id': 42},
    'content': {'@type': 'messageAnimation', 'animation': {'duration': 3, 'width': 320, 'height': 240, 'thumbnail': {'file': mk_file(304, 15000)}, 'animation': mk_file(305, 1500000)}},
})
w._normalize_message({
    '@type': 'message', 'id': 14, 'chat_id': -100100, 'date': 1798300002,
    'sender_id': {'@type': 'messageSenderUser', 'user_id': 42},
    'content': {'@type': 'messageVideoNote', 'video_note': {'duration': 5, 'length': 240, 'thumbnail': {'file': mk_file(306, 15000)}, 'video': mk_file(307, 1800000)}},
})
w._normalize_message({
    '@type': 'message', 'id': 15, 'chat_id': -100100, 'date': 1798300003,
    'sender_id': {'@type': 'messageSenderUser', 'user_id': 42},
    'content': {'@type': 'messageVoiceNote', 'voice_note': {'duration': 6, 'waveform': '', 'voice': mk_file(308, 90000)}},
})
dl_ids = sorted(q['file_id'] for q in fake.sent if q.get('@type') == 'downloadFile')
assert dl_ids == [299, 302, 304, 306], f'active chat downloaded full-res/audio/video unprompted: {dl_ids}'

# 3b. WebM video sticker downloads ONLY static thumb (310), NEVER full .webm video (311), and preserves set_id!
fake.sent.clear()
norm_stk = w._normalize_message({
    '@type': 'message', 'id': 16, 'chat_id': -100100, 'date': 1798300004,
    'sender_id': {'@type': 'messageSenderUser', 'user_id': 42},
    'content': {
        '@type': 'messageSticker',
        'sticker': {
            'set_id': '9988776655',
            'width': 512, 'height': 512, 'emoji': '🐱',
            'format': {'@type': 'stickerFormatWebm'},
            'thumbnail': {'file': mk_file(310, 12000)},
            'sticker': mk_file(311, 240000),
        },
    },
})
dl_stk = [q['file_id'] for q in fake.sent if q.get('@type') == 'downloadFile']
assert dl_stk == [310], f'webm sticker downloaded video unprompted: {dl_stk}'
assert norm_stk['content']['set_id'] == '9988776655' and norm_stk['content']['is_video'] is True
assert norm_stk['content']['video_file']['file_id'] == 311

# 4. Pinned chats sort strictly ahead of unpinned chats even with lower order!
w._process_td_object({
    '@type': 'updateNewChat',
    'chat': {
        'id': -100200,
        'title': 'Pinned Low Order Group',
        'type': {'@type': 'chatTypeSupergroup', 'supergroup_id': 200, 'is_channel': False},
        'positions': [{'list': {'@type': 'chatListMain'}, 'order': '100', 'is_pinned': True}],
    },
})
snap2 = w.snapshot_chats('main')
assert [c['id'] for c in snap2['chats']] == [-100200, -100100], f'pinned sort broken: {snap2}'
assert 'category_unreads' in snap2, 'missing category_unreads'
mu_c, at_c, au_c, cu_c = w._unread_counters()
assert isinstance(cu_c, dict) and 'groups' in cu_c, f'_unread_counters missing category_unreads: {cu_c}'

# 5. 5-bit TDLib voice waveform encoder round-trip
bins = [4, 12, 25, 31, 18, 9, 27, 15]
wf_b64 = tdw.encode_tdlib_waveform(bins)
decoded = tdw.decode_tdlib_waveform(wf_b64, target_bars=len(bins))
assert len(decoded) == len(bins) and max(decoded) <= 32
sys.stderr.write('ISOLATION_OK\\n')
"
                    script tmp-dir)))
              (should (zerop code))))
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest egaf-telegram-test-windows-store-python-stub-filter ()
  "Verify Windows 0-byte `WindowsApps/python3.exe' Store stubs are skipped in favor of real `python.exe'."
  (let ((tmp-dir (make-temp-file "egaf-tg-winpy-" t)))
    (unwind-protect
        (let* ((stub-dir (expand-file-name "Microsoft/WindowsApps" tmp-dir))
               (real-dir (expand-file-name "Python312" tmp-dir))
               (stub-py3 (expand-file-name "python3.exe" stub-dir))
               (real-py  (expand-file-name "python.exe" real-dir)))
          (make-directory stub-dir t)
          (make-directory real-dir t)
          (with-temp-file stub-py3)
          (with-temp-file real-py (insert "#!/bin/sh\nexit 0\n"))
          (set-file-modes stub-py3 #o755)
          (set-file-modes real-py #o755)
          (let ((found nil))
            (let ((system-type 'windows-nt)
                  (exec-suffixes '(".exe"))
                  (exec-path (list stub-dir real-dir))
                  (egaf-telegram-python-program "python3"))
              (should (egaf-telegram-api--windows-store-stub-p stub-py3))
              (should-not (egaf-telegram-api--windows-store-stub-p real-py))
              (setq found (egaf-telegram-api--python-executable)))
            (should (stringp found))
            (should (equal (file-truename found) (file-truename real-py))))
          (let ((load-file-name (expand-file-name "outer-init.el" tmp-dir)))
            (should (file-readable-p (egaf-telegram-api--worker-script)))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-telegram-test-zero-flash-ui-cache-prehydration ()
  "Verify existing TDLib session + `ui-cache.eld' pre-hydrates Frame 0 without QR flash."
  (let ((tmp-dir (make-temp-file "egaf-tg-uicache-" t)))
    (unwind-protect
        (let* ((egaf-telegram-state-dir tmp-dir)
               (db-dir (expand-file-name "tdlib/db" tmp-dir))
               (cache-file (expand-file-name "ui-cache.eld" tmp-dir)))
          (make-directory db-dir t)
          (with-temp-file (expand-file-name "td.binlog" db-dir)
            (insert "tdlib"))
          (with-temp-file cache-file
            (prin1
             (list :version 1
                   :me '(:id 42 :name "Alex")
                   :folders '((:id 1 :title "Emacs" :unread_count 1))
                   :main-unread 1
                   :archived-total 2
                   :archived-unread 0
                   :chats '((:id 777001 :title "Emacs GFX" :kind "supergroup"
                                 :can_send t :is_pinned t :unread_count 1))
                   :active-chat-id 777001
                   :active-chat '(:id 777001 :title "Emacs GFX" :kind "supergroup"
                                      :can_send t :is_pinned t :unread_count 1)
                   :active-topic-id 0
                   :messages '((:id 101 :chat_id 777001 :sender_name "Alice"
                                    :preview "Instant Frame 0!"
                                    :content (:kind "text" :text "Instant Frame 0!"))))
             (current-buffer)))
          ;; Simulate interactive GUI session detection (`noninteractive' = nil, non-mock backend)
          (cl-letf (((symbol-function 'egaf-telegram-api-has-local-session-p)
                     (lambda ()
                       (file-exists-p (expand-file-name "td.binlog" db-dir))))
                    ((symbol-function 'egaf-telegram-api-load-ui-cache)
                     (lambda ()
                       (with-temp-buffer
                         (insert-file-contents cache-file)
                         (read (current-buffer))))))
            (let* ((noninteractive nil)
                   (egfx-default-backend 'wgpu)
                   (st (egaf-telegram--initial-state)))
              (should (eq (plist-get st :auth-state) 'ready))
              (should (null (plist-get st :loading)))
              (should (eql (plist-get st :active-chat-id) 777001))
              (should (= (length (plist-get st :chats)) 1))
              (should (= (length (plist-get st :messages)) 1)))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-telegram-test-modules-a-through-e-workflows ()
  "Verify Modules A-E: voice, completion, attach, jumps, AI/code & admin."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-click
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click)
                           cap-resize (plist-get args :on-resize)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-telegram))
               (app (egaf-buffer-app buf))
               (cl (egaf-get app :client)))
          (unwind-protect
              (cl-flet ((click-id (id)
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                              (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                              (funcall cap-click (list :type 'click        :button 'left :x cx :y cy)))))
                        (resize-to (w h)
                          (egfx-configure (egaf-canvas-of app) :width w :height h)
                          (when (functionp cap-resize)
                            (funcall cap-resize (egaf-canvas-of app) w h))))
                ;; Module A.1: Live Voice Note Recording (`🎤' -> `Send Voice')
                (should (equal (egaf-get app :draft) ""))
                (let ((cnt-before (length (egaf-get app :messages))))
                  (click-id 'tg-btn-send)
                  (should (eq (egaf-get app :recording-voice) t))
                  (should (egaf-layout-rect app 'tg-voice-rec-bar))
                  (should (null (egaf-layout-audit app)))
                  (click-id 'tg-btn-rec-send)
                  (should (null (egaf-get app :recording-voice)))
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before)))
                  (should (equal (plist-get (plist-get (car (last (egaf-get app :messages))) :content) :kind)
                                 "voice")))

                ;; Module A.2: `@mention' and `/command' Composer Autocomplete
                (egaf-focus app 'tg-composer-input)
                (egaf-editable-type app 'tg-composer-input "Hey @")
                (should (eq (egaf-get app :completion-open) 'mentions))
                (should (egaf-layout-rect app 'tg-completion-bar))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-comp-item-0)
                (should (null (egaf-get app :completion-open)))
                (should (string-match-p "^Hey @" (egaf-get app :draft)))
                (egaf-set app :draft "")

                (click-id 'tg-btn-slash)
                (should (eq (egaf-get app :completion-open) 'commands))
                (should (egaf-layout-rect app 'tg-comp-item-0))
                (egaf-dispatch-key app "RET")
                (should (null (egaf-get app :completion-open)))
                (should (string-prefix-p "/" (egaf-get app :draft)))
                (egaf-set app :draft "")

                ;; Module A.3: Attachment Preview Modal (Spoiler + Send)
                (let ((tmp-img (make-temp-file "egaf-tg-att-" nil ".png"))
                      (cnt-before (length (egaf-get app :messages))))
                  (unwind-protect
                      (progn
                        (with-temp-file tmp-img (insert "PNG"))
                        (egaf-telegram-api-open-attach-preview app tmp-img t)
                        (should (eq (egaf-get app :attach-modal-open) t))
                        (should (egaf-layout-rect app 'tg-attach-modal))
                        (should (null (egaf-layout-audit app)))
                        (click-id 'tg-attach-spoiler)
                        (should (eq (egaf-get app :attach-spoiler) t))
                        (egaf-set app :attach-caption "Architecture preview")
                        (click-id 'tg-btn-attach-send)
                        (should (null (egaf-get app :attach-modal-open)))
                        (should (= (length (egaf-get app :messages)) (1+ cnt-before)))
                        (let ((last-cnt (plist-get (car (last (egaf-get app :messages))) :content)))
                          (should (plist-get last-cnt :has_spoiler))))
                    (ignore-errors (delete-file tmp-img))))

                ;; Module A.4: Scheduled Messages Queue (`Send Now')
                (egaf-telegram-api-send-or-commit
                 cl app "Scheduled milestone note" nil (+ (round (float-time)) 3600))
                (egaf-app-call app :scheduled-messages)
                (should (eq (egaf-get app :scheduled-queue-open) t))
                (should (egaf-layout-rect app 'tg-scheduled-queue-modal))
                (should (> (length (egaf-get app :scheduled-messages)) 0))
                (should (null (egaf-layout-audit app)))
                (let* ((smid (plist-get (car (egaf-get app :scheduled-messages)) :id))
                       (cnt-before (length (egaf-get app :messages))))
                  (click-id (intern (format "tg-btn-sched-now-%s" smid)))
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before))))
                (egaf-dismiss-or-escape app)
                (should (null (egaf-get app :scheduled-queue-open)))

                ;; Module B: Unloaded History Penetration, `↓' Return, Pinned List, Jump Date & `@' FAB
                (egaf-telegram-api-jump-to-message cl app 777001 42)
                (should (eq (egaf-get app :viewing-history-slice) t))
                (should (cl-find 42 (egaf-get app :messages) :key (lambda (m) (plist-get m :id))))
                (should (egaf-layout-rect app 'tg-btn-scroll-bottom))
                (click-id 'tg-btn-scroll-bottom)
                (should (null (egaf-get app :viewing-history-slice)))

                (egaf-app-call app :pinned-messages)
                (should (eq (egaf-get app :pinned-list-open) t))
                (should (egaf-layout-rect app 'tg-pinned-list-modal))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-pin-item-102)
                (should (null (egaf-get app :pinned-list-open)))
                (should (eql (egaf-get app :selected-msg-id) 102))

                (egaf-app-call app :jump-to-date)
                (should (eq (egaf-get app :jump-date-open) t))
                (should (egaf-layout-rect app 'tg-jump-date-modal))
                (should (null (egaf-layout-audit app)))
                (egaf-set app :jump-date-str "2026-12-28")
                (click-id 'tg-btn-confirm-jump-date)
                (should (null (egaf-get app :jump-date-open)))
                (click-id 'tg-btn-scroll-bottom)

                ;; `@' Unread Mention FAB on chat 777001
                (should (egaf-layout-rect app 'tg-btn-next-mention))
                (click-id 'tg-btn-next-mention)
                (should (= (or (plist-get (cl-find 777001 (egaf-get app :chats)
                                                   :key (lambda (c) (plist-get c :id)))
                                          :unread_mentions)
                               0)
                           0))
                (click-id 'tg-btn-scroll-bottom)

                ;; Module C: Inline Translation (`T'), Voice-to-Text (`→A'), Code Block Card, Full Reactions & Emacs Send
                (egaf-set app :selected-msg-id 102)
                (egaf-app-call app :translate-message)
                (egaf-scroll-into-view app 'tg-msg-scroll 'tg-msg-102 24.0 nil)
                (should (assq 102 (egaf-get app :translations)))
                (should (egaf-layout-rect app 'tg-trans-102))
                (should (null (egaf-layout-audit app)))
                (egaf-app-call app :translate-message)
                (should (null (assq 102 (egaf-get app :translations))))

                (egaf-scroll-into-view app 'tg-msg-scroll 'tg-msg-105 24.0 nil)
                (click-id 'tg-voice-stt-105)
                (should (stringp (cdr (assq 105 (egaf-get app :transcriptions)))))
                (should (egaf-layout-rect app 'tg-voice-tx-105))
                (should (null (egaf-layout-audit app)))

                ;; Fenced Code Block (`pre') Card: Copy & Open in Emacs Buffer
                (let ((code-txt "(defun hello-egaf ()\n  (+ 40 2))"))
                  (egaf-set
                   app :messages
                   (append (egaf-get app :messages)
                           (list (list :id 950 :chat_id 777001 :sender_id 2002 :sender_name "Marco"
                                       :is_outgoing nil :date 1798300900 :delivery "incoming"
                                       :preview code-txt
                                       :content (list :kind "text" :text code-txt
                                                      :entities (list (list :start 0 :end (length code-txt)
                                                                            :kind "pre" :extra "elisp")))))))
                  (egaf-scroll-into-view app 'tg-msg-scroll 'tg-msg-950 24.0 nil)
                  (should (egaf-layout-rect app 'tg-code-950-0))
                  (should (null (egaf-layout-audit app)))
                  (click-id 'tg-code-copy-950-0)
                  (should (string-match-p "hello-egaf" (or (car kill-ring) "")))
                  (save-window-excursion
                    (click-id 'tg-code-buf-950-0)
                    (let ((cbuf (get-buffer "*Telegram Code: elisp*")))
                      (should (buffer-live-p cbuf))
                      (with-current-buffer cbuf
                        (should (eq major-mode 'emacs-lisp-mode))
                        (should (string-match-p "hello-egaf" (buffer-string))))
                      (kill-buffer cbuf))))

                ;; Full 36-Emoji Reaction Picker & Who Reacted Modal
                (let ((m102 (cl-find 102 (egaf-get app :messages) :key (lambda (m) (plist-get m :id)))))
                  (egaf-set app :reaction-picker-msg m102)
                  (should (egaf-layout-rect app 'tg-reaction-picker-modal))
                  (should (null (egaf-layout-audit app)))
                  (click-id 'tg-rx-pick-5)
                  (should (null (egaf-get app :reaction-picker-msg)))
                  (egaf-telegram-api-open-who-reacted cl app m102)
                  (should (egaf-layout-rect app 'tg-reaction-who-modal))
                  (should (> (length (egaf-get app :reaction-who-items)) 0))
                  (should (null (egaf-layout-audit app)))
                  (egaf-dismiss-or-escape app))

                ;; Cross-buffer `egaf-telegram-send-region'
                (let ((cnt-before (length (egaf-get app :messages))))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (_prompt cands &rest _) (caar cands))))
                    (with-temp-buffer
                      (emacs-lisp-mode)
                      (insert "(message \"sent from region\")")
                      (egaf-telegram-send-region (point-min) (point-max))))
                  (should (= (length (egaf-get app :messages)) (1+ cnt-before))))

                ;; Module D: Built-in Category Rail when 0 Custom Folders + Folder CRUD + Admin Controls
                (dolist (fid (mapcar (lambda (f) (plist-get f :id)) (egaf-get app :folders)))
                  (egaf-telegram-api-delete-folder cl app fid))
                (should (null (egaf-get app :folders)))
                ;; Rail stays visible with built-in Personal / Groups / Channels / Bots categories!
                (should (egaf-layout-rect app 'tg-folder-rail))
                (should (egaf-layout-rect app 'tg-folder-personal))
                (should (egaf-layout-rect app 'tg-folder-groups))
                (should (egaf-layout-rect app 'tg-folder-channels))
                (should (egaf-layout-rect app 'tg-folder-bots))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-folder-groups)
                (should (equal (egaf-get app :active-folder) "groups"))
                (click-id 'tg-folder-main)
                ;; Create custom TDLib Folder via `+ Folder' button on rail
                (click-id 'tg-btn-new-folder)
                (should (egaf-layout-rect app 'tg-folder-modal))
                (should (null (egaf-layout-audit app)))
                (egaf-set app :folder-edit-title "Systems")
                (click-id 'tg-btn-save-folder)
                (should (null (egaf-get app :folder-modal-open)))
                (should (= (length (egaf-get app :folders)) 1))

                ;; Create Forum Group with Contact Multi-Select + Add Forum Topic + Edit Info + Block User
                (egaf-telegram-ui--prepare-create-chat app cl 'group)
                (should (egaf-layout-rect app 'tg-create-chat-modal))
                (should (null (egaf-layout-audit app)))
                (egaf-set app :create-chat-title "EGAF Core Lab")
                (click-id 'tg-create-forum)
                (when (egaf-layout-rect app 'tg-create-mem-777002)
                  (click-id 'tg-create-mem-777002))
                (click-id 'tg-btn-confirm-create)
                (should (null (egaf-get app :create-chat-kind)))
                (should (equal (plist-get (egaf-get app :active-chat) :title) "EGAF Core Lab"))

                (click-id 'tg-chat-777001)
                (should (egaf-layout-rect app 'tg-btn-new-topic))
                (click-id 'tg-btn-new-topic)
                (should (egaf-layout-rect app 'tg-topic-modal))
                (egaf-set app :topic-new-name "Metal Shaders")
                (click-id 'tg-btn-confirm-topic)
                (should (null (egaf-get app :topic-modal-open)))
                (should (cl-find "Metal Shaders" (egaf-get app :topics)
                                 :key (lambda (tp) (plist-get tp :name)) :test #'equal))

                (click-id 'tg-btn-info)
                (should (egaf-layout-rect app 'tg-info-btn-edit-chat))
                (click-id 'tg-info-btn-edit-chat)
                (should (egaf-layout-rect app 'tg-edit-chat-modal))
                (egaf-set app :edit-chat-title "Emacs GFX & EGAF HQ")
                (click-id 'tg-btn-save-chat-info)
                (should (equal (plist-get (egaf-get app :active-chat) :title) "Emacs GFX & EGAF HQ"))

                (click-id 'tg-chat-777002)
                (should (egaf-layout-rect app 'tg-info-btn-block))
                (click-id 'tg-info-btn-block)
                (should (plist-get (egaf-get app :chat-profile) :is_blocked))
                (click-id 'tg-btn-info)

                ;; Module E: Custom Proxy `Apply & Ping', Storage Cleanup & Active Devices Manager
                (egaf-app-call app :toggle-settings)
                (should (egaf-layout-rect app 'tg-settings-modal))
                (egaf-set app :proxy-mode "socks5")
                (egaf-scroll-into-view app 'tg-settings-scroll 'tg-btn-apply-proxy 24.0 nil)
                (click-id 'tg-btn-apply-proxy)
                (should (string-match-p "ms" (egaf-get app :proxy-latency)))
                (egaf-scroll-into-view app 'tg-settings-scroll 'tg-btn-open-sessions 24.0 nil)
                (click-id 'tg-btn-storage-refresh)
                (let ((sz-before (plist-get (egaf-get app :storage-stats) :files_size)))
                  (should (and (integerp sz-before) (> sz-before 0)))
                  (click-id 'tg-btn-clear-cache)
                  (should (< (plist-get (egaf-get app :storage-stats) :files_size) sz-before)))
                (click-id 'tg-btn-open-sessions)
                (should (egaf-layout-rect app 'tg-sessions-modal))
                (should (>= (length (egaf-get app :active-sessions)) 2))
                (should (null (egaf-layout-audit app)))
                (let ((before-sess (length (egaf-get app :active-sessions))))
                  (click-id 'tg-btn-kill-session-2)
                  (should (= (length (egaf-get app :active-sessions)) (1- before-sess))))
                (egaf-dismiss-or-escape app)

                ;; Responsive 500px mobile check after all A-E state transitions
                (resize-to 500 760)
                (should (null (egaf-layout-audit app))))
            (when (buffer-live-p buf)
              (egaf-unmount app)
              (kill-buffer buf))))))))

(ert-deftest egaf-telegram-test-bugfixes-dnd-albums-sticker-packs-and-export ()
  "Verify 7 bug fixes, DnD multi-file album send, sticker pack modal, and export."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-resize nil))
    ;; Bug 1 check: `< 1060px` window must NEVER auto-open persisted `info_open: true`
    (cl-letf (((symbol-function 'egaf-telegram-api-load-settings)
               (lambda () '(:info_open t :theme "emacs" :font_preset "wenkai")))
              ((symbol-function 'window-pixel-width)
               (lambda (&optional _w) 806)))
      (let ((noninteractive nil))
        (should (null (plist-get (egaf-telegram--initial-state) :info-open)))))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-click
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click)
                           cap-resize (plist-get args :on-resize)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-telegram))
               (app (egaf-buffer-app buf))
               (cl (egaf-get app :client)))
          (unwind-protect
              (cl-flet ((click-id (id)
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                              (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                              (funcall cap-click (list :type 'click        :button 'left :x cx :y cy))))))
                ;; Bug 2 & Bug 6: Non-admin public supergroup hides Edit/+Add Member,
                ;; copies public t.me/username link, linkifies bio, and offers Jump on Links tab!
                (egaf-set app :info-open t)
                (egaf-set app :chat-profile
                          (list :chat (egaf-get app :active-chat)
                                :bio "Emacs China: https://emacs-china.org and @emacs_china_latest"
                                :phone ""
                                :invite_link ""
                                :can_manage :false
                                :can_invite :false
                                :members '((:id 777000 :name "Alex" :avatar "" :role "Creator"))))
                (let ((act-c (copy-sequence (egaf-get app :active-chat))))
                  (plist-put act-c :username "emacs_china")
                  (egaf-set app :active-chat act-c))
                (should (egaf-layout-rect app 'tg-info-dock))
                (should (null (egaf-layout-rect app 'tg-info-btn-edit-chat)))
                (should (null (egaf-layout-rect app 'tg-info-btn-invite)))
                (should (egaf-layout-rect app 'tg-info-btn-invlink))
                (click-id 'tg-info-btn-invlink)
                (should (equal (car kill-ring) "https://t.me/emacs_china"))
                (should (null (egaf-layout-audit app)))
                ;; Shared Links tab `Jump` button
                (egaf-set app :info-tab 'links)
                (egaf-set app :shared-items
                          (list (list :id 102 :chat_id 777001 :date 1798300100
                                      :preview "https://github.com/emacs-gfx/emacs-gfx"
                                      :content '(:kind "text" :text "https://github.com/emacs-gfx/emacs-gfx"))))
                (should (egaf-layout-rect app 'tg-info-jump-102))
                (click-id 'tg-info-jump-102)
                (should (eql (egaf-get app :selected-msg-id) 102))
                (egaf-set app :info-open nil)

                ;; Bug 4: `chats_patched` event updates `:category-unreads`
                (egaf-telegram-api--on-worker-event
                 cl
                 (list :event "chats_patched"
                       :data (list :chats (list (car (egaf-get app :chats)))
                                   :main_unread 9
                                   :archived_total 1
                                   :archived_unread 0
                                   :category_unreads '(:unread 3 :personal 2 :groups 7 :channels 0 :bots 0))))
                (should (equal (plist-get (egaf-get app :category-unreads) :groups) 7))

                ;; Bug 5: Disconnected `:connection-state` shows status banner + `Proxy…` button
                (egaf-telegram-api--on-worker-event
                 cl '(:event "connection" :data (:state "connecting_to_proxy")))
                (should (eq (egaf-get app :connection-state) 'connecting_to_proxy))
                (should (egaf-layout-rect app 'tg-conn-banner))
                (should (null (egaf-layout-audit app)))
                (click-id 'tg-btn-conn-proxy)
                (should (egaf-layout-rect app 'tg-settings-modal))
                (egaf-dismiss-or-escape app)
                (egaf-telegram-api--on-worker-event
                 cl '(:event "connection" :data (:state "ready")))
                (should (null (egaf-layout-rect app 'tg-conn-banner)))

                ;; Bug 7: Background `new_message` & `messages_deleted` keep `chat-cache` fresh
                (click-id 'tg-chat-777002)
                (should (gethash (cons 777002 0) (egaf-telegram-client-chat-cache cl)))
                (click-id 'tg-chat-777001)
                (egaf-telegram-api--on-worker-event
                 cl
                 (list :event "new_message"
                       :data (list :message
                                   '(:id 9901 :chat_id 777002 :topic_id 0
                                         :sender_id 777002 :sender_name "Alice Chen"
                                         :is_outgoing nil :date 1798301200 :delivery "incoming"
                                         :preview "Background live message"
                                         :content (:kind "text" :text "Background live message")))))
                (should (cl-find 9901
                                 (plist-get (gethash (cons 777002 0)
                                                     (egaf-telegram-client-chat-cache cl))
                                            :messages)
                                 :key (lambda (m) (plist-get m :id))))
                (egaf-telegram-api--on-worker-event
                 cl '(:event "messages_deleted" :data (:chat_id 777002 :message_ids (9901))))
                (should-not (cl-find 9901
                                     (plist-get (gethash (cons 777002 0)
                                                         (egaf-telegram-client-chat-cache cl))
                                                :messages)
                                     :key (lambda (m) (plist-get m :id))))

                ;; Feature 1: OS Drag-and-Drop (`dnd-protocol-alist') + Multi-File Album Send
                (let ((f1 (make-temp-file "egaf-dnd-1-" nil ".png"))
                      (f2 (make-temp-file "egaf-dnd-2-" nil ".jpg"))
                      (f3 (make-temp-file "egaf-dnd-3-" nil ".png"))
                      (cnt-before (length (egaf-get app :messages))))
                  (unwind-protect
                      (progn
                        (dolist (fp (list f1 f2 f3))
                          (with-temp-file fp (insert "IMG")))
                        (should (assoc "^file:" (buffer-local-value 'dnd-protocol-alist buf)))
                        (should (equal (egaf-telegram--dnd-uri-to-file
                                        "file:///C:/Users/Demo/Pictures/photo%201.png")
                                       "C:/Users/Demo/Pictures/photo 1.png"))
                        (should (equal (egaf-telegram--dnd-uri-to-file
                                        "file://localhost/D:/Albums/clip.jpg")
                                       "D:/Albums/clip.jpg"))
                        (egaf-telegram--handle-dnd-uri app (concat "file://" f1) 'private)
                        (egaf-telegram--handle-dnd-uri app (concat "file://" f2) 'private)
                        (egaf-telegram--handle-dnd-uri app (concat "file://" f3) 'private)
                        (should (eq (egaf-get app :attach-modal-open) t))
                        (should (= (length (egaf-get app :attach-paths)) 3))
                        (should (egaf-layout-rect app 'tg-attach-album-strip))
                        (should (null (egaf-layout-audit app)))
                        ;; Compact 408dp HiDPI laptop height must not clip attach modal
                        (funcall cap-resize (egaf-canvas-of app) 684 408)
                        (should (null (egaf-layout-audit app)))
                        (funcall cap-resize (egaf-canvas-of app) 1240 800)
                        ;; Remove middle item via `×` button -> 2 items remain in album
                        (click-id 'tg-attach-rm-1)
                        (should (= (length (egaf-get app :attach-paths)) 2))
                        (egaf-set app :attach-caption "Dropped Retina album")
                        (click-id 'tg-btn-attach-send)
                        (should (null (egaf-get app :attach-modal-open)))
                        (should (= (length (egaf-get app :messages)) (1+ cnt-before)))
                        (let* ((alb-m (car (last (egaf-get app :messages))))
                               (alb-c (plist-get alb-m :content)))
                          (should (equal (plist-get alb-c :kind) "album"))
                          (should (= (length (plist-get alb-c :items)) 2))))
                    (dolist (fp (list f1 f2 f3))
                      (ignore-errors (delete-file fp)))))

                ;; Feature 2: Sticker Bubble Click -> Sticker Pack Modal -> Toggle Pack & Send
                (egaf-telegram-api-send-sticker
                 cl app '(:file_id 901 :remote_id "stk1" :set_id "egaf_pack" :emoji "🚀"))
                (let* ((stk-msg (car (last (egaf-get app :messages))))
                       (stk-mid (plist-get stk-msg :id))
                       (stk-dom-id (intern (format "tg-sticker-%s" stk-mid))))
                  (egaf-scroll-into-view app 'tg-msg-scroll stk-dom-id 24.0 nil)
                  (click-id stk-dom-id)
                  (should (eq (egaf-get app :sticker-set-open) t))
                  (should (egaf-layout-rect app 'tg-sticker-set-modal))
                  (should (>= (length (plist-get (egaf-get app :sticker-set-data) :stickers)) 4))
                  (should (null (egaf-layout-audit app)))
                  ;; Compact 408dp HiDPI laptop height must not clip sticker pack modal
                  (funcall cap-resize (egaf-canvas-of app) 684 408)
                  (should (null (egaf-layout-audit app)))
                  (funcall cap-resize (egaf-canvas-of app) 1240 800)
                  (let ((was-inst (plist-get (egaf-get app :sticker-set-data) :is_installed)))
                    (click-id 'tg-btn-toggle-stickerset)
                    (should (not (eq (plist-get (egaf-get app :sticker-set-data) :is_installed)
                                     was-inst))))
                  (egaf-telegram-api-toggle-favorite-sticker
                   cl app (nth 1 (plist-get (egaf-get app :sticker-set-data) :stickers)))
                  (should (plist-get (nth 1 (plist-get (egaf-get app :sticker-set-data) :stickers))
                                     :is_favorite))
                  (let ((before-send (length (egaf-get app :messages))))
                    (click-id 'tg-stkset-item-2)
                    (should (null (egaf-get app :sticker-set-open)))
                    (should (= (length (egaf-get app :messages)) (1+ before-send)))))

                ;; Feature 3: Export Conversation & Selected Messages to `.org` and `.md`
                (let ((code-txt "(defun export-check ()\n  42)")
                      (tmp-org (make-temp-file "egaf-tg-exp-" nil ".org"))
                      (tmp-md  (make-temp-file "egaf-tg-exp-" nil ".md")))
                  (unwind-protect
                      (progn
                        (egaf-set
                         app :messages
                         (append (egaf-get app :messages)
                                 (list (list :id 9950 :chat_id 777001 :sender_id 2002
                                             :sender_name "Marco" :sender_rank "admin"
                                             :is_outgoing nil :date 1798301500 :delivery "incoming"
                                             :reply_to '(:author "Alex" :text "Prior message")
                                             :preview code-txt
                                             :content (list :kind "text" :text code-txt
                                                            :entities (list (list :start 0
                                                                                  :end (length code-txt)
                                                                                  :kind "pre"
                                                                                  :extra "elisp")))))))
                        (egaf-telegram-export-chat tmp-org 'org nil)
                        (with-temp-buffer
                          (insert-file-contents tmp-org)
                          (let ((s (buffer-string)))
                            (should (string-match-p "^#\\+TITLE: Telegram · " s))
                            (should (string-match-p "\\[\\[tg:chat:777001/msg:9950\\]\\[#9950\\]\\]" s))
                            (should (string-match-p "#\\+BEGIN_QUOTE" s))
                            (should (string-match-p "#\\+BEGIN_SRC elisp" s))))
                        ;; Export only marked messages to Markdown
                        (egaf-telegram-api-toggle-mark-message app 9950)
                        (should (egaf-layout-rect app 'tg-btn-batch-export))
                        (egaf-telegram-export-chat tmp-md 'md t)
                        (should (null (egaf-get app :marked-msg-ids)))
                        (with-temp-buffer
                          (insert-file-contents tmp-md)
                          (let ((s (buffer-string)))
                            (should (string-match-p "^# Telegram · " s))
                            (should (string-match-p "```elisp" s))
                            (should (string-match-p "(tg:chat:777001/msg:9950)" s)))))
                    (ignore-errors (delete-file tmp-org))
                    (ignore-errors (delete-file tmp-md)))))
            (when (buffer-live-p buf)
              (egaf-unmount app)
              (kill-buffer buf))))))))

(ert-deftest egaf-telegram-test-sub-ms-scroll-virtualization-anchor-and-hover ()
  "Verify sub-ms wheel scrolling, height-exact timeline virtualization & anchor."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-hover nil)
        (cap-wheel nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-wheel
                     (setq cap-hover (plist-get args :on-hover)
                           cap-wheel (plist-get args :on-wheel)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-telegram))
               (app (egaf-buffer-app buf))
               (cl (egaf-get app :client)))
          (unwind-protect
              (let* ((now 1798300800)
                     (huge-pv (make-string 4500 ?A))
                     (many-chats
                      (cl-loop for i from 1 to 80
                               collect (list :id (+ 880000 i)
                                             :title (format "Perf Group %02d" i)
                                             :kind "supergroup"
                                             :can_send t
                                             :is_pinned nil
                                             :order (number-to-string (- 9000 i))
                                             :unread_count (mod i 4)
                                             :last_preview (if (= (mod i 5) 0)
                                                               huge-pv
                                                             (format "Message summary #%d" i))
                                             :last_sender "Member"
                                             :last_date (- now (* i 60)))))
                     (many-msgs
                      (cl-loop for i from 1 to 140
                               collect (list :id (+ 5000 i)
                                             :chat_id 777001
                                             :sender_id (+ 2000 (mod i 5))
                                             :sender_name (format "Sender %d" (mod i 5))
                                             :is_outgoing (= (mod i 4) 0)
                                             :date (+ (- now 9000) (* i 45))
                                             :delivery "read"
                                             :preview (format "History message %d" i)
                                             :content (list :kind "text"
                                                            :text (format "History line %d with PragmataPro & 霞鹜文楷 layout verification."
                                                                          i))))))
                ;; 1. Sanitize 4,500-char chat previews on snapshot ingestion
                (egaf-telegram-api--apply-chats-snapshot
                 app (list :chats (append (egaf-get app :chats) many-chats)))
                (dolist (c (egaf-get app :chats))
                  (should (<= (length (or (plist-get c :last_preview) "")) 185)))

                ;; 2. Mount 140 messages, harvest exact heights, and verify 0.0px virtualized drift
                (egaf-batch
                  (egaf-set app :messages many-msgs)
                  (egaf-set app :has-older t)
                  (egaf-set app :msg-win-range nil))
                (egaf-telegram-ui--harvest-heights app)
                (let ((ch-full (plist-get (egaf-scroll-metrics app 'tg-msg-scroll) :content-h)))
                  (should (> ch-full 3000.0))
                  ;; Force re-slice to bottom window so top ~104 messages become height-exact spacers
                  (egaf-set app :msg-win-range '(104 . 140))
                  (let* ((ch-virt (plist-get (egaf-scroll-metrics app 'tg-msg-scroll) :content-h))
                         (tmeta (gethash buf egaf-telegram-ui--timeline-meta))
                         (sp-cnt (hash-table-count (plist-get tmeta :spacers))))
                    (should (>= sp-cnt 95))
                    (should (< (abs (- ch-virt ch-full)) 0.05))))

                ;; 3. Sub-millisecond wheel scrolling on timeline + sidebar chat list
                (egaf-scroll-to app 'tg-msg-scroll 1e9 nil)
                (let ((t0 (float-time)))
                  (dotimes (_ 24)
                    (funcall cap-wheel '(:type wheel :code 1 :x 700.0 :y 400.0 :dx 0.0 :dy 36.0)))
                  (let ((avg-ms (/ (* (- (float-time) t0) 1000.0) 24.0)))
                    (should (egaf-get app :scrolled-up))
                    (should (egaf-layout-rect app 'tg-btn-scroll-bottom))
                    (should (< avg-ms (if (getenv "CI") 20.0 2.5)))))

                (let ((t0 (float-time)))
                  (dotimes (_ 24)
                    (funcall cap-wheel '(:type wheel :code 1 :x 180.0 :y 400.0 :dx 0.0 :dy -42.0)))
                  (let ((avg-ms (/ (* (- (float-time) t0) 1000.0) 24.0)))
                    (should (< avg-ms (if (getenv "CI") 20.0 2.5)))))

                ;; 4. Atomic Scroll-Anchor Preservation on Upward History Prepend (0.0px jump!)
                (egaf-scroll-to app 'tg-msg-scroll 900.0 nil)
                (let* ((m-before (egaf-scroll-metrics app 'tg-msg-scroll))
                       (dist-before (- (plist-get m-before :content-h)
                                       (plist-get m-before :scroll-y))))
                  (cl-letf (((symbol-function 'egaf-telegram-api-call)
                             (lambda (_cl op _params cb)
                               (if (equal op "load_older_messages")
                                   (funcall
                                    cb t
                                    (list :has_older t
                                          :messages
                                          (cl-loop for k from 1 to 20
                                                   collect (list :id (+ 1000 k)
                                                                 :chat_id 777001
                                                                 :sender_id 2002
                                                                 :sender_name "Older"
                                                                 :is_outgoing nil
                                                                 :date (- now 20000 (* (- 20 k) 30))
                                                                 :delivery "incoming"
                                                                 :preview "Older msg"
                                                                 :content '(:kind "text" :text "Older history line"))))
                                    nil)
                                 (funcall cb t '(:ok t) nil)))))
                    (egaf-telegram-api-load-older cl app t))
                  (let* ((m-after (egaf-scroll-metrics app 'tg-msg-scroll))
                         (dist-after (- (plist-get m-after :content-h)
                                        (plist-get m-after :scroll-y))))
                    (should (= (length (egaf-get app :messages)) 160))
                    (should (< (abs (- dist-after dist-before)) 0.05)))
                  ;; Reaching top boundary (`has_older` t -> nil, 0 added) must also keep 0.0px drift
                  (let* ((m-top0 (egaf-scroll-metrics app 'tg-msg-scroll))
                         (d-top0 (- (plist-get m-top0 :content-h)
                                    (plist-get m-top0 :scroll-y))))
                    (cl-letf (((symbol-function 'egaf-telegram-api-call)
                               (lambda (_cl op _params cb)
                                 (if (equal op "load_older_messages")
                                     (funcall cb t '(:has_older :false :messages nil) nil)
                                   (funcall cb t '(:ok t) nil)))))
                      (egaf-telegram-api-load-older cl app t))
                    (let* ((m-top1 (egaf-scroll-metrics app 'tg-msg-scroll))
                           (d-top1 (- (plist-get m-top1 :content-h)
                                      (plist-get m-top1 :scroll-y))))
                      (should (null (egaf-get app :has-older)))
                      (should (< (abs (- d-top1 d-top0)) 0.05)))))

                ;; 5. O(1) Hover Fast-Path across Chat Rows
                (when (functionp cap-hover)
                  (let ((r1 (egaf-layout-rect app 'tg-chat-777002))
                        (r2 (egaf-layout-rect app 'tg-chat-777004)))
                    (when (and r1 r2)
                      (funcall cap-hover (list :type 'hover
                                               :x (+ (nth 0 r1) 20.0)
                                               :y (+ (nth 1 r1) 20.0)))
                      (funcall cap-hover (list :type 'hover
                                               :x (+ (nth 0 r2) 20.0)
                                               :y (+ (nth 1 r2) 20.0)))
                      (should (null (egaf-layout-audit app)))))))
            (when (buffer-live-p buf)
              (egaf-unmount app)
              (kill-buffer buf))))))))

(ert-deftest egaf-telegram-test-theme-cache-integrity-geometry-and-shared-lifecycle ()
  "Verify theme-switch bubble cache integrity, media geometry, albums, and shared client."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-resize
                     (setq cap-resize (plist-get args :on-resize)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-telegram))
               (app (egaf-buffer-app buf))
               (cl (egaf-get app :client)))
          (unwind-protect
              (progn
                ;; 1. Theme switch `tg-night` -> `tg-day` must NEVER poison bubble cache with dark VNodes!
                (egaf-telegram-ui-apply-style app 'tg-night 'modern-kai)
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (let* ((st-night (egaf-style app))
                       (sample-msg (car (egaf-get app :messages)))
                       (vn-night (egaf-telegram-ui--render-message-cached
                                  app st-night sample-msg "supergroup" nil 720.0
                                  t t nil nil nil nil nil nil 0.0 1.0 'tg-night 'wenkai)))
                  (should (equal (egaf-style-get st-night :surface-2) "#2C3038"))
                  (egaf-telegram-ui-apply-style app 'tg-day 'wenkai)
                  (let* ((st-day (egaf-style app))
                         (vn-day (egaf-telegram-ui--render-message-cached
                                  app st-day sample-msg "supergroup" nil 720.0
                                  t t nil nil nil nil nil nil 0.0 1.0 'tg-day 'wenkai)))
                    (should (equal (egaf-style-get st-day :surface-2) "#EEF1F6"))
                    (should-not (eq vn-night vn-day))))

              ;; 2. Settings modal embeds unified `egaf-ui-appearance-settings-section` + custom pair `F` cycle
              (egaf-set app :settings-modal-open t)
              (should (egaf-layout-rect app 'tg-appearance-section))
              (egaf-telegram-ui-apply-style
               app nil (egaf-typography-pair "PragmataPro" "LXGW WenKai"))
              (egaf-telegram-ui-cycle-font app)
              (should (symbolp (egaf-get app :font-preset)))
              (egaf-set app :settings-modal-open nil)

              ;; 3. Media bubble tight width (`380 + 4 = 384px`, no 56px dead slab) & centered play overlay
              (let ((vid-msg (cl-find-if
                              (lambda (m)
                                (equal (plist-get (plist-get m :content) :kind) "video"))
                              (egaf-get app :messages))))
                (when vid-msg
                  (let* ((vid-id (plist-get vid-msg :id))
                         (mrect (egaf-layout-rect app (intern (format "tg-media-%s" vid-id))))
                         (row-rect (egaf-layout-rect app (intern (format "tg-msg-%s" vid-id)))))
                    (should mrect)
                    (should row-rect)
                    (should (<= (abs (- (nth 2 mrect) 380.0)) 1.0))))
                ;; Round `video_note` in fullscreen viewer preserves 1:1 aspect ratio
                (let ((vnote-msg (list :id 99801 :chat_id 777001 :sender_id 2002
                                       :sender_name "Elena" :date 1798301600
                                       :is_outgoing nil :delivery "incoming"
                                       :content '(:kind "video_note" :width 360 :height 360
                                                  :duration 12 :text ""))))
                  (egaf-telegram-api-open-media-viewer cl app vnote-msg 0)
                  (should (egaf-get app :media-open))
                  (should (null (egaf-layout-audit app)))
                  (egaf-telegram-api-close-media-viewer app)))

              ;; 4. Co-mounted `egaf-telegram-sidebar` shares singleton client & mirrors state
              (let* ((sb-buf (egaf-telegram-sidebar))
                     (sb-app (egaf-buffer-app sb-buf)))
                (unwind-protect
                    (progn
                      (should (eq cl (egaf-get sb-app :client)))
                      (egaf-telegram-api-select-chat cl app 777002)
                      (should (eql (egaf-get sb-app :active-chat-id) 777002)))
                  (when (buffer-live-p sb-buf)
                    (egaf-unmount sb-app)
                    (kill-buffer sb-buf)))
                ;; Closing sidebar must NOT kill main app's client
                (should (egaf-live-p app))
                (should (egaf-telegram-client-bootstrapped-worker cl)))

              ;; 5. Live `album_coalesced`, `send_*` vs `message_replaced` race, and full album delete
              (egaf-telegram-api-select-chat cl app 777001)
              (let ((alb-m1 '(:id 88001 :chat_id 777001 :album_id "alb-live-1"
                              :sender_id 2002 :sender_name "Elena" :date 1798302000
                              :is_outgoing t :delivery "sent" :preview "Photo"
                              :content (:kind "photo" :width 800 :height 600 :text "Live album")))
                    (alb-grouped '(:id 88001 :chat_id 777001 :album_id "alb-live-1"
                                   :sender_id 2002 :sender_name "Elena" :date 1798302000
                                   :is_outgoing t :delivery "sent" :preview "Album"
                                   :content (:kind "album" :text "Live album"
                                             :items ((:message_id 88001 :kind "photo" :width 800 :height 600)
                                                     (:message_id 88002 :kind "photo" :width 800 :height 600))))))
                (egaf-telegram-api--on-worker-event
                 cl (list :event "new_message" :data (list :message alb-m1)))
                (egaf-telegram-api--on-worker-event
                 cl (list :event "album_coalesced"
                          :data (list :chat_id 777001 :member_ids '(88001 88002)
                                      :message alb-grouped)))
                (let ((hits (cl-remove-if-not
                             (lambda (m) (memql (plist-get m :id) '(88001 88002)))
                             (egaf-get app :messages))))
                  (should (= (length hits) 1))
                  (should (equal (plist-get (plist-get (car hits) :content) :kind) "album"))
                  ;; Deleting grouped album sends ALL item message_ids!
                  (let ((deleted-ids nil))
                    (cl-letf (((symbol-function 'egaf-telegram-api-call)
                               (lambda (_c op params cb)
                                 (when (equal op "delete_messages")
                                   (setq deleted-ids (append (plist-get params :message_ids) nil)))
                                 (when cb (funcall cb t '(:ok t) nil)))))
                      (egaf-telegram-api-delete-message cl app (car hits)))
                    (should (equal deleted-ids '(88001 88002))))))

              ;; Fast `message_replaced` arriving before `append-sent-msg` never leaves duplicate temp ID
              (egaf-telegram-api--on-worker-event
               cl (list :event "message_replaced"
                        :data '(:chat_id 777001 :old_id 70001
                                :message (:id 90001 :chat_id 777001 :date 1798302100
                                          :is_outgoing t :delivery "sent" :preview "Fast"
                                          :content (:kind "text" :text "Fast")))))
              (egaf-telegram-api--append-sent-msg
               cl app '(:id 70001 :chat_id 777001 :date 1798302100
                        :is_outgoing t :delivery "pending" :preview "Fast"
                        :content (:kind "text" :text "Fast")))
              (should-not (cl-find 70001 (egaf-get app :messages)
                                   :key (lambda (m) (plist-get m :id)) :test #'eql))
              (should (cl-find 90001 (egaf-get app :messages)
                               :key (lambda (m) (plist-get m :id)) :test #'eql))

              ;; `:viewing-history-slice` is protected against live `new_message` tail appends
              (egaf-set app :viewing-history-slice t)
              (let ((slice-len (length (egaf-get app :messages))))
                (egaf-telegram-api--on-worker-event
                 cl (list :event "new_message"
                          :data '(:message (:id 90099 :chat_id 777001 :date 1798302500
                                            :is_outgoing nil :delivery "incoming"
                                            :preview "Tail" :content (:kind "text" :text "Tail")))))
                (should (= (length (egaf-get app :messages)) slice-len)))
              (egaf-set app :viewing-history-slice nil)

              ;; 6. Voice note EOF replay reset + decoupling from `:media-video-muted` + global mute hook
              (egaf-set app :media-video-muted t)
              (let ((vmsg '(:id 90105 :chat_id 777001 :date 1798302600
                            :is_outgoing nil :delivery "incoming"
                            :content (:kind "voice" :duration 12 :text ""))))
                (egaf-telegram-api-toggle-voice cl app vmsg)
                (should (egaf-get app :voice-playing))
                ;; Simulate reaching EOF (`pos >= dur - 0.35`), pause, then replay -> resets to 0.0!
                (egaf-batch
                  (egaf-set app :voice-playing nil)
                  (egaf-set app :voice-pos 11.9))
                (egaf-telegram-api-toggle-voice cl app vmsg)
                (should (egaf-get app :voice-playing))
                (should (< (egaf-get app :voice-pos) 0.1))
                (egaf-telegram-api--on-global-mute t)
                (should-not (egaf-get app :voice-playing)))

              ;; 7. 3-width responsive `egaf-layout-audit` gate (`500px`, `860px`, `1240px`)
              (dolist (vw '(500 860 1240))
                (egfx-configure (egaf-canvas-of app) :width vw :height 780)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) vw 780))
                (should (null (egaf-layout-audit app)))))
          (when (buffer-live-p buf)
            (egaf-telegram-quit))))))))

(provide 'egaf-telegram-tests)
;;; egaf-telegram-tests.el ends here
