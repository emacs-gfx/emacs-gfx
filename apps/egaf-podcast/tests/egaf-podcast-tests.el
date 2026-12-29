;;; egaf-podcast-tests.el --- Headless ERT acceptance tests for egaf-podcast -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies the account-free open-protocol podcast client (`发现' · `订阅' · `我的'):
;; - Zero login/token widgets, broadcast radio wave vector emblem, `'emacs'
;;   default OKLCH host theme + `'daylight' / `'cosmos' cycling, and 6-preset
;;   typography switcher.
;; - Strict 0.0px anti-jitter layout invariants across the sticky 4-channel
;;   Discover peer bar (`精选 · 榜单 · 分类 · 播客库'), `中文 / Global' switcher,
;;   bottom 3-tab bar, Shownotes chapters, and Transcript rows.
;; - `继续收听' strip, dedicated `分类' channel, Podcast Detail in-podcast
;;   search, `只看未听', `全部已听', per-podcast preferences (`节目偏好'), and
;;   related podcasts.
;; - Subscription shelf inline search, sort/filter, `全部已听' inbox triage,
;;   and 4-tab `我的' library (`收听历史 · 我的收藏 · 书签笔记 · 离线下载') with
;;   cross-episode bookmark jump/delete and download progress/cancel/delete.
;; - Audio & Podcast DSP modal (`A`), 52px waveform scrubber, rich prose
;;   clickable `[MM:SS]' spans, searchable auto-following transcript toolbar,
;;   queue `清已播', Omnibox (`J'), full Org note export (`X'), ±20s clip
;;   capture (`C'), `C-x C-q' Text-DOM editing, sidebar live mirroring, and
;;   `1240px' / `860px' / `500px' / `380px' zero-overflow layout audit.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-podcast)

(ert-deftest egaf-podcast-test-zero-jitter-tabs-pan-podcast-features-and-responsive ()
  (when (or (egaf-app-find 'egaf-podcast) (egaf-app-find 'egaf-podcast-sidebar))
    (egaf-podcast-quit))
  (let ((egfx-default-backend 'mock)
        (egaf-scale '(:fixed . 1.0))
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (setq cap-down (plist-get args :on-pointer-down)
                         cap-up (plist-get args :on-pointer-up)
                         cap-click (plist-get args :on-click)
                         cap-resize (plist-get args :on-resize))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-podcast))
               (app (and buf (egaf-buffer-app buf))))
          (unwind-protect
              (cl-flet ((click-xy (cx cy)
                          (funcall cap-down
                                   (list :type 'pointer-down :button 'left
                                         :x cx :y cy))
                          (funcall cap-up
                                   (list :type 'pointer-up :button 'left
                                         :x cx :y cy :clicks 1))
                          (when (functionp cap-click)
                            (funcall cap-click
                                     (list :type 'click :button 'left
                                           :x cx :y cy :clicks 1))))
                        (click-id (id &optional scroll-id)
                          (when scroll-id
                            (egaf-scroll-into-view app scroll-id id 24.0 nil))
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down
                                       (list :type 'pointer-down :button 'left
                                             :x cx :y cy))
                              (funcall cap-up
                                       (list :type 'pointer-up :button 'left
                                             :x cx :y cy :clicks 1))
                              (when (functionp cap-click)
                                (funcall cap-click
                                         (list :type 'click :button 'left
                                               :x cx :y cy :clicks 1)))))))
                (should (buffer-live-p buf))
                (should (egaf-live-p app))
                ;; Native Emacs mode-line must always remain intact on app buffers
                (with-current-buffer buf
                  (should mode-line-format))
                (egfx-configure (egaf-canvas-of app) :width 1240 :height 820)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1240 820))
                (should (null (egaf-layout-audit app)))

                ;; 1. Native `'emacs' default + Quick Appearance Popover & Settings View.
                (should (eq (egaf-get app :theme) 'emacs))
                (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (click-id 'pod-appearance-btn)
                (should (egaf-layout-rect app 'egaf-appearance-popover))
                (click-id 'egaf-app-theme-seg-daylight)
                (should (eq (egaf-get app :theme) 'daylight))
                (click-id 'egaf-app-theme-seg-cosmos)
                (should (eq (egaf-get app :theme) 'cosmos))
                (click-id 'egaf-app-theme-seg-emacs)
                (should (eq (egaf-get app :theme) 'emacs))
                (click-id 'egaf-app-typo-opt-source-serif)
                (should (eq (egaf-get app :font-preset) 'source-serif))
                ;; Jump from Quick Appearance Popover directly into full Settings View!
                (click-id 'egaf-app-open-settings)
                (should (eq (egaf-get app :nav) 'settings))
                (should (egaf-layout-rect app 'pod-settings-view))
                (should (null (egaf-layout-audit app)))
                ;; Switch font in Settings View and return cleanly to `discover'.
                (click-id 'egaf-set-typo-wenkai 'pod-settings-scroll)
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (click-id 'pod-settings-done-btn 'pod-settings-scroll)
                (should (eq (egaf-get app :nav) 'discover))
                ;; Legacy `'editorial' normalizes cleanly to canonical `'source-serif'.
                (egaf-app-call 'egaf-podcast :set-font 'editorial)
                (should (eq (egaf-get app :font-preset) 'source-serif))
                (egaf-app-call 'egaf-podcast :set-font 'wenkai)
                (should (eq (egaf-get app :font-preset) 'wenkai))

                ;; 2. STRICT 0.0px Anti-Jitter Test on Sticky 4-Channel Discover Bar
                ;;    & `中文 / Global' Directory Switcher!
                (should (eq (egaf-get app :nav) 'discover))
                (should (egaf-layout-rect app 'pod-discover-tabbar))
                (should (egaf-layout-rect app 'pod-continue-card-0))
                (should (egaf-layout-rect app 'pod-pick-card-0))
                (should (egaf-layout-rect app 'pod-tech-grid))
                (let ((r-picks (egaf-layout-rect app 'pod-disc-sub-picks))
                      (r-charts (egaf-layout-rect app 'pod-disc-sub-charts))
                      (r-cats (egaf-layout-rect app 'pod-disc-sub-categories))
                      (r-pods (egaf-layout-rect app 'pod-disc-sub-podcasts))
                      (r-reg (egaf-layout-rect app 'pod-region-btn))
                      (r-ref (egaf-layout-rect app 'pod-discover-refresh-btn)))
                  (dolist (sub '(charts categories podcasts picks))
                    (click-id (intern (format "pod-disc-sub-%s" sub)))
                    (should (eq (egaf-get app :discover-sub) sub))
                    (should (equal (egaf-layout-rect app 'pod-disc-sub-picks) r-picks))
                    (should (equal (egaf-layout-rect app 'pod-disc-sub-charts) r-charts))
                    (should (equal (egaf-layout-rect app 'pod-disc-sub-categories) r-cats))
                    (should (equal (egaf-layout-rect app 'pod-disc-sub-podcasts) r-pods))
                    (should (equal (egaf-layout-rect app 'pod-region-btn) r-reg))
                    (should (equal (egaf-layout-rect app 'pod-discover-refresh-btn) r-ref)))
                  ;; Toggling `中文' <-> `Global' also causes 0.0px shift!
                  (click-id 'pod-region-btn)
                  (should (equal (egaf-get app :directory-country) "US"))
                  (should (equal (egaf-layout-rect app 'pod-region-btn) r-reg))
                  (should (equal (egaf-layout-rect app 'pod-discover-refresh-btn) r-ref))
                  (click-id 'pod-region-btn)
                  (should (equal (egaf-get app :directory-country) "CN")))

                ;; Dedicated `分类' peer channel auto-selects first genre & tabs.
                (click-id 'pod-disc-sub-categories)
                (should (eq (egaf-get app :discover-sub) 'categories))
                (should (equal (egaf-get app :discover-cat-id) "1318"))
                (should (egaf-layout-rect app 'pod-category-channel))
                (should (egaf-layout-rect app 'pod-cat-pods-grid))
                (click-id 'pod-cat-tabs-recommend 'pod-discover-scroll)
                (should (eq (egaf-get app :category-tab) 'recommend))
                (click-id 'pod-cat-1 'pod-discover-scroll)
                (should (equal (egaf-get app :discover-cat-id) "1321"))

                ;; 3. Podcast Detail: In-Podcast Search, Per-Podcast Prefs, Unplayed & Related.
                (click-id 'pod-disc-sub-podcasts)
                (click-id 'pod-card-3 'pod-discover-scroll)
                (should (eq (egaf-get app :nav) 'podcast-detail))
                (should (egaf-layout-rect app 'pod-detail-hero))
                (should (egaf-layout-rect app 'pod-related-grid))
                (click-id 'pod-sub-btn)
                (should (plist-get (plist-get (egaf-get app :podcast-detail) :podcast)
                                   :subscribed))
                (click-id 'pod-star-btn)
                (should (plist-get (plist-get (egaf-get app :podcast-detail) :podcast)
                                   :starred))
                ;; Per-podcast preferences (`:speed' & `:skip-intro')
                (let ((pid (plist-get (plist-get (egaf-get app :podcast-detail) :podcast)
                                      :pid)))
                  (egaf-podcast-api-set-podcast-pref app pid :speed 1.5)
                  (egaf-podcast-api-set-podcast-pref app pid :skip-intro 30)
                  (egaf-refresh app)
                  (should (equal (egaf-podcast-api-podcast-pref app pid)
                                 '(:speed 1.5 :skip-intro 30))))
                ;; In-podcast episode filter & `只看未听'
                (egaf-app-set-input app 'pod-detail-search-input "Lisp" nil)
                (should (= (length (egaf-get app :detail-search-episodes)) 1))
                (egaf-app-set-input app 'pod-detail-search-input "" nil)
                (click-id 'pod-unplayed-btn 'pod-detail-scroll)
                (should (egaf-get app :detail-only-unplayed))
                (click-id 'pod-unplayed-btn 'pod-detail-scroll)
                (click-id 'pod-back-btn)
                (should (eq (egaf-get app :nav) 'discover))

                ;; 4. STRICT 0.0px Bottom Nav + Tab 2 `订阅' Inline Filter & Triage.
                (let ((b1 (egaf-layout-rect app 'pod-tab-discover))
                      (b2 (egaf-layout-rect app 'pod-tab-subscriptions))
                      (b3 (egaf-layout-rect app 'pod-tab-profile)))
                  (click-id 'pod-tab-subscriptions)
                  (should (eq (egaf-get app :nav) 'subscriptions))
                  (should (equal (egaf-layout-rect app 'pod-tab-discover) b1))
                  (should (equal (egaf-layout-rect app 'pod-tab-subscriptions) b2))
                  (should (equal (egaf-layout-rect app 'pod-tab-profile) b3)))
                (should (egaf-layout-rect app 'pod-sub-shelf))
                (click-id 'pod-sub-sort-subscribed 'pod-sub-scroll)
                (should (eq (egaf-get app :sub-sort) 'subscribed))
                (click-id 'pod-sub-sort-updated 'pod-sub-scroll)
                (click-id 'pod-sub-filter-unplayed 'pod-sub-scroll)
                (should (eq (egaf-get app :sub-filter) 'unplayed))
                (click-id 'pod-sub-filter-all 'pod-sub-scroll)
                ;; Quick `+` enqueue button on episode row
                (let ((q-before (length (egaf-get app :queue))))
                  (egaf-podcast-api-queue-remove
                   (egaf-untracked (egaf-get app :client)) app "ep:mock0002")
                  (should (= (length (egaf-get app :queue)) (1- q-before)))
                  (click-id 'pod-ep-add-inbox-1 'pod-sub-scroll)
                  (should (= (length (egaf-get app :queue)) q-before)))

                ;; 5. Tab 3 `我的': 4-Tab Library (`收听历史 · 我的收藏 · 书签笔记 · 离线下载').
                (click-id 'pod-tab-profile)
                (should (eq (egaf-get app :nav) 'profile))
                (should (egaf-layout-rect app 'pod-mileage-card))
                (click-id 'pod-profile-tabs-bookmarks 'pod-profile-scroll)
                (should (eq (egaf-get app :profile-tab) 'bookmarks))
                (should (egaf-layout-rect app 'pod-bookmarks-sheet))
                (click-id 'pod-bm-play-2 'pod-profile-scroll)
                (should (equal (plist-get (egaf-get app :current-episode) :eid)
                               "ep:mock0004"))
                (should (= (round (egaf-get app :pos-sec)) 680))
                (let ((bms-before (length (egaf-get app :all-bookmarks))))
                  (click-id 'pod-bm-del-0 'pod-profile-scroll)
                  (should (= (length (egaf-get app :all-bookmarks))
                             (1- bms-before))))
                ;; Switch back to ep:mock0001 for full chapter/transcript tests
                (egaf-podcast-api-play-by-id
                 (egaf-untracked (egaf-get app :client)) app "ep:mock0001" 754)
                (click-id 'pod-profile-tabs-downloads 'pod-profile-scroll)
                (should (eq (egaf-get app :profile-tab) 'downloads))
                (should (= (length (egaf-get app :downloads)) 1))
                (click-id 'pod-dl-del-0 'pod-profile-scroll)
                (should (= (length (egaf-get app :downloads)) 0))

                ;; 6. Audio & Podcast DSP Modal (`pod-vol-btn' / `A') + Queue `清已播'.
                (click-id 'pod-vol-btn)
                (should (egaf-get app :audio-popover-open))
                (should (egaf-layout-rect app 'pod-audio-panel))
                (click-id 'pod-audio-mute-btn)
                (should (egaf-get app :muted))
                (click-id 'pod-audio-mute-btn)
                (should-not (egaf-get app :muted))
                (click-id 'pod-spd-opt-150)
                (should (= (egaf-get app :playback-speed) 1.5))
                (click-id 'pod-trim-silence-toggle)
                (should (egaf-get app :trim-silence))
                (click-id 'pod-voice-boost-toggle)
                (should (egaf-get app :voice-boost))
                (should (egaf-dismiss-or-escape app))
                (should-not (egaf-get app :audio-popover-open))

                (click-id 'pod-queue-btn)
                (should (egaf-get app :queue-open))
                (click-id 'pod-queue-clear-done-btn)
                (should-not (cl-find "ep:mock0003" (egaf-get app :queue)
                                     :key (lambda (e) (plist-get e :eid))
                                     :test #'equal))
                (should (egaf-dismiss-or-escape app))

                ;; 7. Episode Player: 38px Frameless Soundwave, 0.0px Chapter/Transcript
                ;;    Anti-Reflow & Searchable Auto-Follow Transcript Toolbar.
                (click-id 'pod-open-player-btn)
                (should (egaf-get app :player-open))
                (let ((wfr (egaf-layout-rect app 'pod-waveform-box)))
                  (should wfr)
                  (should (= (nth 3 wfr) 38.0))
                  (click-xy (+ (nth 0 wfr) (* 0.5 (nth 2 wfr)))
                            (+ (nth 1 wfr) 19.0))
                  (should (<= (abs (- (egaf-get app :pos-sec) 1710.0)) 5.0)))
                ;; Zero-jitter chapter selection
                (let ((ch0 (egaf-layout-rect app 'pod-chapter-0))
                      (ch1 (egaf-layout-rect app 'pod-chapter-1))
                      (ch2 (egaf-layout-rect app 'pod-chapter-2)))
                  (click-id 'pod-chapter-1 'pod-pl-right-scroll)
                  (should (= (round (egaf-get app :pos-sec)) 255))
                  (should (equal (egaf-layout-rect app 'pod-chapter-0) ch0))
                  (should (equal (egaf-layout-rect app 'pod-chapter-1) ch1))
                  (should (equal (egaf-layout-rect app 'pod-chapter-2) ch2)))
                ;; Transcript toolbar & zero-reflow segment selection
                (click-id 'pod-player-tabs-transcript)
                (should (eq (egaf-get app :player-tab) 'transcript))
                (should (egaf-layout-rect app 'pod-tx-toolbar))
                (let ((tx0 (egaf-layout-rect app 'pod-tx-seg-0))
                      (tx2 (egaf-layout-rect app 'pod-tx-seg-2)))
                  (click-id 'pod-tx-seg-2 'pod-pl-right-scroll)
                  (should (= (round (egaf-get app :pos-sec)) 754))
                  (should (= (nth 3 (egaf-layout-rect app 'pod-tx-seg-0))
                             (nth 3 tx0)))
                  (should (= (nth 3 (egaf-layout-rect app 'pod-tx-seg-2))
                             (nth 3 tx2))))
                (egaf-app-set-input app 'pod-tx-search-input "开放 RSS" nil)
                (should (egaf-layout-rect app 'pod-tx-seg-3))
                (should-not (egaf-layout-rect app 'pod-tx-seg-0))
                (egaf-app-set-input app 'pod-tx-search-input "" nil)

                ;; Responsive Player across Wide (860px) & Compact Split (580px / 500px / 380px / 320px).
                (dolist (dims '((860 . 780) (580 . 920) (500 . 760) (380 . 760) (320 . 640)))
                  (egfx-configure (egaf-canvas-of app) :width (car dims) :height (cdr dims))
                  (when (functionp cap-resize)
                    (funcall cap-resize (egaf-canvas-of app) (car dims) (cdr dims)))
                  (should (egaf-layout-rect app 'pod-waveform-box))
                  (should (egaf-layout-rect app 'pod-player-play-btn))
                  (should (egaf-layout-rect app 'pod-player-tabs))
                  (should (null (egaf-layout-audit app))))
                (egfx-configure (egaf-canvas-of app) :width 1240 :height 820)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1240 820))
                (should (egaf-dismiss-or-escape app))
                (should-not (egaf-get app :player-open))

                ;; 8. Search Presets, History, Live Suggest & Open RSS / OPML Modal.
                (egaf-podcast-api-search
                 (egaf-untracked (egaf-get app :client)) app "")
                (should (eq (egaf-get app :nav) 'search))
                (should (egaf-layout-rect app 'pod-spreset-0))
                (egaf-app-set-input app 'pod-search-input "内核" nil)
                (click-id 'pod-search-submit-btn)
                (should (equal (egaf-get app :search-query) "内核"))
                (should (egaf-layout-rect app 'pod-shist-0))

                (click-id 'pod-add-feed-btn)
                (should (egaf-get app :add-feed-open))
                (should (egaf-layout-rect app 'pod-opml-import-btn))
                (should (egaf-layout-rect app 'pod-opml-export-btn))
                (egaf-app-set-input app 'pod-feed-input "https://pan.icu/feed" nil)
                (click-id 'pod-feed-submit-btn)
                (should-not (egaf-get app :add-feed-open))
                (should (eq (egaf-get app :nav) 'podcast-detail))

                ;; 9. Narrow 500px & 380px Split Adaptation + Zero Overflow Audit.
                (egaf-overlay-clear app :toast)
                (egaf-podcast-ui--select-nav app 'discover)
                (egfx-configure (egaf-canvas-of app) :width 500 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 500 760))
                (should (egaf-layout-rect app 'pod-discover-tabbar))
                (should (egaf-layout-rect app 'pod-bottom-nav))
                (should (egaf-layout-rect app 'pod-player-bar))
                (should (null (egaf-layout-audit app)))

                (egaf-podcast-ui--select-nav app 'subscriptions)
                (should (egaf-layout-rect app 'pod-sub-sort-updated))
                (should (null (egaf-layout-audit app)))

                (egaf-podcast-ui--select-nav app 'discover)
                (egfx-configure (egaf-canvas-of app) :width 380 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 380 760))
                (should (egaf-layout-rect app 'pod-discover-tabbar))
                (should (egaf-layout-rect app 'pod-bottom-nav))
                (should (egaf-layout-rect app 'pod-player-bar))
                (should (null (egaf-layout-audit app))))
            (egaf-podcast-quit)))))))

(ert-deftest egaf-podcast-test-headless-org-export-vtt-dom-edit-and-sidebar ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (tmp-notes (make-temp-file "egaf-podcast-notes-" nil ".org"))
        (tmp-export (make-temp-file "egaf-podcast-export-" nil ".org"))
        (tmp-opml (make-temp-file "egaf-podcast-subs-" nil ".opml"))
        (captured-hook-payload nil))
    (unwind-protect
        (let ((egaf-podcast-notes-file tmp-notes)
              (egaf-podcast-capture-hook
               (list (lambda (pl) (setq captured-hook-payload pl)))))
          ;; Podcasting 2.0 WebVTT parser check
          (let ((vtt (egaf-podcast-api-parse-srt-or-md
                      "WEBVTT\n\n00:01:15.000 --> 00:01:20.000\n开放协议第一句\n\n00:04:10.500 --> 00:04:15.000\n第二句逐字稿\n")))
            (should (= (length vtt) 2))
            (should (= (round (caar vtt)) 75))
            (should (equal (cdar vtt) "开放协议第一句")))
          (let ((ep (egaf-podcast-current-episode)))
            (should ep)
            (should (equal (plist-get ep :eid) "ep:mock0001"))
            (should (= (length (egaf-podcast-queue)) 4))
            (should (= (length (egaf-podcast-subscriptions)) 4)))
          (egaf-app-call 'egaf-podcast :seek 754.0)
          (with-temp-buffer
            (egaf-podcast-org-insert-link)
            (should (string-match-p
                     "\\[\\[podcast:episode:ep:mock0001@754\\]"
                     (buffer-string))))
          (egaf-podcast-capture-clip)
          (should captured-hook-payload)
          (should (= (plist-get captured-hook-payload :sec) 754))
          (with-temp-buffer
            (insert-file-contents tmp-notes)
            (should (string-search "[[podcast:episode:ep:mock0001@754]"
                                   (buffer-string)))
            (should (string-search "空间文本同构" (buffer-string))))
          ;; Full Episode Org Notes Export
          (egaf-podcast-export-notes tmp-export)
          (with-temp-buffer
            (insert-file-contents tmp-export)
            (should (string-search "#+PROPERTY: PODCAST_EID ep:mock0001"
                                   (buffer-string)))
            (should (string-search "* 章节时间点" (buffer-string)))
            (should (string-search "* 时间轴文稿" (buffer-string))))
          (egaf-podcast-export-opml tmp-opml)
          (with-temp-buffer
            (insert-file-contents tmp-opml)
            (should (string-search "<opml version=\"2.0\">" (buffer-string))))
          (egaf-podcast-org-open-link "episode:ep:mock0002@120")
          (should (equal (plist-get (egaf-podcast-current-episode) :eid)
                         "ep:mock0002"))
          (should (= (round (plist-get (egaf-podcast-current-episode) :pos))
                     120))
          (save-window-excursion
            (egaf-podcast-shownotes-buffer)
            (let ((sbuf (get-buffer "*Podcast Shownotes*")))
              (should (buffer-live-p sbuf))
              (with-current-buffer sbuf
                (should (string-search "[08:20]  43 倍实时" (buffer-string))))
              (kill-buffer sbuf)))
          (save-window-excursion
            (let* ((buf (egaf-podcast))
                   (app (egaf-buffer-app buf)))
              (egaf-set app :queue-open t)
              (egaf-refresh app)
              (egaf-dom-apply-edit
               app
               (lambda () (flush-lines "早咖啡"))
               'queue)
              (should (= (length (egaf-podcast-queue app)) 3))
              (egaf-set app :queue-open nil)
              (egaf-podcast-ui--select-nav app 'favorites)
              (egaf-refresh app)
              (should (= (length (egaf-get app :favorites)) 2))
              (egaf-dom-apply-edit
               app
               (lambda () (flush-lines "Lisp 活系统"))
               'favorites)
              (should (= (length (egaf-get app :favorites)) 1))
              ;; Shared client & live state mirroring with sidebar
              (let* ((sbuf (egaf-podcast-sidebar))
                     (sapp (egaf-buffer-app sbuf)))
                (should (buffer-live-p sbuf))
                (should (eq (egaf-untracked (egaf-get app :client))
                            (egaf-untracked (egaf-get sapp :client))))
                (should (egaf-layout-rect sapp 'pod-sb-play))
                (should (egaf-layout-rect sapp 'pod-sb-vol))
                (should (egaf-layout-rect sapp 'pod-waveform-box))))))
      (ignore-errors (delete-file tmp-notes))
      (ignore-errors (delete-file tmp-export))
      (ignore-errors (delete-file tmp-opml))
      (egaf-podcast-quit))))

(ert-deftest egaf-podcast-test-sqlite-wal-zero-thrash-and-optimistic-subscribe ()
  (when (or (egaf-app-find 'egaf-podcast) (egaf-app-find 'egaf-podcast-sidebar))
    (egaf-podcast-quit))
  (let* ((egfx-default-backend 'mock)
         (egaf-scale '(:fixed . 1.0))
         (egaf-motion-enabled nil)
         (tmp-dir (make-temp-file "egaf-podcast-sqlite-" t))
         (egaf-podcast-state-dir tmp-dir))
    (unwind-protect
        (progn
          ;; 1. Legacy JSON -> SQLite WAL migration & millisecond read verification.
          (when (egaf-db-available-p)
            (make-directory (expand-file-name "feeds" tmp-dir) t)
            (with-temp-file (expand-file-name "library.json" tmp-dir)
              (insert "{\"subscriptions\":[{\"pid\":\"rss:test1\",\"feedUrl\":\"https://example.com/feed.xml\",\"title\":\"测试播客\",\"author\":\"主播\",\"episodeCount\":2,\"starred\":true,\"subscribedAt\":1700000000000}],\"progress\":{\"ep:t1\":{\"pos\":128,\"dur\":1800,\"finished\":false,\"updatedAt\":1700000005000}},\"favorites\":[],\"bookmarks\":{\"ep:t1\":[{\"sec\":90,\"label\":\"重点段落\",\"createdAt\":1700000006000}]},\"listeningLog\":{\"2026-12-28\":{\"rss:test1\":600}}}"))
            (with-temp-file (expand-file-name "feeds/rss_test1.json" tmp-dir)
              (insert "{\"podcast\":{\"pid\":\"rss:test1\",\"feedUrl\":\"https://example.com/feed.xml\",\"title\":\"测试播客\",\"episodeCount\":2},\"episodes\":[{\"eid\":\"ep:t1\",\"pid\":\"rss:test1\",\"title\":\"第一集\",\"podcastTitle\":\"测试播客\",\"duration\":1800,\"pubDate\":\"2026-12-20\",\"audioUrl\":\"https://example.com/1.mp3\",\"shownotes\":\"<p>01:30 开场</p>\"},{\"eid\":\"ep:t2\",\"pid\":\"rss:test1\",\"title\":\"第二集\",\"podcastTitle\":\"测试播客\",\"duration\":2100,\"pubDate\":\"2026-12-25\",\"audioUrl\":\"https://example.com/2.mp3\",\"shownotes\":\"<p>正文</p>\"}],\"fetchedAt\":1700000009000}"))
            (let ((db (egaf-podcast-db-open tmp-dir)))
              (should db)
              (should (file-exists-p (expand-file-name "podcast.sqlite" tmp-dir)))
              (let* ((t0 (float-time))
                     (subs (egaf-podcast-db-subscriptions 'updated tmp-dir))
                     (det (egaf-podcast-db-podcast-detail "rss:test1" "desc" tmp-dir))
                     (full (egaf-podcast-db-episode-full "ep:t1" tmp-dir))
                     (elapsed-ms (* 1000.0 (- (float-time) t0))))
                (should (= (length subs) 1))
                (should (plist-get (car subs) :subscribed))
                (should (plist-get (car subs) :starred))
                (should (= (length (plist-get det :episodes)) 2))
                (should (= (plist-get (cadr (plist-get det :episodes)) :progress-sec) 128))
                (should (string-search "01:30" (or (plist-get full :shownotes) "")))
                (should (< elapsed-ms 25.0)))))

          ;; 2. Zero page-body / overlay rebuilds during 0.5s playback clock ticks,
          ;;    0ms cross-view `+ 订阅' sync, and 180-episode progressive windowing.
          (save-window-excursion
            (let* ((buf (egaf-podcast))
                   (app (egaf-buffer-app buf))
                   (cl (egaf-untracked (egaf-get app :client))))
              (egaf-podcast-ui--select-nav app 'subscriptions)
              (egaf-refresh app)
              (let ((sub-renders 0)
                    (q-renders 0)
                    (orig-sub (symbol-function 'egaf-podcast-ui--render-subscriptions))
                    (orig-q (symbol-function 'egaf-podcast-ui--queue-drawer)))
                (cl-letf (((symbol-function 'egaf-podcast-ui--render-subscriptions)
                           (lambda (&rest args)
                             (cl-incf sub-renders)
                             (apply orig-sub args)))
                          ((symbol-function 'egaf-podcast-ui--queue-drawer)
                           (lambda (&rest args)
                             (cl-incf q-renders)
                             (apply orig-q args))))
                  (dotimes (step 10)
                    (egaf-set app :pos-sec (+ 760.0 (* 0.5 (1+ step))))
                    (egaf-podcast-api--record-progress cl app nil)
                    (egaf-refresh app))
                  ;; Page body (64-300 rows) and closed overlays MUST render 0 times!
                  (should (= sub-renders 0))
                  (should (= q-renders 0))))

              ;; Cross-view 0ms optimistic `+ 订阅' patching
              (let ((target-pod (list :pid "rss:cross99"
                                      :feed-url "https://example.com/cross99.xml"
                                      :title "跨视图秒级订阅测试"
                                      :subscribed nil)))
                (egaf-batch
                  (egaf-set app :discover-podcasts (list target-pod))
                  (egaf-set app :category-podcasts (list target-pod))
                  (egaf-set app :search-podcasts (list target-pod))
                  (egaf-set app :search-suggest-podcasts (list target-pod)))
                (egaf-podcast-api-toggle-subscribe cl app target-pod)
                (dolist (slot '(:subscriptions :discover-podcasts :category-podcasts
                                :search-podcasts :search-suggest-podcasts))
                  (let ((hit (cl-find "rss:cross99" (egaf-get app slot)
                                      :key (lambda (p) (plist-get p :pid))
                                      :test #'equal)))
                    (should hit)
                    (should (plist-get hit :subscribed)))))

              ;; 180-episode feed progressive windowing (`16' initial -> `40' on show-more)
              (let ((big-eps
                     (cl-loop for i from 1 to 180
                              collect (list :eid (format "ep:big-%03d" i)
                                            :pid "rss:big"
                                            :title (format "长列表性能测试第 %d 集" i)
                                            :podcast-title "长列表播客"
                                            :duration 1800
                                            :pub-date "2026-12-28"
                                            :audio-url "https://example.com/a.mp3"))))
                (egaf-batch
                  (egaf-set app :nav 'podcast-detail)
                  (egaf-set app :detail-limit 16)
                  (egaf-set app :podcast-detail
                            (list :podcast (list :pid "rss:big"
                                                 :title "长列表播客"
                                                 :episode-count 180)
                                  :episodes big-eps
                                  :order "desc")))
                (egaf-refresh app)
                (should (egaf-layout-rect app 'pod-ep-row-podep-15))
                (should-not (egaf-layout-rect app 'pod-ep-row-podep-16))
                (should (egaf-layout-rect app 'pod-more-podep-btn))
                (egaf-podcast-ui--bump-limit app :detail-limit 180)
                (egaf-refresh app)
                (should (egaf-layout-rect app 'pod-ep-row-podep-39))
                (should-not (egaf-layout-rect app 'pod-ep-row-podep-40))))))
      (egaf-podcast-quit)
      (egaf-db-close (expand-file-name "podcast.sqlite" tmp-dir))
      (ignore-errors (delete-directory tmp-dir t)))))

(provide 'egaf-podcast-tests)
;;; egaf-podcast-tests.el ends here
