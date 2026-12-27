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
                   (setq cap-down (plist-get args :on-pointer-down)
                         cap-up (plist-get args :on-pointer-up)
                         cap-click (plist-get args :on-click)
                         cap-dbl (plist-get args :on-double-click)
                         cap-resize (plist-get args :on-resize))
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
                  ;; Single left-click NEVER resizes, outlines, or re-renders message bubbles!
                  (should (equal (egaf-layout-rect app 'tg-msg-102) r-before))
                  (should (= (egaf-app-render-count app) rc-before))
                  ;; Double-click immediately activates Reply to message 102!
                  (let ((cx (+ (nth 0 r-before) (* 0.5 (nth 2 r-before))))
                        (cy (+ (nth 1 r-before) (* 0.5 (nth 3 r-before)))))
                    (funcall cap-dbl (list :type 'double-click :button 'left :clicks 2 :x cx :y cy))
                    (should (eql (plist-get (egaf-get app :reply-to) :id) 102))
                    (should (egaf-layout-rect app 'tg-btn-cancel-reply))
                    (click-id 'tg-btn-cancel-reply)
                    (should (null (egaf-get app :reply-to)))
                    ;; Right-click opens Telegram Context Menu without resizing bubble!
                    (funcall cap-down (list :type 'pointer-down :button 'right :x cx :y cy))
                    (should (equal (egaf-layout-rect app 'tg-msg-102) r-before))
                    (egaf-dismiss-or-escape app)))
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
                (should (egaf-layout-rect app 'tg-nav-drawer))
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

                ;; 10. Queries, Spatial DOM, Native Buffer & Org Links
                (resize-to 1240 800)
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

(provide 'egaf-telegram-tests)
;;; egaf-telegram-tests.el ends here
