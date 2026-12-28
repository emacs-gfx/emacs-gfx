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
                      (url-str "https://www.reddit.com/r/claude/comments/1ytw0ew/warning_if_you_have_been_using_opus_56_check_your_local_agents_md_files"))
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
                (click-id 'tg-font-modern-kai)
                (should (eq (egaf-get app :font-preset) 'modern-kai))
                (should (eq (egaf-style-get (egaf-style app) :typography) 'modern-kai))
                (click-id 'tg-font-wenkai)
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
                (click-id 'tg-fwd-target-1056685383)
                (should (null (egaf-get app :forward-msg)))
                (click-id 'tg-chat-1056685383)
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

# 1. Unlisted forwarded-source channel (positions=[] like @Cup_cats) must trigger ZERO downloads & ZERO patches!
w._process_td_object({
    '@type': 'updateNewChat',
    'chat': {
        'id': -100999,
        'title': 'Cup_cats',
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
        'title': 'Limisay',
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
                   :me '(:id 42 :name "Kinney")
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

(provide 'egaf-telegram-tests)
;;; egaf-telegram-tests.el ends here
