;;; egaf-ncm-tests.el --- Headless ERT acceptance tests for egaf-ncm -*- lexical-binding: t; -*-

;;; Commentary:
;; Verifies real mouse-click navigation, featured tabs, podcast view, playlist
;; detail song table, bottom player transport, right queue drawer + ESC,
;; full-screen black vinyl lyrics overlay, theme cycling, and 500px split-window
;; collapse for `egaf-ncm'.

;;; Code:

(require 'ert)
(require 'egaf)
(require 'egaf-ncm)

(defun egaf-ncm-test--click (app id &optional fx)
  "Dispatch real pointer-down + pointer-up click at widget ID in APP."
  (let* ((cv (egaf-canvas-of app))
         (r (egaf-layout-rect app id)))
    (should r)
    (let ((x (+ (nth 0 r) (* (or fx 0.5) (nth 2 r))))
          (y (+ (nth 1 r) (* (or fx 0.5) (nth 3 r)))))
      (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y))
      (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x x :y y :clicks 1)))))

(ert-deftest egaf-ncm-test-lrc-parser-and-formatters ()
  (let ((lines (egaf-ncm-api-parse-lrc
                "[00:00.00] 作词 : 黄家惠\n[00:31.38]我是一朵半开的花\n[00:51.29]娇嫩的花瓣")))
    (should (= (length lines) 3))
    (should (equal (cdr (nth 1 lines)) "我是一朵半开的花"))
    (should (= (egaf-ncm-api-active-lyric-index lines 0.5) 0))
    (should (= (egaf-ncm-api-active-lyric-index lines 35.0) 1))
    (should (= (egaf-ncm-api-active-lyric-index lines 60.0) 2)))
  (should (equal (egaf-ncm-api-format-count 2549000) "254.9万"))
  (should (equal (egaf-ncm-api-format-ms 288026) "04:48"))
  (should (string-suffix-p "?param=300y300"
                           (egaf-ncm-api-thumb "http://p1.music.126.net/a.jpg" 300 300))))

(ert-deftest egaf-ncm-test-full-interaction-and-responsive-layout ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (buffer-live-p buf))
              (should (egaf-live-p app))
              ;; 1. Home mounted with full 204px sidebar and real mock data.
              (should (eq (egaf-get app :nav) 'home))
              (should (= (nth 2 (egaf-layout-rect app 'ncm-sidebar)) 204.0))
              (should (egaf-layout-rect app 'ncm-home-banner))
              (should (egaf-layout-rect app 'ncm-pl-card-0))
              ;; 2. Mouse click sidebar -> 精选 + click 排行榜 tab.
              (egaf-ncm-test--click app 'ncm-sidebar-featured)
              (should (eq (egaf-get app :nav) 'featured))
              (egaf-ncm-test--click app 'ncm-featured-tabs-charts)
              (should (eq (egaf-get app :featured-tab) 'charts))
              (egaf-ncm-test--click app 'ncm-featured-tabs-artists)
              (should (eq (egaf-get app :featured-tab) 'artists))
              ;; 3. Mouse click sidebar -> 播客 (FM channel switch), 漫游, 本地与下载.
              (egaf-ncm-test--click app 'ncm-sidebar-podcast)
              (should (eq (egaf-get app :nav) 'podcast))
              (egaf-ncm-test--click app 'ncm-pod-fm-ch-0)
              (should (= (egaf-get app :pod-fm-idx) 0))
              (egaf-ncm-test--click app 'ncm-sidebar-fm)
              (should (eq (egaf-get app :nav) 'fm))
              (egaf-ncm-test--click app 'ncm-sidebar-downloads)
              (should (eq (egaf-get app :nav) 'downloads))
              (should (egaf-layout-rect app 'ncm-song-table))
              (should (egaf-layout-rect app 'ncm-open-dl-dir-btn))
              (should (egaf-layout-rect app 'ncm-refresh-dl-btn))
              ;; 4. Back button pops navigation history cleanly.
              (egaf-ncm-test--click app 'ncm-back-btn)
              (should (eq (egaf-get app :nav) 'fm))
              ;; 5. Bottom player bar: play/pause toggle + next track + quality picker.
              (egaf-ncm-test--click app 'ncm-play-btn)
              (should (eq (egaf-get app :play-state) 'playing))
              (let ((first-id (plist-get (egaf-get app :current-song) :id)))
                (egaf-ncm-test--click app 'ncm-next-btn)
                (should-not (equal first-id (plist-get (egaf-get app :current-song) :id))))
              (egaf-ncm-test--click app 'ncm-quality-btn)
              (should (memq :popup (plist-get (egaf-app-stats app) :overlays)))
              (should (egaf-dismiss-or-escape app))
              ;; 6. Click queue icon -> flush right drawer opens; ESC dismisses it!
              (egaf-ncm-test--click app 'ncm-queue-btn)
              (should (egaf-get app :queue-open))
              (should (egaf-layout-rect app 'ncm-queue-drawer-panel))
              (should (egaf-dismiss-or-escape app))
              (should-not (egaf-get app :queue-open))
              ;; 7. Click vinyl disc -> full-screen lyrics; pure mode toggle; queue drawer stacks ABOVE lyrics!
              (egaf-ncm-test--click app 'ncm-vinyl-btn)
              (should (egaf-get app :lyrics-open))
              (should (egaf-layout-rect app 'ncm-lyrics-root))
              (egaf-ncm-test--click app 'ncm-lyrics-mode-btn)
              (should (eq (egaf-get app :lyrics-mode) 'pure))
              (egaf-ncm-test--click app 'ncm-lrc-queue-btn)
              (should (egaf-get app :queue-open))
              (should (egaf-layout-rect app 'ncm-queue-drawer-panel))
              ;; First ESC dismisses the top-most Queue Drawer while keeping Lyrics open!
              (should (egaf-dismiss-or-escape app))
              (should-not (egaf-get app :queue-open))
              (should (egaf-get app :lyrics-open))
              ;; Second ESC closes Lyrics!
              (should (egaf-dismiss-or-escape app))
              (should-not (egaf-get app :lyrics-open))
              ;; 8. Login Modal: auto-focuses phone input, digit keys type into phone without triggering shortcuts, QR & Cookie tabs work!
              (egaf-ncm-test--click app 'ncm-account-btn)
              (should (egaf-get app :login-open))
              (should (eq (plist-get (egaf-app-stats app) :focused) 'ncm-phone-ed))
              (set-window-buffer (selected-window) buf)
              (let ((nav-before (egaf-get app :nav)))
                (execute-kbd-macro (kbd "1 3 8 0 0 1 3 8 0 0 0"))
                (should (equal (egaf-get app :login-phone) "13800138000"))
                (should (eq (egaf-get app :nav) nav-before)))
              (egaf-ncm-test--click app 'ncm-login-tabs-qr)
              (should (eq (egaf-get app :login-tab) 'qr))
              (should (egaf-layout-rect app 'ncm-qr-refresh-btn))
              (egaf-ncm-test--click app 'ncm-login-tabs-cookie)
              (should (eq (egaf-get app :login-tab) 'cookie))
              (should (eq (plist-get (egaf-app-stats app) :focused) 'ncm-cookie-ed))
              (should (egaf-layout-rect app 'ncm-login-submit-btn))
              (egaf-ncm-test--click app 'ncm-login-cancel-btn)
              (should-not (egaf-get app :login-open))
              ;;Standalone worker path & state dir have zero Pi coupling.
              (should (file-readable-p (egaf-ncm-api--worker-path)))
              (should-not (string-search ".pi" (egaf-ncm-api--local-dir)))
              ;; 9. Search view supports 3 tabs (单曲 / 歌单 / 歌手).
              (egaf-ncm-api-search (egaf-untracked (egaf-get app :client)) app "测试")
              (egaf-set app :nav 'search)
              (egaf-ncm-test--click app 'ncm-search-tabs-artists)
              (should (eq (egaf-get app :search-tab) 'artists))
              (egaf-ncm-test--click app 'ncm-search-tabs-playlists)
              (should (eq (egaf-get app :search-tab) 'playlists))
              ;; 10. Default theme follows Emacs (`emacs'); click cycles emacs -> light -> dark -> emacs.
              (should (eq (egaf-get app :theme) 'emacs))
              (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))
              (egaf-ncm-test--click app 'ncm-theme-btn)
              (should (eq (egaf-get app :theme) 'netease-light))
              (egaf-ncm-test--click app 'ncm-theme-btn)
              (should (eq (egaf-get app :theme) 'netease-dark))
              (egaf-ncm-test--click app 'ncm-theme-btn)
              (should (eq (egaf-get app :theme) 'emacs))
              ;; 10b. Quick Appearance Popover (`ncm-appearance-btn') switches
              ;;      typography live without resetting theme, and `,` / `[⚙]'
              ;;      opens the dedicated 4-section Preferences page!
              (should (eq (egaf-get app :font-preset) 'wenkai))
              (egaf-ncm-test--click app 'ncm-appearance-btn)
              (should (egaf-layout-rect app 'egaf-appearance-popover))
              (egaf-ncm-test--click app 'egaf-app-typo-opt-source-serif)
              (should (eq (egaf-get app :font-preset) 'source-serif))
              (should (string-search "Charter"
                                     (or (egaf-style-get (egaf-style app) :font-sans) "")))
              (should (egaf-dismiss-or-escape app))
              (egaf-ncm-test--click app 'ncm-settings-btn)
              (should (eq (egaf-get app :nav) 'settings))
              (should (egaf-layout-rect app 'ncm-settings-view))
              (should (egaf-layout-rect app 'ncm-sec-appearance))
              (should (egaf-layout-rect app 'ncm-sec-audio))
              (should (egaf-dismiss-or-escape app))
              (should-not (eq (egaf-get app :nav) 'settings))
              ;; 11. Tablet 640px collapses sidebar to 60px rail; mobile 360px hides sidebar & shows bottom nav.
              (egaf-ncm-test--click app 'ncm-sidebar-home)
              (egfx-configure (egaf-canvas-of app) :width 640 :height 760)
              (should (= (nth 2 (egaf-layout-rect app 'ncm-sidebar)) 60.0))
              (should-not (egaf-layout-rect app 'ncm-bottom-nav))
              (egfx-configure (egaf-canvas-of app) :width 360 :height 760)
              (should-not (egaf-layout-rect app 'ncm-sidebar))
              (should (egaf-layout-rect app 'ncm-bottom-nav))
              (should (egaf-layout-rect app 'ncm-player-bar))
              ;; Mobile drawer opens via menu button and navigates cleanly.
              (egaf-ncm-test--click app 'ncm-mobile-menu-btn)
              (should (egaf-get app :mobile-nav-open))
              (should (egaf-layout-rect app 'ncm-mobile-drawer-panel))
              (egaf-ncm-test--click app 'ncm-mnav-featured)
              (should-not (egaf-get app :mobile-nav-open))
              (should (eq (egaf-get app :nav) 'featured))
              ;; Bottom nav switches views via real clicks.
              (egaf-ncm-test--click app 'ncm-bottom-nav-podcast)
              (should (eq (egaf-get app :nav) 'podcast)))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(defun egaf-ncm-test--rects-overlap-p (r1 r2)
  "Return non-nil when rects R1 and R2 `(X Y W H)' overlap by more than 1px."
  (let* ((x1 (nth 0 r1)) (y1 (nth 1 r1)) (w1 (nth 2 r1)) (h1 (nth 3 r1))
         (x2 (nth 0 r2)) (y2 (nth 1 r2)) (w2 (nth 2 r2)) (h2 (nth 3 r2))
         (ox (- (min (+ x1 w1) (+ x2 w2)) (max x1 x2)))
         (oy (- (min (+ y1 h1) (+ y2 h2)) (max y1 y2))))
    (and (> ox 1.0) (> oy 1.0))))

(defun egaf-ncm-test--assert-no-overlap (app ids vw)
  "Assert every widget in IDS has valid geometry inside [0, VW] and zero overlaps."
  (let ((rects nil))
    (dolist (id ids)
      (let ((r (egaf-layout-rect app id)))
        (should r)
        (should (>= (nth 0 r) -1.0))
        (should (<= (+ (nth 0 r) (nth 2 r)) (+ (float vw) 1.5)))
        (should (>= (nth 2 r) 16.0))
        (should (>= (nth 3 r) 16.0))
        (dolist (prev rects)
          (should-not (egaf-ncm-test--rects-overlap-p (cdr prev) r)))
        (push (cons id r) rects)))))

(ert-deftest egaf-ncm-test-multi-width-zero-overlap-and-post-resize-clicks ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf)))
             (cv (and app (egaf-canvas-of app))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              ;; Audit Header & Player Bar across 340, 420, 560, 760, 1280 widths.
              (dolist (vw '(340 420 560 760 1280))
                (egfx-configure cv :width vw :height 760)
                (egaf-ncm-test--assert-no-overlap
                 app
                 (if (< vw 540)
                     '(ncm-mobile-menu-btn ncm-search ncm-account-btn
                                           ncm-appearance-btn ncm-theme-btn
                                           ncm-settings-btn)
                   '(ncm-back-btn ncm-forward-btn ncm-search ncm-account-btn
                                  ncm-appearance-btn ncm-theme-btn
                                  ncm-settings-btn))
                 vw)
                (egaf-ncm-test--assert-no-overlap
                 app
                 (cond ((< vw 540) '(ncm-vinyl-btn ncm-play-btn ncm-next-btn ncm-queue-btn))
                       ((< vw 900) '(ncm-vinyl-btn ncm-prev-btn ncm-play-btn ncm-next-btn ncm-lyric-btn ncm-queue-btn))
                       (t '(ncm-vinyl-btn ncm-like-btn ncm-prev-btn ncm-play-btn ncm-next-btn
                                          ncm-repeat-btn ncm-speed-btn ncm-quality-btn
                                          ncm-comment-btn ncm-lyric-btn ncm-queue-btn)))
                 vw))
              ;; Audit Full-Screen Lyrics Overlay across mobile/tablet/desktop widths:
              ;; ZERO overlaps between quality pill, queue button, mute button, transport!
              (egaf-set app :lyrics-open t)
              (dolist (vw '(340 360 420 560 760 1280))
                (egfx-configure cv :width vw :height 760)
                (egaf-ncm-test--assert-no-overlap
                 app '(ncm-lyrics-close ncm-lyrics-mode-btn) vw)
                (egaf-ncm-test--assert-no-overlap
                 app '(ncm-lrc-like-btn ncm-lrc-prev-btn ncm-lrc-play-btn
                                        ncm-lrc-next-btn ncm-lrc-repeat-btn
                                        ncm-lrc-quality-btn ncm-lrc-queue-btn ncm-lrc-mute-btn)
                 vw)
                ;; Immediately after resize, every control responds to real click on first try!
                (let ((mode-before (egaf-get app :lyrics-mode)))
                  (egaf-ncm-test--click app 'ncm-lyrics-mode-btn)
                  (should-not (eq (egaf-get app :lyrics-mode) mode-before)))
                (egaf-ncm-test--click app 'ncm-lrc-quality-btn)
                (should (memq :popup (plist-get (egaf-app-stats app) :overlays)))
                (should (egaf-dismiss-or-escape app)))
              ;; Verify tooltip + toast overlays never block Play/Pause or control clicks,
              ;; and toggle-play advances ctrl-gen + poll-hold-until to prevent status bounce!
              (egaf-set app :lyrics-open nil)
              (egfx-configure cv :width 1280 :height 820)
              (egaf-ncm-api-notify app "正在播放：测试曲目" 'info 2.5)
              (egaf-refresh app)
              (let* ((cl (egaf-untracked (egaf-get app :client)))
                     (g0 (egaf-ncm-client-ctrl-gen cl)))
                (egaf-ncm-test--click app 'ncm-play-btn)
                (should (eq (egaf-get app :play-state) 'playing))
                (should (> (egaf-ncm-client-ctrl-gen cl) g0))
                (should (> (egaf-ncm-client-poll-hold-until cl) (float-time)))
                (let ((g1 (egaf-ncm-client-ctrl-gen cl)))
                  (egaf-ncm-test--click app 'ncm-play-btn)
                  (should (eq (egaf-get app :play-state) 'paused))
                  (should (> (egaf-ncm-client-ctrl-gen cl) g1)))))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-vinyl-slider-preview-table-keys-and-media-shortcuts ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf)))
             (cv (and app (egaf-canvas-of app))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure cv :width 1280 :height 820)
              ;; 1. Navigate to Liked Songs and drive table via j/k/RET!
              (egaf-ncm-test--click app 'ncm-sidebar-liked)
              (should (eq (egaf-get app :nav) 'liked))
              (let ((songs (plist-get (egaf-get app :detail) :songs)))
                (should (>= (length songs) 2))
                (should (egaf-dispatch-key app "j"))
                (should (equal (egaf-get app :selected-song-id) (plist-get (nth 0 songs) :id)))
                (should (egaf-dispatch-key app "j"))
                (should (equal (egaf-get app :selected-song-id) (plist-get (nth 1 songs) :id)))
                (should (egaf-dispatch-key app "RET"))
                (should (equal (plist-get (egaf-get app :current-song) :id)
                               (plist-get (nth 1 songs) :id)))
                (should (eq (egaf-get app :play-state) 'playing)))
              ;; 2. Native Emacs cursor motion (`<right>`/`<left>`/`<down>`/`<up>`)
              ;;    vs media shortcuts (`]` +5s, `[` -5s, `=` +5 vol, `-` -5 vol, `u` queue, `q` dismiss).
              (with-current-buffer buf
                (let ((p0 (point)))
                  (should (egaf-dispatch-key app "<right>"))
                  (should (= (point) (1+ p0)))
                  (should (egaf-dispatch-key app "<left>"))
                  (should (= (point) p0))
                  (should (egaf-dispatch-key app "<down>"))
                  (should (> (line-number-at-pos) (line-number-at-pos p0)))
                  (should (egaf-dispatch-key app "<up>"))
                  (should (= (line-number-at-pos) (line-number-at-pos p0)))))
              (egaf-set app :pos-sec 30.0)
              (egaf-set app :volume 70.0)
              (should (egaf-dispatch-key app "]"))
              (should (= (round (egaf-get app :pos-sec)) 35))
              (should (egaf-dispatch-key app "["))
              (should (= (round (egaf-get app :pos-sec)) 30))
              (should (egaf-dispatch-key app "="))
              (should (= (round (egaf-get app :volume)) 75))
              (should (egaf-dispatch-key app "-"))
              (should (= (round (egaf-get app :volume)) 70))
              (should (egaf-dispatch-key app "u"))
              (should (egaf-get app :queue-open))
              (should (egaf-dispatch-key app "q"))
              (should-not (egaf-get app :queue-open))
              ;; Pure `'emacs' theme palette: OKLCH-derived `:surface-chrome' & theme `:accent'
              (let ((em-pal (egaf-ncm-ui-palette 'emacs))
                    (dk-pal (egaf-ncm-ui-palette 'netease-dark)))
                (should (eq em-pal 'emacs))
                (should (equal (plist-get dk-pal :accent) "#FC3D49"))
                (should (equal (plist-get dk-pal :surface-chrome) "#181822")))
              ;; 3. Seek slider hover displays floating time preview bubble.
              (let* ((sr (egaf-layout-rect app 'ncm-seek-slider))
                     (mx (+ (nth 0 sr) (* 0.5 (nth 2 sr))))
                     (my (+ (nth 1 sr) (* 0.5 (nth 3 sr)))))
                (should sr)
                (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil :x mx :y my))
                (should (egaf-layout-rect app 'ncm-seek-slider-preview))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-leave :x -10.0 :y -10.0))
                (should-not (egaf-layout-rect app 'ncm-seek-slider-preview)))
              ;; 4. Full-screen lyrics overlay mounts isolated vinyl turntable component.
              (should (egaf-dispatch-key app "l"))
              (should (egaf-get app :lyrics-open))
              (should (egaf-layout-rect app 'ncm-vinyl-turntable))
              (should (egaf-layout-rect app 'ncm-vinyl-cover)))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-batch2-and-batch3-features ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf)))
             (cv (and app (egaf-canvas-of app)))
             (cl (and app (egaf-untracked (egaf-get app :client)))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure cv :width 1280 :height 820)
              ;; 1. Daily Recommendations + My Collections + Back & Forward history!
              (egaf-ncm-test--click app 'ncm-sidebar-daily)
              (should (eq (egaf-get app :nav) 'daily))
              (should (>= (length (plist-get (egaf-get app :detail) :songs)) 5))
              (egaf-ncm-test--click app 'ncm-sidebar-collections)
              (should (eq (egaf-get app :nav) 'collections))
              (should (>= (length (egaf-get app :my-albums)) 3))
              (should (>= (length (egaf-get app :my-artists)) 4))
              ;; Open album from My Collections -> Back -> Forward restores album!
              (egaf-ncm-test--click app 'ncm-myalb-card-0)
              (should (eq (egaf-get app :nav) 'detail))
              (should (eq (plist-get (egaf-get app :detail) :kind) 'album))
              (egaf-ncm-test--click app 'ncm-back-btn)
              (should (eq (egaf-get app :nav) 'collections))
              (egaf-ncm-test--click app 'ncm-forward-btn)
              (should (eq (egaf-get app :nav) 'detail))
              (should (eq (plist-get (egaf-get app :detail) :kind) 'album))
              ;; Open Artist from My Collections -> switch to 专辑 tab!
              (egaf-ncm-test--click app 'ncm-back-btn)
              (egaf-ncm-test--click app 'ncm-collections-tabs-artists)
              (should (eq (egaf-get app :collections-tab) 'artists))
              (egaf-ncm-test--click app 'ncm-myart-card-0)
              (should (eq (plist-get (egaf-get app :detail) :kind) 'artist))
              (egaf-ncm-test--click app 'ncm-detail-tabs-albums)
              (should (eq (egaf-get app :detail-tab) 'albums))
              (should (egaf-layout-rect app 'ncm-artalb-card-0))
              ;; 2. Search popover (hot searches + history + autocomplete) & 专辑 search tab!
              (egaf-focus app 'ncm-search-input)
              (should (egaf-get app :search-popover-open))
              (should (egaf-layout-rect app 'ncm-search-popover))
              (egaf-ncm-test--click app 'ncm-hot-term-1)
              (should-not (egaf-get app :search-popover-open))
              (should (eq (egaf-get app :nav) 'search))
              (should (member "周杰伦" (egaf-get app :search-history)))
              (egaf-ncm-test--click app 'ncm-search-tabs-albums)
              (should (eq (egaf-get app :search-tab) 'albums))
              (should (egaf-layout-rect app 'ncm-srchalb-card-0))
              ;; 3. Playlist management: Create Playlist modal & Collect-to-Playlist modal!
              (let ((pl-cnt (length (egaf-get app :my-playlists))))
                (egaf-ncm-test--click app 'ncm-create-pl-btn)
                (should (egaf-get app :create-pl-open))
                (egaf-set app :create-pl-name "测试新建歌单")
                (egaf-ncm-test--click app 'ncm-create-pl-submit)
                (should-not (egaf-get app :create-pl-open))
                (should (= (length (egaf-get app :my-playlists)) (1+ pl-cnt))))
              (egaf-set app :collect-song (car (egaf-get app :queue)))
              (should (egaf-layout-rect app 'ncm-collect-pl-0))
              (egaf-ncm-test--click app 'ncm-collect-pl-0)
              (should-not (egaf-get app :collect-song))
              ;; 4. Comments Drawer (`c` shortcut): renders hot + latest, like toggle, post comment, ESC closes!
              (should (egaf-dispatch-key app "c"))
              (should (egaf-get app :comments-open))
              (should (egaf-layout-rect app 'ncm-comments-drawer-panel))
              (should (>= (length (egaf-get app :comments-hot)) 2))
              (let* ((c0 (car (egaf-get app :comments-hot)))
                     (cnt0 (plist-get c0 :liked-count)))
                (egaf-ncm-test--click app (intern (format "ncm-cmt-like-%s" (plist-get c0 :id))))
                (should (= (plist-get (car (egaf-get app :comments-hot)) :liked-count) (1+ cnt0))))
              (let ((lcnt0 (length (egaf-get app :comments-list))))
                (egaf-set app :comment-draft "这是一条测试乐评")
                (egaf-ncm-test--click app 'ncm-comment-send-btn)
                (should (= (length (egaf-get app :comments-list)) (1+ lcnt0)))
                (should (equal (egaf-get app :comment-draft) "")))
              (should (egaf-dismiss-or-escape app))
              (should-not (egaf-get app :comments-open))
              ;; 5. Queue Drawer drag-to-reorder + Play Next (插播下一首)!
              (let ((orig-ids (mapcar (lambda (s) (plist-get s :id)) (egaf-get app :queue))))
                (egaf-ncm-test--click app 'ncm-queue-btn)
                (should (egaf-get app :queue-open))
                (let* ((r0 (egaf-layout-rect app 'ncm-q-reorder-row-0))
                       (x (+ (nth 0 r0) 40.0))
                       (y0 (+ (nth 1 r0) 24.0)))
                  (should r0)
                  (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y0))
                  (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button 'left :x x :y (+ y0 104.0)))
                  (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x x :y (+ y0 104.0)))
                  (let ((new-ids (mapcar (lambda (s) (plist-get s :id)) (egaf-get app :queue))))
                    (should (equal (nth 2 new-ids) (nth 0 orig-ids)))))
                (should (egaf-dismiss-or-escape app)))
              (let ((extra-song (list :id 777888 :name "插播测试曲" :artist "歌手X" :ms 180000 :duration-str "03:00")))
                (egaf-ncm-api-queue-play-next cl app extra-song)
                (let* ((q (egaf-get app :queue))
                       (cur-id (plist-get (egaf-get app :current-song) :id))
                       (cur-i (cl-position cur-id q :key (lambda (s) (plist-get s :id)))))
                  (should (equal (plist-get (nth (1+ cur-i) q) :id) 777888))))
              ;; 6. Playback speed + Sleep timer + Private FM auto-refill!
              (egaf-ncm-api-set-speed cl app 1.25)
              (should (= (egaf-get app :playback-speed) 1.25))
              (egaf-ncm-api-set-sleep cl app 'after-track)
              (should (eq (egaf-get app :sleep-mode) 'after-track))
              (egaf-ncm-api-set-sleep cl app 15)
              (should (= (plist-get (egaf-get app :sleep-mode) :mins) 15))
              (egaf-ncm-api-set-sleep cl app nil)
              (should-not (egaf-get app :sleep-mode))
              (egaf-ncm-test--click app 'ncm-sidebar-fm)
              (let ((fm0 (length (egaf-get app :fm-songs))))
                (egaf-ncm-api-fm-ensure-more cl app (- fm0 1))
                (should (> (length (egaf-get app :fm-songs)) fm0))))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-batch4-perf-and-all-remaining-features ()
  "Verify 0 root renders on `:pos-sec' tick, 308px bottom-nav centering,
Emacs ecosystem modes/org/commands, EQ presets, multi-select batch actions,
playlist edit, artist bio/follow, subscribed podcasts, comment reply,
6-tab search + pagination, romaji/YRC/offset/copy lyrics, rank, and logout."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((root-calls 0)
             (root-adv (lambda (&rest _) (setq root-calls (1+ root-calls))))
             (buf nil)
             (app nil))
        (advice-add 'egaf-ncm-ui-render :before root-adv)
        (unwind-protect
            (progn
              (setq buf (egaf-ncm)
                    app (and buf (egaf-buffer-app buf)))
              (let ((cl (egaf-untracked (egaf-get app :client))))
                ;; 1. Zero root renders on `:pos-sec' ticks on both Home and Lyrics!
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
                (let ((b0 root-calls))
                  (dotimes (i 8) (egaf-set app :pos-sec (+ 5.0 (* i 0.5))))
                  (should (= root-calls b0)))
                (egaf-set app :lyrics-open t)
                (let ((b1 root-calls))
                  (dotimes (i 8) (egaf-set app :pos-sec (+ 10.0 (* i 0.5))))
                  (should (= root-calls b1)))
                ;; 2. Lyrics YRC parser, Romaji toggle, Offset ±0.5s, Copy lyrics!
                (let ((yrc (egaf-ncm-api-parse-yrc
                            "[5000,6000](5000,1500,0)我是(6500,1500,0)一朵(8000,3000,0)半开的花")))
                  (should (= (length yrc) 1))
                  (should (= (length (nth 2 (car yrc))) 3)))
                (egaf-ncm-api-load-lyric cl app 441491828)
                (should (consp (egaf-get app :lyric-roma)))
                (should (consp (egaf-get app :lyric-yrc)))
                (egaf-ncm-test--click app 'ncm-lrc-roma-btn)
                (should (egaf-get app :show-lyric-roma))
                (egaf-ncm-test--click app 'ncm-lrc-off-plus)
                (should (= (egaf-get app :lyric-offset) 0.5))
                (egaf-ncm-test--click app 'ncm-lrc-off-minus)
                (should (= (egaf-get app :lyric-offset) 0.0))
                (egaf-ncm-test--click app 'ncm-lrc-copy-btn)
                (should (string-match-p "半开的花" (car kill-ring)))
                (egaf-set app :lyrics-open nil)
                ;; 3. Exact 308px bottom-nav centering symmetry!
                (egfx-configure (egaf-canvas-of app) :width 308 :height 762)
                (cl-labels ((find-id (lb id)
                              (cond ((null lb) nil)
                                    ((eq (egaf-lbox-id lb) id) lb)
                                    (t (cl-some (lambda (c) (find-id c id))
                                                (egaf-lbox-children lb))))))
                  (let ((lb (find-id (egaf-app-lbox app) 'ncm-bottom-nav-liked)))
                    (should lb)
                    (should (> (egaf-lbox-w lb) 50.0))
                    (dolist (ch (egaf-lbox-children lb))
                      (let ((lg (egaf-lbox-x ch))
                            (rg (- (egaf-lbox-w lb) (+ (egaf-lbox-x ch) (egaf-lbox-w ch)))))
                        (should (< (abs (- lg rg)) 0.5))))))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
                ;; 4. Batch 4 Emacs Ecosystem: mode-line lyrics, org link, global cmds!
                (egaf-set app :play-state 'playing)
                (egaf-set app :pos-sec 6.0)
                (egaf-ncm-mode-line-mode 1)
                (unwind-protect
                    (progn
                      (should (member '(:eval egaf-ncm--mode-line-string) global-mode-string))
                      (should (string-match-p "♪" egaf-ncm--mode-line-string))
                      (should (string-match-p "半开的花" egaf-ncm--mode-line-string)))
                  (egaf-ncm-mode-line-mode -1))
                (should-not (member '(:eval egaf-ncm--mode-line-string) global-mode-string))
                (with-temp-buffer
                  (egaf-ncm-org-insert-link)
                  (should (string-match-p "\\[\\[netease:song:[0-9]+@6\\]" (buffer-string))))
                (egaf-ncm-org-open-link "song:441491828@42")
                (should (equal (plist-get (egaf-get app :current-song) :id) 441491828))
                (should (= (egaf-get app :pos-sec) 42.0))
                (egaf-ncm-play-pause)
                (should (eq (egaf-get app :play-state) 'paused))
                (egaf-ncm-next)
                (should (eq (egaf-get app :play-state) 'playing))
                ;; 5. EQ presets!
                (egaf-ncm-api-set-eq cl app 'rock)
                (should (eq (egaf-get app :eq-preset) 'rock))
                (egaf-ncm-api-set-eq cl app 'flat)
                (should (eq (egaf-get app :eq-preset) 'flat))
                ;; 6. Playlist Rename & Description edit + Multi-select batch actions!
                (egaf-ncm-ui--select-nav app '(pl . 50101))
                (egaf-ncm-test--click app 'ncm-edit-pl-btn)
                (should (egaf-get app :edit-pl-open))
                (egaf-set app :edit-pl-name "深夜编码精选 v2")
                (egaf-set app :edit-pl-desc "专注写代码")
                (egaf-ncm-test--click app 'ncm-edit-pl-submit)
                (should-not (egaf-get app :edit-pl-open))
                (should (equal (plist-get (egaf-get app :detail) :title) "深夜编码精选 v2"))
                (egaf-ncm-test--click app 'ncm-multi-toggle-btn)
                (should (egaf-get app :multi-select-on))
                (egaf-ncm-test--click app 'ncm-song-table-chk-0)
                (egaf-ncm-test--click app 'ncm-song-table-chk-1)
                (should (= (length (egaf-get app :selected-song-ids)) 2))
                (let ((q0 (length (egaf-get app :queue))))
                  (egaf-ncm-test--click app 'ncm-batch-queue-btn)
                  (should (= (length (egaf-get app :queue)) (+ q0 2)))
                  (should-not (egaf-get app :multi-select-on)))
                ;; 7. Artist Bio tab + Follow toggle!
                (egaf-ncm-ui--open-artist app (list :id 6452 :name "周杰伦"))
                (egaf-ncm-test--click app 'ncm-detail-tabs-bio)
                (should (eq (egaf-get app :detail-tab) 'bio))
                (should (egaf-get app :artist-desc))
                (egaf-ncm-test--click app 'ncm-follow-artist-btn)
                (should (egaf-get app :artist-followed))
                ;; 8. Collections 3rd tab (`收藏的播客') + Listening Rank (`听歌排行')!
                (egaf-ncm-test--click app 'ncm-sidebar-collections)
                (egaf-ncm-test--click app 'ncm-collections-tabs-podcasts)
                (should (eq (egaf-get app :collections-tab) 'podcasts))
                (should (consp (egaf-get app :my-podcasts)))
                (egaf-ncm-test--click app 'ncm-sidebar-rank)
                (should (eq (egaf-get app :nav) 'rank))
                (should (consp (egaf-get app :rank-week)))
                (egaf-ncm-test--click app 'ncm-rank-tabs-all)
                (should (eq (egaf-get app :rank-tab) 'all))
                (should (consp (egaf-get app :rank-all)))
                ;; 9. Comments reply chip & reply post!
                (egaf-ncm-test--click app 'ncm-comment-btn)
                (let ((c0 (car (egaf-get app :comments-hot))))
                  (egaf-ncm-test--click app (intern (format "ncm-cmt-reply-%s" (plist-get c0 :id))))
                  (should (egaf-get app :comment-reply-target))
                  (should (egaf-layout-rect app 'ncm-cmt-reply-chip))
                  (egaf-set app :comment-draft "深有同感")
                  (egaf-ncm-test--click app 'ncm-comment-send-btn)
                  (should-not (egaf-get app :comment-reply-target))
                  (should (string-match-p "回复 @" (plist-get (car (egaf-get app :comments-list)) :content))))
                (egaf-dismiss-or-escape app)
                ;; 10. Search 6 tabs (`播客` + `歌词`) + pagination + quick-search!
                (egaf-ncm-quick-search "花")
                (should (eq (egaf-get app :nav) 'search))
                (egaf-ncm-test--click app 'ncm-search-tabs-podcasts)
                (should (consp (egaf-get app :search-podcasts)))
                (egaf-ncm-test--click app 'ncm-search-tabs-lyrics)
                (should (consp (egaf-get app :search-lyrics)))
                (let ((sc0 (length (egaf-get app :search-songs))))
                  (egaf-ncm-api-search-more cl app 'songs)
                  (should (= (length (egaf-get app :search-songs)) (1+ sc0))))
                ;; 11. YRC karaoke `egaf-rich-text' spans must contain clean text (no raw hex)!
                (egaf-batch
                  (egaf-set app :lyrics-open t)
                  (egaf-set app :pos-sec 1.1)
                  (egaf-set app :lyric-lines '((0.5 . "理想总在远处")))
                  (egaf-set app :lyric-yrc
                            '((0.5 2.0 ((0.5 0.5 "理") (1.0 0.5 "想") (1.5 0.5 "总在")))))
                  (egaf-set app :lyric-offset 0.0))
                (let* ((ln-lb (car (egaf--lbox-ancestor-chain (egaf-app-lbox app) 'ncm-lrc-ln-0)))
                       (rt-lb (and ln-lb (car (egaf-lbox-children ln-lb))))
                       (spans (and rt-lb (plist-get (egaf-node-props (egaf-lbox-node rt-lb)) :spans))))
                  (should (eq (egaf-node-type (egaf-lbox-node rt-lb)) 'rich-text))
                  (should (= (length spans) 2))
                  (should (equal (plist-get (nth 0 spans) :text) "理"))
                  (should (equal (plist-get (nth 1 spans) :text) "想总在"))
                  (dolist (sp spans)
                    (should-not (string-match-p "#[0-9A-Fa-f]\\{6\\}" (or (plist-get sp :text) "")))))
                (egaf-set app :lyrics-open nil)
                ;; 12. UTF-8 JSON file writer must round-trip Chinese cleanly with 0 warnings!
                (let ((tmp (make-temp-file "egaf-ncm-utf8-" nil ".json")))
                  (unwind-protect
                      (progn
                        (egaf-ncm-api--write-json-file tmp (vector "理想" "阿楚姑娘" "周杰伦"))
                        (should (equal (egaf-ncm-api--read-json-file tmp)
                                       '("理想" "阿楚姑娘" "周杰伦"))))
                    (ignore-errors (delete-file tmp))))
                ;; 13. Local download delete & Logout (mock-safe)!
                (let ((d0 (length (egaf-get app :downloads))))
                  (egaf-ncm-api-delete-download cl app (car (egaf-get app :downloads)))
                  (should (= (length (egaf-get app :downloads)) (1- d0))))
                (egaf-set app :account '(:uid 1 :nickname "测试账号"))
                (egaf-ncm-api-logout cl app)
                (should-not (egaf-get app :account))
                (should-not (egaf-get app :my-playlists))))
          (advice-remove 'egaf-ncm-ui-render root-adv)
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-headless-elisp-api-lyrics-buffer-bookmarks-and-transient ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (track-events nil)
        (lrc-buf nil))
    (save-window-excursion
      (let ((on-track (lambda (s) (push (plist-get s :id) track-events))))
        (add-hook 'egaf-ncm-track-change-hook on-track)
        (unwind-protect
            (progn
              ;; 1. Drive and query `egaf-ncm' completely HEADLESSLY (no GUI canvas)!
              (should-not (egaf-app-find 'egaf-ncm))
              (let ((song0 (egaf-ncm-current-song)))
                (should (egaf-headless-p (egaf-app-find 'egaf-ncm)))
                (should-not (egaf-canvas-of (egaf-app-find 'egaf-ncm)))
                (should (plist-get song0 :id))
                (should (consp (egaf-ncm-queue)))
                (should (consp (egaf-ncm-playlists))))
              (egaf-ncm-play)
              (should (eq (plist-get (egaf-ncm-current-song) :play-state) 'playing))
              (egaf-ncm-seek 13.0)
              (should (equal (plist-get (egaf-ncm-current-lyric) :lyric)
                             "娇嫩的花瓣 还来不及绽放"))
              (should (string-search "娇嫩的花瓣" (egaf-ncm-copy-lyric)))
              (should (string-search "[00:12]" (egaf-ncm-copy-lyric t)))
              (egaf-ncm-set-volume 48)
              (egaf-ncm-set-speed 1.25)
              (egaf-ncm-set-eq 'vocal)
              (egaf-ncm-set-quality "hires")
              (egaf-ncm-set-repeat 'single)
              (egaf-ncm-set-sleep-timer 'after-track)
              (let ((snap (egaf-app-query 'egaf-ncm :current-song)))
                (should (= (round (plist-get snap :volume)) 48))
                (should (= (plist-get snap :speed) 1.25))
                (should (eq (plist-get snap :eq) 'vocal))
                (should (equal (plist-get snap :quality) "hires"))
                (should (eq (plist-get snap :repeat) 'single)))
              (let ((before-like (plist-get (egaf-ncm-current-song) :liked)))
                (egaf-ncm-like-current)
                (should-not (eq (plist-get (egaf-ncm-current-song) :liked) before-like)))
              ;; Direct headless content commands + track-change hook!
              (egaf-ncm-next)
              (should (consp track-events))
              (egaf-ncm-play-song 316109)
              (egaf-ncm-play-playlist "深夜")
              (egaf-ncm-play-daily)
              (egaf-ncm-play-liked)
              (egaf-ncm-play-fm)
              (egaf-ncm-pause)
              (should (eq (plist-get (egaf-ncm-current-song) :play-state) 'paused))
              ;; 2. Native `*NetEase Lyrics*' buffer with `RET' timestamp seek!
              (egaf-ncm-seek 1.0)
              (setq lrc-buf (egaf-ncm-lyrics-buffer))
              (should (buffer-live-p lrc-buf))
              (with-current-buffer lrc-buf
                (goto-char (point-min))
                (should (search-forward "[00:20]" nil t))
                (beginning-of-line)
                (call-interactively (key-binding (kbd "RET"))))
              (should (= (round (plist-get (egaf-ncm-current-song) :pos)) 20))
              ;; 3. Seamless promotion from headless -> live GUI + `egaf-ncm-goto' + bookmarks!
              (let* ((buf (egaf-ncm))
                     (app (egaf-buffer-app buf)))
                (should-not (egaf-headless-p app))
                (should (egaf-canvas-of app))
                (should (eq (egaf-get app :eq-preset) 'vocal))
                (egaf-ncm-goto 'lyrics)
                (should (egaf-get app :lyrics-open))
                (let ((rec (with-current-buffer buf
                             (funcall bookmark-make-record-function))))
                  (should (string-prefix-p "NetEase: ♪" (car rec)))
                  (egaf-ncm-goto 'home)
                  (should-not (egaf-get app :lyrics-open))
                  (egaf-bookmark-jump-handler rec)
                  (should (egaf-get app :lyrics-open)))
                ;; 4. Main buffer keys and `?` (`egaf-ncm-dispatch`) share 1:1 parity:
                ;;    `f' toggles red-heart like, `M' toggles mode-line lyrics,
                ;;    `O' copies Org link safely in read-only `egaf-mode' buffer,
                ;;    `a' is bound to `egaf-ncm-set-quality', and `Q' quits cleanly!
                (with-current-buffer buf
                  (should (eq (key-binding (kbd "?")) 'egaf-ncm-dispatch))
                  (should (eq (key-binding (kbd "a")) 'egaf-ncm-set-quality))
                  (should (eq (key-binding (kbd "M")) 'egaf-ncm-mode-line-mode)))
                (let ((liked0 (plist-get (egaf-ncm-current-song app) :liked)))
                  (should (egaf-dispatch-key app "f"))
                  (should-not (eq (plist-get (egaf-ncm-current-song app) :liked) liked0)))
                (should (egaf-dispatch-key app "M"))
                (should egaf-ncm-mode-line-mode)
                (should (egaf-dispatch-key app "M"))
                (should-not egaf-ncm-mode-line-mode)
                (with-current-buffer buf
                  (egaf-ncm-org-insert-link)
                  (should (string-match-p "\\`\\[\\[netease:song:" (car kill-ring)))))
              (should (commandp 'egaf-ncm-dispatch)))
          (remove-hook 'egaf-ncm-track-change-hook on-track)
          (when (bound-and-true-p egaf-ncm-mode-line-mode)
            (egaf-ncm-mode-line-mode -1))
          (when-let* ((a (egaf-app-find 'egaf-ncm)))
            (let ((b (egaf-app-buffer a)))
              (egaf-unmount a)
              (when (buffer-live-p b) (kill-buffer b))))
          (when (buffer-live-p lrc-buf) (kill-buffer lrc-buf)))))))

(ert-deftest egaf-ncm-test-text-dom-queue-playlist-liked-yank-and-zero-churn ()
  "Verify `egaf-ncm' Text-DOM projection, `flush-lines'/`reverse-region' queue
reconciliation, cross-view `M-w'->`C-y' playlist editing, lyrics seek/offset,
comment posting, and zero buffer text rewrites during `:pos-sec' playback ticks."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (egaf-dom-sync-delay 0.0)
        (egaf-ncm-dom-confirm-destructive nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf)))
             (cl (and app (egaf-untracked (egaf-get app :client)))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              ;; 1. Start playing full 5-song mock queue & sync Text-DOM
              (egaf-ncm-api-play-songs cl app (egaf-ncm-api--mock-songs) 0)
              (egaf-dom-ensure-synced app)
              (should (= (length (egaf-dom-items 'queue app)) 5))
              ;; 2. Zero-churn performance gate: 10 `:pos-sec' playback clock ticks
              ;;    must cause ZERO buffer character rewrites!
              (let ((tick0 (with-current-buffer buf (buffer-chars-modified-tick))))
                (dotimes (i 10)
                  (egaf-set app :pos-sec (+ 1.0 (* 0.5 i))))
                (should (= (with-current-buffer buf (buffer-chars-modified-tick)) tick0)))
              ;; 3. Reconcile Play Queue via standard Emacs `flush-lines' + `reverse-region' + `+ 水星记'!
              (egaf-dom-apply-edit
               app
               (lambda ()
                 (flush-lines "VIP")
                 (reverse-region (point-min) (point-max))
                 (goto-char (point-max))
                 (insert "+ 花与虫\n"))
               'queue)
              (should (equal (mapcar (lambda (s) (plist-get s :name))
                                     (egaf-ncm-queue app))
                             '("成全" "水星记" "阿楚姑娘" "花与虫")))
              ;; 4. Copy a song object (`M-w') directly from `liked' songs table,
              ;;    open user-owned playlist, yank (`C-y') into `playlist-tracks',
              ;;    and live-edit the 22px GPU Hero Title + tracklist via `C-x C-q'!
              (egaf-ncm-ui--select-nav app 'liked)
              (egaf-dom-ensure-synced app)
              (with-current-buffer buf
                (should-not (string-search "[collection:" (buffer-string)))
                (goto-char (point-min))
                (should (search-forward "水星记" nil t))
                (should (plist-get (egaf-dom-object-at) :id))
                (egaf-dom-copy))
              (let* ((owned-pl (list :id 88001 :name "写代码歌单" :track-count 2
                                     :sub nil :special-type 0))
                     (two-songs (cl-subseq (egaf-ncm-api--mock-songs) 0 2)))
                (egaf-batch
                  (egaf-set app :my-playlists (list owned-pl))
                  (egaf-set app :nav 'detail)
                  (egaf-set app :detail (list :kind 'playlist :id 88001
                                              :title "写代码歌单"
                                              :subtitle "原始简介"
                                              :songs two-songs)))
                (egaf-dom-ensure-synced app)
                ;; Direct `C-y' yank in read-only mode appends copied song object!
                (with-current-buffer buf
                  (egaf-dom-yank 'playlist-tracks))
                (should (= (length (plist-get (egaf-get app :detail) :songs)) 3))
                ;; In-GUI `C-x C-q' (`egaf-dom-edit'): edit 22px Hero Title in place + delete first track -> `C-c C-c'
                (with-current-buffer buf
                  (egaf-dom-edit)
                  (goto-char (point-min))
                  ;; Skip read-only sidebar link to land on the editable 22px Hero Title!
                  (while (and (search-forward "写代码歌单" nil t)
                              (get-text-property (match-beginning 0) 'read-only)))
                  (should (eq (get-text-property (match-beginning 0) 'egaf-field)
                              :playlist-title))
                  (replace-match "Emacs 文本同构歌单" t t)
                  ;; Verify live 60 FPS GPU Hero Title updated BEFORE `C-c C-c' commit!
                  (should (member "Emacs 文本同构歌单" (plist-get (egaf-app-stats app) :texts)))
                  (egaf-dom-goto-collection 'playlist-tracks app)
                  (delete-region (line-beginning-position) (1+ (line-end-position)))
                  (egaf-dom-commit))
                (should (equal (plist-get (egaf-get app :detail) :title)
                               "Emacs 文本同构歌单"))
                (should (= (length (plist-get (egaf-get app :detail) :songs)) 2))
                ;; Create a new playlist via `my-playlists' collection `+ 深夜器乐'
                (egaf-dom-apply-edit
                 app
                 (lambda ()
                   (goto-char (point-max))
                   (insert "+ 深夜器乐\n"))
                 'my-playlists)
                (should (cl-find "深夜器乐" (egaf-get app :my-playlists)
                                 :key (lambda (p) (plist-get p :name))
                                 :test #'equal)))
              ;; 5. Full-Screen Vinyl Lyrics Spatial Buffer: `RET' on real lyric line seeks timestamp!
              (egaf-set app :lyrics-open t)
              (egaf-dom-ensure-synced app)
              (with-current-buffer buf
                (goto-char (point-min))
                (let ((third-lyric (cdr (nth 2 (egaf-get app :lyric-lines)))))
                  (should (and (stringp third-lyric) (search-forward third-lyric nil t)))
                  (egaf-dom-activate-at-point)
                  (should (> (egaf-get app :pos-sec) 0.5)))
                (egaf-dom-edit)
                (goto-char (point-min))
                (should (search-forward "Lyric Offset (sec): " nil t))
                (delete-region (point) (line-end-position))
                (insert "-0.5")
                (egaf-dom-commit))
              (should (= (egaf-get app :lyric-offset) -0.5))
              ;; 6. Comments Drawer Text-DOM: editing `New Comment:' posts comment!
              (egaf-ncm-ui--open-comments app (car (egaf-ncm-api--mock-songs)))
              (egaf-dom-ensure-synced app)
              (with-current-buffer buf
                (egaf-dom-edit)
                (goto-char (point-min))
                (should (search-forward "New Comment: " nil t))
                (insert "一切皆文本真是太爽了")
                (egaf-dom-commit))
              (should (cl-find "一切皆文本真是太爽了" (egaf-get app :comments-list)
                               :key (lambda (c) (plist-get c :content))
                               :test #'equal))
              ;; 7. Regression: 192-song & 500-song `play-songs' at index >= 50 (`Let It Rain' #113),
              ;;    uniform `RET' on mounted row's Album substring, trackpad micro-drag double-click,
              ;;    and `:file' download deletion!
              (egaf-set app :comments-open nil)
              (egaf-set app :lyrics-open nil)
              (let* ((songs-192
                      (cl-loop for i from 0 below 192
                               collect (list :id (+ 100000 i) :idx i
                                             :name (if (= i 112) "Let It Rain" (format "Track-%03d" (1+ i)))
                                             :artist "Joshua Hyslop"
                                             :album (if (= i 112) "Let It Rain" (format "Album-%03d" (1+ i)))
                                             :ms 257000 :duration-str "04:17")))
                     (songs-500
                      (cl-loop for i from 0 below 500
                               collect (list :id (+ 500000 i) :idx i
                                             :name (format "BigTrack-%03d" (1+ i))
                                             :artist "Artist" :album "Album"
                                             :ms 200000 :duration-str "03:20")))
                     (worker-calls nil))
                ;; Verify exact worker RPC args sent by `play-songs' when non-mocked!
                (cl-letf (((symbol-function 'egaf-ncm-api--mock-p) (lambda () nil))
                          ((symbol-function 'egaf-ncm-api--mpv-executable) (lambda () "/usr/bin/mpv"))
                          ((symbol-function 'egaf-ncm-api--run-node)
                           (lambda (_cl args _cb &optional timeout)
                             (push (list args timeout) worker-calls))))
                  (egaf-ncm-api-play-songs cl app songs-192 112)
                  (let* ((call1 (car worker-calls))
                         (args1 (car call1))
                         (ids1 (split-string (nth 1 args1) ","))
                         (start1 (string-to-number (nth 3 args1))))
                    (should (equal (nth 0 args1) "player-play-ids"))
                    (should (= (length ids1) 192))
                    (should (= start1 113))
                    (should (<= 1 start1 (length ids1)))
                    (should (equal (nth (1- start1) ids1) "100112"))
                    (should (= (length (egaf-get app :queue)) 192))
                    (should (= (cadr call1) 45.0)))
                  (egaf-ncm-api-play-songs cl app songs-500 420)
                  (let* ((call2 (car worker-calls))
                         (args2 (car call2))
                         (ids2 (split-string (nth 1 args2) ","))
                         (start2 (string-to-number (nth 3 args2))))
                    (should (equal (nth 0 args2) "player-play-ids"))
                    (should (= (length ids2) 200))
                    (should (<= 1 start2 (length ids2)))
                    (should (equal (nth (1- start2) ids2) "500420"))
                    (should (= (length (egaf-get app :queue)) 200))))
                ;; Mount 192-song Liked view, scroll to #113 `Let It Rain', place point on its
                ;; SECOND `"Let It Rain"' (the Album column!), and verify `RET' PLAYS the song
                ;; instead of navigating away to the Album detail view!
                (egaf-set app :nav 'liked)
                (egaf-set app :detail (list :kind 'liked :title "我喜欢的音乐"
                                            :subtitle "红心收藏歌单"
                                            :songs songs-192 :loading nil))
                (egaf-dom-ensure-synced app)
                (with-current-buffer buf
                  (goto-char (point-min))
                  (should (search-forward "113" nil t))
                  (let ((eol (line-end-position)))
                    ;; Jump to the 2nd `"Let It Rain"' (Album column) on row 113!
                    (should (search-forward "Let It Rain" eol t))
                    (should (search-forward "Let It Rain" eol t))
                    (goto-char (match-beginning 0))
                    (egaf-dom--pre-redisplay)
                    (egaf-dom-activate-at-point)))
                (should (eq (egaf-get app :nav) 'liked))
                (should (equal (plist-get (egaf-get app :current-song) :id) 100112))
                ;; Verify the active virtualized table row renders non-zero 3-bar EQ rects!
                (let ((eq-rect (egaf-layout-rect app 'ncm-eq-100112-0)))
                  (should eq-rect)
                  (should (> (nth 2 eq-rect) 2.0))
                  (should (> (nth 3 eq-rect) 3.0)))
                ;; Verify `:file' local download deletion actually removes the file on disk!
                (let ((tmp-flac (make-temp-file "egaf-ncm-dl" nil ".flac")))
                  (with-temp-file tmp-flac (insert "flac"))
                  (egaf-set app :downloads
                            (list (list :id 777001 :name "LocalFLAC" :file tmp-flac)))
                  (cl-letf (((symbol-function 'egaf-ncm-api--mock-p) (lambda () nil)))
                    (egaf-ncm-api-delete-download
                     cl app (car (egaf-get app :downloads))))
                  (should-not (file-exists-p tmp-flac))
                  (should (null (egaf-get app :downloads))))))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-non-mock-load-home-and-worker-timeout-guard ()
  "Verify live non-mock `egaf-ncm-api-load-home' dispatches all 8 steps (including
`downloads-list' and `w/nuser/account/get') over the real `run-at-time' worker
RPC path with zero `Invalid time specification' errors."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (sent-payloads nil)
        (dummy-proc (make-process :name "egaf-ncm-dummy-worker"
                                  :command '("cat")
                                  :connection-type 'pipe
                                  :noquery t)))
    (unwind-protect
        (save-window-excursion
          (let* ((buf (egaf-ncm))
                 (app (and buf (egaf-buffer-app buf)))
                 (cl (and app (egaf-untracked (egaf-get app :client)))))
            (unwind-protect
                (cl-letf (((symbol-function 'egaf-ncm-api--mock-p) (lambda () nil))
                          ((symbol-function 'egaf-ncm-api--ensure-worker)
                           (lambda (_c) dummy-proc))
                          ((symbol-function 'egaf-ncm-api-poll-status) #'ignore)
                          ((symbol-function 'process-send-string)
                           (lambda (_p str) (push str sent-payloads))))
                  (egaf-ncm-api-load-home cl app)
                  ;; All home requests including step 7 `downloads-list' AND step 8
                  ;; `w/nuser/account/get' must have been enqueued without error!
                  (let ((joined (apply #'concat (nreverse sent-payloads))))
                    (should (string-search "\"downloads-list\"" joined))
                    (should (string-search "\"w/nuser/account/get\"" joined)))
                  ;; Also verify defensive non-numeric timeout coercion in `--run-node'
                  (egaf-ncm-api--run-node cl '("downloads-list") #'ignore t)
                  (egaf-ncm-api--run-node cl '("downloads-list") #'ignore -5))
              (when cl (egaf-ncm-api-cancel-all cl))
              (when (and app (egaf-live-p app)) (egaf-unmount app))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (when (process-live-p dummy-proc)
        (ignore-errors (delete-process dummy-proc))))))

(ert-deftest egaf-ncm-test-audit-regressions ()
  "Verify vinyl rotation persistence, compact sidebar rows, 900px/860px layout,
empty-name safety, playlist description preservation, YRC parens, cache policy,
comments DOM user-name, ambient frame-0, and shuffle media-title sync."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    ;; 1. Pure API regressions: YRC parens, cache policy, shuffle media-title match
    (let ((yrc (egaf-ncm-api-parse-yrc
                "[5000,4000](5000,1500,0)你好(Yeah)(6500,1500,0)世界")))
      (should (= (length yrc) 1))
      (should (= (length (nth 2 (car yrc))) 2))
      (should (equal (nth 2 (nth 0 (nth 2 (car yrc)))) "你好(Yeah)"))
      (should (equal (nth 2 (nth 1 (nth 2 (car yrc)))) "世界")))
    (should (equal (egaf-ncm-api--cache-policy '("raw" "artist/sublist" "{}")) 30.0))
    (should (eq (egaf-ncm-api--cache-policy '("raw" "artist/sub" "{}")) 'invalidate))
    (should (eq (egaf-ncm-api--cache-policy '("raw" "song/order/update" "{}")) 'invalidate))
    (should-not (egaf-ncm-api--cache-policy '("qr-check" "abc")))
    (should (equal (egaf-ncm-ui--quality-tag "standard") "标准"))
    (should (equal (egaf-ncm-ui--speed-label 1.25 nil 'flat) "1.25x"))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (app (and buf (egaf-buffer-app buf)))
             (cv (and app (egaf-canvas-of app)))
             (cl (and app (egaf-untracked (egaf-get app :client))))
             (sb-buf nil)
             (sb-app nil))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              ;; 2. Vinyl cover `:rotation' patch survives `:pos-sec' flushes with 0 snap-backs!
              (let ((tmp-cov (make-temp-file "egaf-ncm-cov-" nil ".png")))
                (unwind-protect
                    (progn
                      (egfx-configure cv :width 1280 :height 820)
                      (egaf-batch
                        (egaf-set app :current-song
                                  (plist-put (copy-sequence (egaf-get app :current-song))
                                             :cover-lg tmp-cov))
                        (egaf-set app :play-state 'playing)
                        (egaf-set app :lyrics-open t))
                      (egaf-refresh app)
                      (should (egaf-scene-patch-item app 'ncm-vinyl-cover-img :rotation 42.5))
                      (let* ((snaps nil)
                             (adv (lambda (_c ops)
                                    (dolist (op ops)
                                      (when (and (eq (car op) :image)
                                                 (equal (plist-get (cddr op) :file) tmp-cov))
                                        (push (plist-get (cddr op) :rotation) snaps))))))
                        (advice-add 'egfx-scene-apply :before adv)
                        (unwind-protect
                            (dotimes (i 5)
                              (egaf-set app :pos-sec (+ 12.0 (* i 0.5))))
                          (advice-remove 'egfx-scene-apply adv))
                        ;; Zero snap-back ops resetting vinyl rotation to nil or 0.0!
                        (should-not (cl-some (lambda (r) (or (null r) (< (abs (float r)) 0.1))) snaps))))
                  (ignore-errors (delete-file tmp-cov))))
              ;; 3. `/` shortcut closes lyrics overlay before opening search popover; ESC blurs & closes
              (should (egaf-dispatch-key app "/"))
              (should-not (egaf-get app :lyrics-open))
              (should (egaf-get app :search-popover-open))
              (should (egaf-dismiss-or-escape app))
              (when (egaf-get app :search-popover-open)
                (should (egaf-dismiss-or-escape app)))
              (should-not (egaf-get app :search-popover-open))
              ;; 4. Desktop player bar 900/960/1050px zero right-edge overflow + Podcast 860px hero fit
              (dolist (vw '(900 960 1050 1280))
                (egfx-configure cv :width vw :height 760)
                (egaf-ncm-test--assert-no-overlap
                 app
                 '(ncm-vinyl-btn ncm-like-btn ncm-prev-btn ncm-play-btn ncm-next-btn
                                 ncm-repeat-btn ncm-speed-btn ncm-quality-btn
                                 ncm-comment-btn ncm-lyric-btn ncm-queue-btn ncm-mute-btn)
                 vw))
              (egaf-ncm-test--click app 'ncm-sidebar-podcast)
              (egfx-configure cv :width 860 :height 760)
              (let ((hr (egaf-layout-rect app 'ncm-pod-hot-hero)))
                (should hr)
                (should (> (nth 3 hr) 186.0))
                (let* ((hlb (egaf-lbox-find (egaf-app-lbox app) 'ncm-pod-hot-hero))
                       (hbot (+ (nth 1 hr) (nth 3 hr))))
                  (should hlb)
                  (dolist (ch (egaf-lbox-children hlb))
                    (should (<= (+ (egaf-lbox-abs-y ch) (egaf-lbox-h ch)) (+ hbot 1.5))))))
              ;; 5. Empty nickname & empty artist name render cleanly without args-out-of-range
              (egfx-configure cv :width 1280 :height 820)
              (egaf-batch
                (egaf-set app :account '(:uid 1 :nickname ""))
                (egaf-set app :artists (list (list :id 999 :name "" :music-size 0 :cover nil))))
              (egaf-ncm-ui--select-nav app 'featured)
              (egaf-set app :featured-tab 'artists)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'ncm-account-btn))
              ;; 6. `:detail-filter' clears on navigation & playlist `:description' preserved on edit
              (egaf-batch
                (egaf-set app :my-playlists
                          (list (list :id 50101 :name "深夜写代码精选"
                                      :description "真正歌单简介"
                                      :track-count 18 :sub nil :special-type 0)))
                (egaf-set app :nav 'detail)
                (egaf-set app :detail-filter "水星")
                (egaf-set app :detail
                          (list :kind 'playlist :id 50101
                                :title "深夜写代码精选"
                                :description "真正歌单简介"
                                :subtitle "18 首歌曲 · 播放 1.2万"
                                :songs (egaf-ncm-api--mock-songs))))
              (egaf-ncm-test--click app 'ncm-edit-pl-btn)
              (should (equal (egaf-get app :edit-pl-desc) "真正歌单简介"))
              (egaf-ncm-test--click app 'ncm-edit-pl-cancel)
              (egaf-focus app nil)
              (egaf-ncm-ui--select-nav app 'home)
              (should (equal (egaf-get app :detail-filter) ""))
              ;; 7. Comments Text-DOM uses `:user-name', and Queue/Comments drawers stay mutually exclusive
              (let ((egaf-dom-sync-delay 0.0))
                (egaf-ncm-ui--open-comments app (car (egaf-ncm-api--mock-songs)))
                (egaf-dom-ensure-synced app)
                (let* ((c-items (egaf-dom-items 'comments app))
                       (c-dom (plist-get (egaf-node-props (nth 1 (egaf-ncm-dom-comments-nodes app))) :dom))
                       (fmt-fn (plist-get c-dom :format-item))
                       (act-fn (plist-get c-dom :on-activate)))
                  (should (consp c-items))
                  (should (string-search "@林间听风" (funcall fmt-fn (car c-items) 0)))
                  (funcall act-fn (car c-items) (plist-get (car c-items) :id) 0)
                  (should (equal (plist-get (egaf-get app :comment-reply-target) :user) "林间听风")))
                (egaf-focus app nil)
                (should (egaf-dispatch-key app "u"))
                (should (egaf-get app :queue-open))
                (should-not (egaf-get app :comments-open))
                (should-not (egaf-get app :comment-reply-target))
                (egaf-set app :queue-open nil))
              ;; 8. FM Play button resumes paused current FM song without restarting at 0s
              (egaf-ncm-ui--select-nav app 'fm)
              (let ((fm0 (car (or (egaf-get app :fm-songs) (egaf-get app :new-songs)))))
                (should fm0)
                (egaf-batch
                  (egaf-set app :current-song fm0)
                  (egaf-set app :play-state 'paused)
                  (egaf-set app :pos-sec 45.0))
                (egaf-ncm-test--click app 'ncm-fm-play-btn)
                (should (eq (egaf-get app :play-state) 'playing))
                (should (>= (egaf-get app :pos-sec) 44.0)))
              ;; 9. Shuffle `media-title' `[#<id>]' matches exact track even when playlist-pos is 0
              (let* ((songs (egaf-ncm-api--mock-songs))
                     (s2 (nth 2 songs))
                     (props (vector nil nil nil 15.0 200.0 70.0 0 1.0 "no" "inf" t
                                    (format "%s [#%s]" (plist-get s2 :name) (plist-get s2 :id))))
                     (seen (make-vector 12 t)))
                (cl-letf (((symbol-function 'egaf-ncm-api-read-local-queue) (lambda () songs)))
                  (egaf-ncm-api--apply-mpv-props cl app props seen)
                  (should (equal (plist-get (egaf-get app :current-song) :id)
                                 (plist-get s2 :id)))
                  (should (egaf-get app :shuffle))))
              ;; 10. Compact sidebar (`*egaf-ncm-sidebar*`): 28px rows, 0px gap, artist capped <= 88px
              (setq sb-buf (egaf-ncm-sidebar)
                    sb-app (and sb-buf (egaf-buffer-app sb-buf)))
              (should (egaf-live-p sb-app))
              (egfx-configure (egaf-canvas-of sb-app) :width 300 :height 760)
              (egaf-set sb-app :queue
                        (list (list :id 1 :name "缘生恨 (沈鱼落雁)"
                                    :artist "尚辰 / 张飞女士曲线救店超长歌手名测试"
                                    :ms 210000 :duration-str "03:30")
                              (list :id 2 :name "只若初见" :artist "张德伊玲"
                                    :ms 240000 :duration-str "04:00")))
              (egaf-refresh sb-app)
              (let ((r0 (egaf-layout-rect sb-app 'ncm-sb-row-0))
                    (r1 (egaf-layout-rect sb-app 'ncm-sb-row-1))
                    (lb0 (egaf-lbox-find (egaf-app-lbox sb-app) 'ncm-sb-row-0)))
                (should r0)
                (should r1)
                (should (= (nth 3 r0) 28.0))
                (should (< (abs (- (nth 1 r1) (+ (nth 1 r0) (nth 3 r0)))) 0.5))
                (should (= (length (egaf-lbox-children lb0)) 2))
                (let ((title-w (egaf-lbox-w (nth 0 (egaf-lbox-children lb0))))
                      (artist-w (egaf-lbox-w (nth 1 (egaf-lbox-children lb0)))))
                  (should (<= artist-w 88.5))
                  (should (>= title-w 120.0))))
              ;; Sidebar supports playback shortcuts directly
              (should (egaf-dispatch-key sb-app "SPC"))
              (should (eq (egaf-get sb-app :play-state) 'playing)))
          (when (and sb-app (egaf-live-p sb-app)) (egaf-unmount sb-app))
          (when (buffer-live-p sb-buf) (kill-buffer sb-buf))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-ncm-test-quit-lifecycle-and-worker-ipc-sms ()
  "Verify `egaf-ncm-quit', non-spawning `--quit-mpv' IPC, and SMS login protocol."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-ncm))
             (sb-buf (egaf-ncm-sidebar))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (should (buffer-live-p sb-buf))
              (egaf-ncm-mode-line-mode 1)
              (should egaf-ncm-mode-line-mode)
              (let ((lbuf (egaf-ncm-lyrics-buffer)))
                (should (buffer-live-p lbuf)))
              (should (eq (egaf-ncm-quit) 'quit))
              (should-not egaf-ncm-mode-line-mode)
              (should-not (egaf-app-find 'egaf-ncm))
              (should-not (egaf-app-find 'egaf-ncm-sidebar))
              (should-not (get-buffer "*egaf-ncm*"))
              (should-not (get-buffer "*egaf-ncm-sidebar*"))
              (should-not (get-buffer "*NetEase Lyrics*")))
          (egaf-ncm-mode-line-mode -1)
          (dolist (b '("*NetEase Lyrics*" "*egaf-ncm-sidebar*" "*egaf-ncm*"))
            (when (get-buffer b) (kill-buffer b)))))))
  ;; Real Node worker `--quit-mpv' + `sms-send'/`sms-login' protocol verification.
  (let* ((node (executable-find egaf-ncm-node-program))
         (lib (locate-library "egaf-ncm"))
         (worker (and lib (expand-file-name "scripts/netease-worker.mjs"
                                            (file-name-directory (file-truename lib))))))
    (skip-unless (and node worker (file-readable-p worker)))
    (let* ((tmp (make-temp-file "egaf-ncm-quit-test" t))
           (sock (expand-file-name "mpv.sock" tmp))
           (probe (expand-file-name "probe.mjs" tmp)))
      (unwind-protect
          (progn
            ;; 1. `--quit-mpv' when idle never spawns `mpv' and reports wasRunning=false.
            (with-temp-buffer
              (should (= 0 (call-process node nil t nil
                                         worker "--quit-mpv"
                                         "--state-dir" tmp "--mpv-sock" sock)))
              (let ((res (json-parse-string (string-trim (buffer-string))
                                            :object-type 'plist
                                            :false-object nil)))
                (should (eq (plist-get res :quit) t))
                (should-not (plist-get res :wasRunning))))
            ;; 2. Live IPC socket server receives `["quit"]' and exits cleanly; SMS uses `music_middleuser_pclogin'.
            (with-temp-file probe
              (insert
               "import net from 'node:net';\n"
               "import http from 'node:http';\n"
               "import { execFile, spawn } from 'node:child_process';\n"
               "import { promisify } from 'node:util';\n"
               "const execFileAsync = promisify(execFile);\n"
               (format "const worker = %s;\n" (prin1-to-string worker))
               (format "const stateDir = %s;\n" (prin1-to-string tmp))
               (format "const sockPath = %s;\n" (prin1-to-string sock))
               "let gotQuit = false;\n"
               "const ipc = net.createServer((c) => {\n"
               "  c.on('data', (d) => {\n"
               "    for (const ln of d.toString().split('\\n').filter(Boolean)) {\n"
               "      const msg = JSON.parse(ln);\n"
               "      if (Array.isArray(msg.command) && msg.command[0] === 'quit') {\n"
               "        gotQuit = true;\n"
               "        c.write(JSON.stringify({ request_id: msg.request_id, error: 'success', data: null }) + '\\n');\n"
               "        c.end();\n"
               "        ipc.close();\n"
               "      }\n"
               "    }\n"
               "  });\n"
               "});\n"
               "await new Promise((r) => ipc.listen(sockPath, r));\n"
               "const { stdout } = await execFileAsync(process.execPath, [worker, '--quit-mpv', '--state-dir', stateDir, '--mpv-sock', sockPath]);\n"
               "const out = JSON.parse(stdout.trim());\n"
               "if (!gotQuit || !out.wasRunning) process.exit(2);\n"
               "const seen = [];\n"
               "const api = http.createServer((req, res) => {\n"
               "  req.resume();\n"
               "  req.on('end', () => {\n"
               "    seen.push({ url: req.url, cookie: req.headers.cookie || '' });\n"
               "    if (req.url.startsWith('/eapi/middle/captcha/sent/v1')) {\n"
               "      res.setHeader('Set-Cookie', ['NCM_STEP1=ok; Path=/', 'NMTID=00O_step1_nmtid; Path=/']);\n"
               "      res.end(JSON.stringify({ code: 200, data: true }));\n"
               "    } else if (req.url.startsWith('/eapi/w/login/cellphone')) {\n"
               "      res.end(JSON.stringify({ code: 200, cookie: 'MUSIC_U=valid_u_token_123456; Max-Age=1296000; Path=/;;__csrf=valid_csrf_789; Path=/' }));\n"
               "    } else if (req.url.startsWith('/eapi/login/qrcode/unikey')) {\n"
               "      res.setHeader('Set-Cookie', ['NMTID=00O_qr_nmtid; Path=/']);\n"
               "      res.end(JSON.stringify({ code: 200, unikey: 'qr-key-abc' }));\n"
               "    } else if (req.url.startsWith('/eapi/login/qrcode/client/login')) {\n"
               "      res.end(JSON.stringify({ code: 803, cookie: 'MUSIC_U=qr_u_token_803; Max-Age=1296000; Path=/;;__csrf=qr_csrf_803; Path=/' }));\n"
               "    } else {\n"
               "      res.end(JSON.stringify({ code: 404 }));\n"
               "    }\n"
               "  });\n"
               "});\n"
               "await new Promise((r) => api.listen(0, '127.0.0.1', r));\n"
               "const port = api.address().port;\n"
               "const child = spawn(process.execPath, [worker, '--state-dir', stateDir], {\n"
               "  env: { ...process.env, NETEASE_API_BASE_URL: `http://127.0.0.1:${port}` },\n"
               "  stdio: ['pipe', 'pipe', 'ignore'],\n"
               "});\n"
               "const replies = [];\n"
               "let buf = '';\n"
               "child.stdout.on('data', (d) => {\n"
               "  buf += d.toString();\n"
               "  let nl;\n"
               "  while ((nl = buf.indexOf('\\n')) >= 0) {\n"
               "    replies.push(JSON.parse(buf.slice(0, nl)));\n"
               "    buf = buf.slice(nl + 1);\n"
               "  }\n"
               "});\n"
               "child.stdin.write(JSON.stringify({ id: 1, args: ['sms-send', '+86 138-0000-0000'], cookie: 'MUSIC_U=stale_old_token; __csrf=stale' }) + '\\n');\n"
               "while (replies.length < 1) await new Promise((r) => setTimeout(r, 20));\n"
               "child.stdin.write(JSON.stringify({ id: 2, args: ['sms-login', '13800000000', '012345'] }) + '\\n');\n"
               "while (replies.length < 2) await new Promise((r) => setTimeout(r, 20));\n"
               "child.stdin.write(JSON.stringify({ id: 3, args: ['qr-start'] }) + '\\n');\n"
               "while (replies.length < 3) await new Promise((r) => setTimeout(r, 20));\n"
               "child.stdin.write(JSON.stringify({ id: 4, args: ['qr-check', 'qr-key-abc'] }) + '\\n');\n"
               "while (replies.length < 4) await new Promise((r) => setTimeout(r, 20));\n"
               "child.stdin.end();\n"
               "api.close();\n"
               "if (!replies[0].ok || !replies[1].ok || !replies[2].ok || !replies[3].ok || replies[3].data.state !== 'ok') process.exit(3);\n"
               "if (seen[0].cookie.includes('stale') || seen[0].cookie.includes('NMTID=') || !seen[0].url.startsWith('/eapi/middle/captcha/sent/v1') || !seen[0].cookie.includes('os=osx')) process.exit(4);\n"
               "if (!seen[1].url.startsWith('/eapi/w/login/cellphone') || !seen[1].cookie.includes('NCM_STEP1=ok') || !seen[1].cookie.includes('os=osx')) process.exit(5);\n"
               "if (!seen[2].url.startsWith('/eapi/login/qrcode/unikey') || !seen[3].url.startsWith('/eapi/login/qrcode/client/login')) process.exit(6);\n"
               "console.log('ALL_OK');\n"))
            (unless (eq system-type 'windows-nt)
              (with-temp-buffer
                (should (= 0 (call-process node nil t nil probe)))
                (should (string-search "ALL_OK" (buffer-string))))))
        (delete-directory tmp t)))))

(provide 'egaf-ncm-tests)
;;; egaf-ncm-tests.el ends here
