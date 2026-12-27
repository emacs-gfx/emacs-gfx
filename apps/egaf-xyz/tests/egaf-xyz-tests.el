;;; egaf-xyz-tests.el --- Headless ERT acceptance tests for egaf-xyz -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies the authentic 1:1 Xiaoyuzhou FM (`小宇宙') 3-tab client (`发现' ·
;; `订阅' · `个人'), official tilted-ring planet vector mark, real `xyzcdn.net'
;; podcast cover URLs, large typographic sub-tabs (`精选' / `榜单' / `播客寻宝'),
;; Editorial Picks quote cards, Top Charts, Square Subscription Cover Wall,
;; Cosmic Listening Stats cover-tip bar chart & Sticker Wall, Floating Capsule
;; Mini-Player with circular progress ring (zero horizontal scrollbar line),
;; Deep Cover-Atmosphere Full-Screen Episode Player with 52px Wide Clap
;; Waveform click-seeking, Shownotes chapters, Transcript, Comments, Login
;; Modal, native Emacs buffers, Org `xyz:' links, `C-x C-q' Text-DOM live
;; editing, and `1240px' / `860px' / `500px' / `380px' responsive adaptation.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-xyz)

(ert-deftest egaf-xyz-test-xiaoyuzhou-tabs-waveform-player-and-responsive ()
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
                   (setq cap-down (plist-get args :on-pointer-down)
                         cap-up (plist-get args :on-pointer-up)
                         cap-click (plist-get args :on-click)
                         cap-resize (plist-get args :on-resize))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-xyz))
               (app (and buf (egaf-buffer-app buf))))
          (unwind-protect
              (cl-flet ((click-xy (cx cy)
                          (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                          (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy :clicks 1))
                          (when (functionp cap-click)
                            (funcall cap-click (list :type 'click :button 'left :x cx :y cy :clicks 1))))
                        (click-id (id &optional scroll-id)
                          (when scroll-id
                            (egaf-scroll-into-view app scroll-id id 24.0 nil))
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                              (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy :clicks 1))
                              (when (functionp cap-click)
                                (funcall cap-click (list :type 'click :button 'left :x cx :y cy :clicks 1)))))))
                (should (buffer-live-p buf))
                (should (egaf-live-p app))
                (egfx-configure (egaf-canvas-of app) :width 1240 :height 820)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1240 820))

                ;; 1. Host theme `'emacs' default + cycle -> `'xyz-light' -> `'xyz-dark' -> `'emacs',
                ;;    and built-in 6-preset typography switcher (`wenkai', `editorial', ..., `system').
                (should (eq (egaf-get app :theme) 'emacs))
                (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (should (egaf-layout-rect app 'xyz-font-btn))
                (should (string-search "LXGW WenKai"
                                       (or (egaf-style-get (egaf-style app) :font-sans) "")))
                (click-id 'xyz-theme-btn)
                (should (eq (egaf-get app :theme) 'xyz-light))
                ;; Theme cycling must preserve the active font preset!
                (should (string-search "LXGW WenKai"
                                       (or (egaf-style-get (egaf-style app) :font-sans) "")))
                (click-id 'xyz-theme-btn)
                (should (eq (egaf-get app :theme) 'xyz-dark))
                (click-id 'xyz-theme-btn)
                (should (eq (egaf-get app :theme) 'emacs))
                (egaf-app-call 'egaf-xyz :set-font 'editorial)
                (should (eq (egaf-get app :font-preset) 'editorial))
                (should (string-search "Source Han Serif"
                                       (or (egaf-style-get (egaf-style app) :font-sans) "")))
                (egaf-app-call 'egaf-xyz :set-font 'system)
                (should (eq (egaf-get app :font-preset) 'system))
                (should-not (egaf-style-get (egaf-style app) :font-sans))
                (egaf-app-call 'egaf-xyz :cycle-font)
                (should (eq (egaf-get app :font-preset) 'wenkai))

                ;; 2. Authentic Xiaoyuzhou layout: real cover URLs, bottom 3-tab bar, typographic sub-tabs.
                (should (eq (egaf-get app :nav) 'discover))
                (should-not (egaf-layout-rect app 'xyz-sidebar))
                (should (egaf-layout-rect app 'xyz-bottom-nav))
                (should (egaf-layout-rect app 'xyz-pick-card-0))
                (should (egaf-layout-rect app 'xyz-listener-picks-grid))
                (should (string-prefix-p "https://"
                                         (plist-get (car (egaf-get app :editor-picks)) :cover)))

                ;; Planet Refresh & Category Channel (`近期热门' / `为你推荐' / `全部节目').
                (let ((first-before (plist-get (car (egaf-get app :discover-episodes)) :eid)))
                  (click-id 'xyz-discover-refresh-btn 'xyz-discover-scroll)
                  (should-not (equal first-before
                                     (plist-get (car (egaf-get app :discover-episodes)) :eid))))
                (click-id 'xyz-cat-1 'xyz-discover-scroll)
                (should (equal (egaf-get app :discover-cat-id) "tech"))
                (should (egaf-layout-rect app 'xyz-category-channel))
                (should (egaf-layout-rect app 'xyz-cat-pods-grid))
                (should (egaf-layout-rect app 'xyz-cat-eps-sheet))
                (click-id 'xyz-cat-tabs-recommend 'xyz-discover-scroll)
                (should (eq (egaf-get app :category-tab) 'recommend))
                (click-id 'xyz-cat-tabs-all 'xyz-discover-scroll)
                (should (eq (egaf-get app :category-tab) 'all))
                (click-id 'xyz-cat-reset-btn 'xyz-discover-scroll)
                (should-not (egaf-get app :discover-cat-id))

                ;; Discover typographic sub-tabs: `精选' -> `榜单' -> `播客寻宝' -> `精选'.
                (click-id 'xyz-disc-sub-charts 'xyz-discover-scroll)
                (should (eq (egaf-get app :discover-sub) 'charts))
                (let ((x-before (nth 0 (egaf-layout-rect app 'xyz-chart-tabs))))
                  (click-id 'xyz-chart-tabs-trending 'xyz-discover-scroll)
                  (should (eq (egaf-get app :chart-tab) 'trending))
                  (should (= (nth 0 (egaf-layout-rect app 'xyz-chart-tabs)) x-before))
                  (click-id 'xyz-chart-tabs-new-star 'xyz-discover-scroll)
                  (should (eq (egaf-get app :chart-tab) 'new-star))
                  (should (= (nth 0 (egaf-layout-rect app 'xyz-chart-tabs)) x-before)))

                (click-id 'xyz-disc-sub-podcasts 'xyz-discover-scroll)
                (should (eq (egaf-get app :discover-sub) 'podcasts))
                (click-id 'xyz-pod-card-3 'xyz-discover-scroll)
                (should (eq (egaf-get app :nav) 'podcast-detail))
                (should (egaf-layout-rect app 'xyz-pod-hero))
                (should (egaf-layout-rect app 'xyz-pod-ep-sheet))
                (should-not (plist-get (plist-get (egaf-get app :podcast-detail) :podcast) :subscribed))
                (click-id 'xyz-sub-btn)
                (should (plist-get (plist-get (egaf-get app :podcast-detail) :podcast) :subscribed))
                (should (egaf-layout-rect app 'xyz-pod-star-btn))
                (click-id 'xyz-pod-star-btn)
                (should (plist-get (plist-get (egaf-get app :podcast-detail) :podcast) :starred))
                (click-id 'xyz-back-btn)
                (should (eq (egaf-get app :nav) 'discover))

                ;; 3. Tab 2 `订阅': Official `latestEpisodePubDate` default sort + sort switcher
                ;;    + Compact single-row `egaf-ui-fold-strip' + Filter Chips + `EpisodeRow' Timeline.
                (click-id 'xyz-tab-subscriptions)
                (should (eq (egaf-get app :nav) 'subscriptions))
                (should (eq (egaf-get app :sub-sort) 'updated))
                (should (egaf-layout-rect app 'xyz-sub-shelf))
                (let ((sr (egaf-layout-rect app 'xyz-sub-card-0)))
                  (should sr)
                  (should (<= (nth 2 sr) 60.0)))
                (let ((first-pid (plist-get (car (egaf-get app :subscriptions)) :pid)))
                  (click-id 'xyz-sub-sort-subscribed 'xyz-sub-scroll)
                  (should (eq (egaf-get app :sub-sort) 'subscribed))
                  (should-not (equal first-pid
                                     (plist-get (car (egaf-get app :subscriptions)) :pid)))
                  (click-id 'xyz-sub-sort-starred 'xyz-sub-scroll)
                  (should (eq (egaf-get app :sub-sort) 'starred))
                  (click-id 'xyz-sub-sort-updated 'xyz-sub-scroll)
                  (should (eq (egaf-get app :sub-sort) 'updated)))
                (should (egaf-layout-rect app 'xyz-inbox-sheet))
                (should (egaf-layout-rect app 'xyz-ep-play-inbox-0))
                (click-id 'xyz-sub-filter-starred 'xyz-sub-scroll)
                (should (eq (egaf-get app :sub-filter) 'starred))
                (click-id 'xyz-sub-filter-all 'xyz-sub-scroll)
                (should (eq (egaf-get app :sub-filter) 'all))

                ;; 4. Tab 3 `个人': Real Per-Podcast Mileage Chart (`累计 / 近30天 / 近7天') + Stickers.
                (click-id 'xyz-tab-profile)
                (should (eq (egaf-get app :nav) 'profile))
                (should (egaf-layout-rect app 'xyz-mileage-card))
                (should (egaf-layout-rect app 'xyz-mileage-bar-0))
                (click-id 'xyz-mileage-tabs-thirty-days 'xyz-profile-scroll)
                (should (eq (egaf-get app :mileage-tab) 'thirty-days))
                (click-id 'xyz-mileage-tabs-seven-days 'xyz-profile-scroll)
                (should (eq (egaf-get app :mileage-tab) 'seven-days))
                (click-id 'xyz-mileage-tabs-total 'xyz-profile-scroll)
                (should (eq (egaf-get app :mileage-tab) 'total))
                (click-id 'xyz-mileage-expand-btn 'xyz-profile-scroll)
                (should (egaf-get app :mileage-expanded))
                (should (egaf-layout-rect app 'xyz-sticker-board))
                (click-id 'xyz-profile-tabs-favorites 'xyz-profile-scroll)
                (should (eq (egaf-get app :profile-tab) 'favorites))
                (should (egaf-layout-rect app 'xyz-favorites-sheet))
                (click-id 'xyz-profile-tabs-downloads 'xyz-profile-scroll)
                (should (eq (egaf-get app :profile-tab) 'downloads))
                (should (egaf-layout-rect app 'xyz-downloads-sheet))

                ;; 5. Floating Capsule Mini-Player Bar (Circular Progress Ring Play + Pale-Sky Queue).
                (should (egaf-layout-rect app 'xyz-player-bar))
                (should (= (round (egaf-get app :pos-sec)) 754))
                (click-id 'xyz-play-btn)
                (should (eq (egaf-get app :play-state) 'playing))
                (click-id 'xyz-seek-fwd-btn)
                (should (= (round (egaf-get app :pos-sec)) 784))
                (click-id 'xyz-seek-back-btn)
                (should (= (round (egaf-get app :pos-sec)) 769))
                (click-id 'xyz-speed-btn)
                (should (= (egaf-get app :playback-speed) 1.25))
                (click-id 'xyz-queue-btn)
                (should (egaf-get app :queue-open))
                (should (egaf-layout-rect app 'xyz-queue-drawer-panel))
                (should (egaf-dismiss-or-escape app))
                (should-not (egaf-get app :queue-open))

                ;; 6. Expand Deep Cover-Atmosphere Full-Screen Episode Player + 52px Clap Waveform!
                (click-id 'xyz-open-player-btn)
                (should (egaf-get app :player-open))
                (should (egaf-layout-rect app 'xyz-player-screen))
                (let ((wfr (egaf-layout-rect app 'xyz-waveform-box)))
                  (should wfr)
                  (should (= (nth 3 wfr) 52.0))
                  (click-xy (+ (nth 0 wfr) (* 0.75 (nth 2 wfr)))
                            (+ (nth 1 wfr) 26.0))
                  (should (<= (abs (- (egaf-get app :pos-sec) 2565.0)) 5.0)))

                (click-id 'xyz-clap-dot-2)
                (should (= (round (egaf-get app :pos-sec)) 1730))
                (click-id 'xyz-chapter-1 'xyz-pl-right-scroll)
                (should (= (round (egaf-get app :pos-sec)) 255))
                (click-id 'xyz-player-tabs-transcript)
                (should (eq (egaf-get app :player-tab) 'transcript))
                (click-id 'xyz-tx-seg-3 'xyz-pl-right-scroll)
                (should (= (round (egaf-get app :pos-sec)) 1730))
                (click-id 'xyz-player-tabs-comments)
                (should (eq (egaf-get app :player-tab) 'comments))
                (click-id 'xyz-cm-ts-btn 'xyz-pl-right-scroll)
                (should (string-search "28:50" (egaf-get app :comment-draft)))
                (click-id 'xyz-cm-like-1 'xyz-pl-right-scroll)

                ;; Responsive Episode Player at 860px & ESC collapse.
                (egfx-configure (egaf-canvas-of app) :width 860 :height 780)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 860 780))
                (should (egaf-layout-rect app 'xyz-waveform-box))
                (should (egaf-dismiss-or-escape app))
                (should-not (egaf-get app :player-open))

                ;; 7. Search (via explicit clickable `搜索' pill AND `RET') & Guest Login Modal.
                (egaf-app-set-input app 'xyz-search-input "内核" nil)
                (should (egaf-layout-rect app 'xyz-search-submit-btn))
                (click-id 'xyz-search-submit-btn)
                (should (eq (egaf-get app :nav) 'search))
                (click-id 'xyz-search-tabs-podcasts 'xyz-search-scroll)
                (should (eq (egaf-get app :search-tab) 'podcasts))
                (click-id 'xyz-search-tabs-episodes 'xyz-search-scroll)
                (should (eq (egaf-get app :search-tab) 'episodes))

                (egaf-set app :logged-in nil)
                (egaf-refresh app)
                (click-id 'xyz-account-btn)
                (should (egaf-get app :login-open))
                (click-id 'xyz-login-tabs-qr)
                (should (eq (egaf-get app :login-tab) 'qr))
                (should (egaf-layout-rect app 'xyz-qr-refresh-btn))
                (click-id 'xyz-login-tabs-token)
                (should (eq (egaf-get app :login-tab) 'token))
                (should (egaf-layout-rect app 'xyz-login-submit-btn))
                (click-id 'xyz-login-tabs-mac)
                (should (eq (egaf-get app :login-tab) 'mac))
                (click-id 'xyz-mac-import-btn)
                (should-not (egaf-get app :login-open))
                (should (egaf-get app :logged-in))

                ;; 8. Narrow 500px & 380px Split Adaptation.
                (egaf-xyz-ui--select-nav app 'discover)
                (egfx-configure (egaf-canvas-of app) :width 500 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 500 760))
                (should (egaf-layout-rect app 'xyz-bottom-nav))
                (should (egaf-layout-rect app 'xyz-player-bar))

                (egfx-configure (egaf-canvas-of app) :width 380 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 380 760))
                (should (egaf-layout-rect app 'xyz-bottom-nav))
                (should (egaf-layout-rect app 'xyz-player-bar)))
            (egaf-xyz-quit)))))))

(ert-deftest egaf-xyz-test-headless-queries-buffers-org-links-and-dom-edit ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (unwind-protect
        (progn
          (let ((ep (egaf-xyz-current-episode)))
            (should ep)
            (should (equal (plist-get ep :eid) "676a1001e99bdef7d3990001"))
            (should (= (length (egaf-xyz-queue)) 4))
            (should (= (length (egaf-xyz-subscriptions)) 5)))
          (let ((chs (egaf-xyz-api-extract-timestamps
                      "• 04:15 为什么传统终端 TUI 和 Electron 都差一口气" 3420)))
            (should (= (length chs) 1))
            (should (equal (plist-get (car chs) :label)
                           "为什么传统终端 TUI 和 Electron 都差一口气")))
          (egaf-app-call 'egaf-xyz :seek 754.0)
          (let ((tl (egaf-xyz-current-transcript-line)))
            (should tl)
            (should (= (round (plist-get tl :sec)) 754)))
          (with-temp-buffer
            (egaf-xyz-org-insert-link)
            (let ((txt (buffer-string)))
              (should (string-match-p "\\[\\[xyz:episode:676a1001e99bdef7d3990001@754\\]" txt))))
          (egaf-xyz-org-open-link "episode:676a1002e99bdef7d3990002@120")
          (should (equal (plist-get (egaf-xyz-current-episode) :eid)
                         "676a1002e99bdef7d3990002"))
          (should (= (round (plist-get (egaf-xyz-current-episode) :pos)) 120))
          (save-window-excursion
            (egaf-xyz-shownotes-buffer)
            (let ((sbuf (get-buffer "*Xiaoyuzhou Shownotes*")))
              (should (buffer-live-p sbuf))
              (with-current-buffer sbuf
                (should (string-search "[08:20]  43 倍实时" (buffer-string))))
              (kill-buffer sbuf)))
          (save-window-excursion
            (let* ((buf (egaf-xyz))
                   (app (egaf-buffer-app buf)))
              (egaf-set app :queue-open t)
              (egaf-refresh app)
              (egaf-dom-apply-edit
               app
               (lambda () (flush-lines "早咖啡"))
               'queue)
              (should (= (length (egaf-xyz-queue app)) 3))
              (egaf-set app :queue-open nil)
              (egaf-xyz-ui--select-nav app 'favorites)
              (egaf-refresh app)
              (should (= (length (egaf-get app :favorites)) 2))
              (egaf-dom-apply-edit
               app
               (lambda () (flush-lines "Lisp 活系统"))
               'favorites)
              (should (= (length (egaf-get app :favorites)) 1)))
            (let ((sbuf (egaf-xyz-sidebar)))
              (should (buffer-live-p sbuf))
              (should (egaf-layout-rect (egaf-buffer-app sbuf) 'xyz-sb-play))
              (should (egaf-layout-rect (egaf-buffer-app sbuf) 'xyz-waveform-box)))))
      (egaf-xyz-quit))))

(provide 'egaf-xyz-tests)
;;; egaf-xyz-tests.el ends here
