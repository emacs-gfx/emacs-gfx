;;; egaf-xyz-ui.el --- 1:1 Xiaoyuzhou FM declarative GPU UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Authentic 1:1 Xiaoyuzhou FM (`小宇宙') GPU client UI on `egaf':
;; - Official tilted-ring Xiaoyuzhou planet vector logo (`egaf-vector' cubic
;;   Beziers from official `hero-logo.svg' geometry).
;; - Pure white / host-adaptive editorial canvas with rounded search bar, large
;;   typographic sub-headers (`精选' · `榜单' · `播客寻宝'), sky-cyan section
;;   headings, real `xyzcdn.net' 300x300 rounded-square podcast covers, and
;;   circular pale-sky `▶' play buttons.
;; - Floating rounded mini-player capsule with 360-degree circular sky-cyan
;;   progress ring around the play button (zero horizontal line artifacts) +
;;   docked bottom Xiaoyuzhou 3-tab bar (`发现' · `订阅' · `个人').
;; - Deep cover-atmosphere full-screen Episode Player with centered cover,
;;   slender 40-bar 52px high-energy clap waveform with glowing peak dots,
;;   clickable `[MM:SS]' Shownotes chapters, transcript, and listener comments.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-xyz-api)
(require 'egaf-xyz-dom)

(declare-function egaf-xyz "egaf-xyz" ())
(declare-function egaf-xyz-shownotes-buffer "egaf-xyz-emacs" ())
(declare-function egaf-xyz-transcript-buffer "egaf-xyz-emacs" ())
(declare-function egaf-xyz-org-insert-link "egaf-xyz-emacs" (&optional no-quote))

(defvar egaf-xyz-seek-backward-seconds)
(defvar egaf-xyz-seek-forward-seconds)
(defvar egaf-xyz-font-presets)
(defvar egaf-xyz-default-font)
(defvar egaf-xyz-subscription-icon-size)

;;;; Xiaoyuzhou Palettes & Color Helpers

(defconst egaf-xyz-ui--light-palette
  (list :dark nil
        :bg "#FFFFFF" :bg-subtle "#F5F7F9"
        :surface "#F5F7F9" :surface-2 "#EDF1F5"
        :surface-hover "#F2F6FA" :surface-active "#E7EFF6"
        :surface-elevated "#FFFFFF" :input-bg "#F3F5F7"
        :surface-chrome "#FFFFFF" :border-chrome "#EEF2F6" :track "#DFE6ED"
        :border "#E9EEF3" :border-subtle "#F1F4F8" :border-strong "#D3DCE6"
        :border-focus "#25B4E5"
        :text "#16181A" :text-secondary "#535D68"
        :text-muted "#8C96A2" :text-subtle "#B5BEC8"
        :accent "#25B4E5" :accent-hover "#1199C9" :accent-text "#FFFFFF"
        :accent-soft "#E8F7FD" :accent-border "#BEE8FA"
        :cta-bg "#25B4E5" :cta-hover "#149FD0" :cta-active "#0C88B4"
        :cta-text "#FFFFFF")
  "Xiaoyuzhou FM official pure-white daylight & `#25B4E5' sky-cyan palette.")

(defconst egaf-xyz-ui--dark-palette
  (list :dark t
        :bg "#101318" :bg-subtle "#161B22"
        :surface "#171C24" :surface-2 "#1F2631"
        :surface-hover "#1C232E" :surface-active "#252F3D"
        :surface-elevated "#181E27" :input-bg "#1A2029"
        :surface-chrome "#11151B" :border-chrome "#1E2530" :track "#2A3442"
        :border "#212936" :border-subtle "#1A212C" :border-strong "#313D4F"
        :border-focus "#29B9EA"
        :text "#F2F5F8" :text-secondary "#A5B1BF"
        :text-muted "#758292" :text-subtle "#4D5866"
        :accent "#29B9EA" :accent-hover "#67D1F5" :accent-text "#0A1017"
        :accent-soft "#132B3A" :accent-border "#1D4963"
        :cta-bg "#25B4E5" :cta-hover "#38C3F2" :cta-active "#0D94C4"
        :cta-text "#FFFFFF")
  "Xiaoyuzhou FM deep cosmos dark palette.")

(defun egaf-xyz-ui-palette (theme)
  "Resolve THEME (`emacs', `xyz-light', `xyz-dark') to an EGAF palette."
  (pcase theme
    ('xyz-light egaf-xyz-ui--light-palette)
    ('xyz-dark  egaf-xyz-ui--dark-palette)
    (_          'emacs)))

(defun egaf-xyz-ui-font-overrides (preset)
  "Return non-nil EGAF style `:overrides' plist for font PRESET symbol."
  (let* ((entry (and (boundp 'egaf-xyz-font-presets)
                     (alist-get preset egaf-xyz-font-presets)))
         (sans (plist-get entry :sans))
         (num (or (plist-get entry :num) sans "tabular"))
         (mono (plist-get entry :mono)))
    (list :font-sans sans
          :font-num num
          :font-mono mono)))

(defun egaf-xyz-ui-apply-style (app &optional theme font-preset)
  "Apply THEME and FONT-PRESET onto APP via EGAF `:palette' and `:typography'."
  (let* ((eff-theme (or theme (egaf-untracked (egaf-get app :theme)) 'emacs))
         (eff-font (or font-preset
                       (egaf-untracked (egaf-get app :font-preset))
                       (and (boundp 'egaf-xyz-default-font) egaf-xyz-default-font)
                       'wenkai))
         (typo-spec (if (assq eff-font egaf-typography-presets)
                        eff-font
                      (append (list :typography eff-font)
                              (egaf-xyz-ui-font-overrides eff-font)))))
    (egaf-batch
      (egaf-set app :theme eff-theme)
      (egaf-set app :font-preset eff-font))
    (egaf-set-style app
                    :palette (egaf-xyz-ui-palette eff-theme)
                    :typography typo-spec
                    :overrides nil)))

(defun egaf-xyz-ui--num-font (st)
  "Return tabular/numeric font stack from ST matching active font preset."
  (or (egaf-style-get st :font-num) "tabular"))

(defun egaf-xyz-ui--client (app)
  "Return `egaf-xyz-client' attached to APP."
  (egaf-untracked (egaf-get app :client)))

(defun egaf-xyz-ui--sheet-bg (st)
  "Return elevated card surface token from style ST."
  (or (egaf-style-get st :surface-elevated)
      (egaf-style-get st :surface)))

(defun egaf-xyz-ui--sky (st)
  "Return primary sky-cyan accent color from ST."
  (or (egaf-style-get st :accent) "#25B4E5"))

(defun egaf-xyz-ui--sky-wash (st &optional alpha)
  "Return pale sky-blue circle/pill background derived from ST."
  (egaf-color-alpha (egaf-xyz-ui--sky st) (or alpha 0.14)))

(defun egaf-xyz-ui--hex-color-p (s)
  "Return non-nil when S is a `#RRGGBB' hex color string."
  (and (stringp s)
       (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" s)))

(defun egaf-xyz-ui--tint-bg (st hex-color &optional ratio)
  "Blend podcast HEX-COLOR softly into ST's surface at RATIO."
  (let ((base (egaf-xyz-ui--sheet-bg st))
        (r (or ratio 0.12)))
    (if (egaf-xyz-ui--hex-color-p hex-color)
        (egaf-color-mix base hex-color r)
      (egaf-color-mix base (egaf-xyz-ui--sky st) (* r 0.7)))))

(defun egaf-xyz-ui--player-atmosphere (st hex-color)
  "Derive deep Xiaoyuzhou Episode Player cosmos background from HEX-COLOR."
  (let ((seed (if (egaf-xyz-ui--hex-color-p hex-color)
                  hex-color
                (egaf-xyz-ui--sky st))))
    (egaf-color-mix "#13141A" seed 0.34)))

(defun egaf-xyz-ui--player-accent (st hex-color)
  "Derive bright legible waveform & podcast link accent over dark atmosphere."
  (let ((seed (if (egaf-xyz-ui--hex-color-p hex-color)
                  hex-color
                (egaf-xyz-ui--sky st))))
    (egaf-color-legible (egaf-color-mix seed "#FFFFFF" 0.24) "#1A1B22" 4.6)))

(defun egaf-xyz-ui--cols-for (cw &optional max-cols min-card-w)
  "Compute responsive grid column tracks for content width CW."
  (let* ((mc (or max-cols 3))
         (minw (float (or min-card-w 240.0)))
         (avail (max 160.0 (- cw (if (< cw 600.0) 24.0 48.0))))
         (raw (floor (/ avail minw)))
         (n (cond ((< cw 430.0) 1)
                  ((< cw 680.0) (min mc (max 1 raw)))
                  (t (max 2 (min mc raw))))))
    (make-list n '(:fr 1))))

(defun egaf-xyz-ui--monogram (title)
  "Extract 1-character monogram from podcast or episode TITLE."
  (let ((s (string-trim (or title ""))))
    (if (string-empty-p s) "宇" (substring s 0 1))))

(defun egaf-xyz-ui--short-minutes (dur-sec)
  "Format episode duration DUR-SEC as `57 分钟'."
  (format "%d 分钟" (max 1 (round (/ (float (or dur-sec 60)) 60.0)))))

(defun egaf-xyz-ui--short-date (date-str)
  "Shorten `YYYY-MM-DD' DATE-STR to `MM-DD' when in current year."
  (let ((s (string-trim (or date-str ""))))
    (if (and (>= (length s) 10) (string-prefix-p "2026-" s))
        (substring s 5 10)
      s)))

;;;; Official Xiaoyuzhou Tilted-Ring Planet Vector Logo & Cover Artwork

(cl-defun egaf-xyz-ui--planet-mark (st &optional (width 28.0) ring-override)
  "Render exact official Xiaoyuzhou tilted-ring planet SVG via `egaf-vector'."
  (let* ((w (float width))
         (h (* w 0.833))
         (dark-p (egaf-style-get st :dark))
         (ring-col (or ring-override
                       (if dark-p "#F1F5F9" "#161517")))
         (lw (max 1.55 (* 0.064 w))))
    (egaf-vector
     :width w :height h :flex-shrink 0.0
     :view-box '(0 0 72 60)
     :commands
     (list
      ;; Back-right & back-left tilted ring arcs behind the sphere
      (list :curve :p0 '(50.68 10.04) :p1 '(59.40 5.04)
            :p2 '(65.87 2.83) :p3 '(67.40 4.81)
            :stroke ring-col :line-width lw)
      (list :curve :p0 '(3.71 53.99) :p1 '(2.23 52.08)
            :p2 '(5.74 46.65) :p3 '(12.40 39.76)
            :stroke ring-col :line-width lw)
      ;; Cyan-to-mist gradient planet sphere (`#25B4E1' -> `#98C8CD')
      (list :rect :x 9.4 :y 4.2 :w 52.2 :h 51.8 :radius 999.0
            :fill "#25B4E1"
            :gradient '(:linear 180 "#25B4E1" "#94C7CE"))
      ;; Front ring sweeping diagonally across the planet face
      (list :curve :p0 '(67.40 4.81) :p1 '(69.94 8.10)
            :p2 '(57.75 21.78) :p3 '(40.16 35.36)
            :stroke ring-col :line-width lw)
      (list :curve :p0 '(40.16 35.36) :p1 '(22.57 48.95)
            :p2 '(6.26 57.29) :p3 '(3.71 53.99)
            :stroke ring-col :line-width lw)))))

(cl-defun egaf-xyz-ui--cover-box (st cover-url &key (size 64.0) (radius 10.0)
                                     title color badge-dot star-badge shadow)
  "Render crisp rounded-square podcast/episode cover artwork from COVER-URL."
  (let* ((has-img (and (stringp cover-url) (not (string-empty-p cover-url))))
         (accent (if (egaf-xyz-ui--hex-color-p color)
                     color
                   (egaf-xyz-ui--sky st)))
         (fill (egaf-color-mix (egaf-xyz-ui--sheet-bg st) accent 0.22))
         (fg (egaf-color-legible accent fill 4.2)))
    (egaf-zstack :width size :height size :flex-shrink 0.0 :shadow shadow
      (if has-img
          (egaf-image cover-url
                      :width size :height size :radius radius :fit 'cover
                      :border (egaf-color-alpha "#000000" 0.08)
                      :border-width 1.0
                      :fallback-bg fill
                      :fallback-icon 'disc
                      :fallback-icon-color fg)
        (egaf-box :width size :height size :radius radius
                  :bg fill
                  :border (egaf-color-alpha accent 0.24) :border-width 1.0
                  :align 'center :justify 'center
          (egaf-text (egaf-xyz-ui--monogram title)
                     :size (max 14.0 (* 0.36 size))
                     :weight 'bold :color fg :ellipsis nil)))
      (when star-badge
        (let* ((compact-badge (<= size 56.0))
               (bsz (if compact-badge 13.5 17.5))
               (boff (if compact-badge 2.5 4.0)))
          (egaf-box :position 'absolute :left boff :bottom boff
                    :width bsz :height bsz :radius (if compact-badge 4.0 5.0)
                    :bg "#FFFFFFEB" :align 'center :justify 'center
            (egaf-icon 'star-filled :size (if compact-badge 8.2 10.5)
                       :color "#25B4E5"))))
      (when badge-dot
        (let ((dsz (if (<= size 56.0) 7.5 9.5)))
          (egaf-box :position 'absolute :right -1.5 :top -1.5
                    :width dsz :height dsz :radius 999.0
                    :bg (egaf-style-get st :cta-bg)
                    :border (egaf-xyz-ui--sheet-bg st) :border-width 1.8))))))

(cl-defun egaf-xyz-ui--circle-play-btn (st playing-p &key id size on-click solid)
  "Render calm circular `▶' / `⏸' button (solid accent only when active)."
  (let* ((sz (float (or size 36.0)))
         (use-solid (or solid playing-p))
         (bg (if use-solid
                 (egaf-style-get st :cta-bg)
               (egaf-style-get st :surface-2)))
         (fg (if use-solid
                 (egaf-style-get st :cta-text)
               (egaf-style-get st :text-secondary))))
    (egaf-box
     :id id :width sz :height sz :radius 999.0 :flex-shrink 0.0
     :align 'center :justify 'center :cursor 'hand :focusable t
     :bg bg
     :border (unless use-solid (egaf-style-get st :border-subtle))
     :border-width (if use-solid 0.0 1.0)
     :hover-style (list :bg (if use-solid
                                (egaf-style-get st :cta-hover)
                              (egaf-style-get st :surface-hover)))
     :on-click on-click
     (egaf-icon (if playing-p 'pause 'play)
                :size (* 0.37 sz) :color fg))))

;;;; Navigation & View Routing

(defun egaf-xyz-ui--select-nav (app target)
  "Navigate APP to Xiaoyuzhou view TARGET (supporting sub-tab aliases)."
  (let* ((cl (egaf-xyz-ui--client app))
         (cur (egaf-untracked (egaf-get app :nav)))
         (mapped (pcase target
                   ((or 'discover 'charts)       'discover)
                   ((or 'subscriptions 'inbox)   'subscriptions)
                   ('favorites                   'profile)
                   ('history                     'profile)
                   ('downloads                   'profile)
                   (_                            target)))
         (dsub (when (eq target 'charts) 'charts))
         (ptab (pcase target
                 ('favorites 'favorites)
                 ('history   'history)
                 ('downloads 'downloads)
                 (_          nil))))
    (egaf-batch
      (when (egaf-untracked (egaf-get app :player-open))
        (egaf-set app :player-open nil))
      (unless (eq cur mapped)
        (let ((nh (egaf-untracked (egaf-get app :nav-history))))
          (when (and cur (not (eq cur mapped)))
            (egaf-set app :nav-history
                      (cons cur (cl-subseq nh 0 (min 20 (length nh)))))))
        (egaf-set app :nav mapped))
      (when dsub
        (egaf-set app :discover-sub dsub))
      (when ptab
        (egaf-set app :profile-tab ptab))
      (egaf-set app :mobile-nav-open nil))
    (when (or (eq target 'favorites)
              (and (eq mapped 'profile)
                   (eq (or ptab (egaf-untracked (egaf-get app :profile-tab))) 'favorites)))
      (when (null (egaf-untracked (egaf-get app :favorites)))
        (egaf-xyz-api-load-favorites cl app)))
    (when (or (eq target 'history)
              (and (eq mapped 'profile)
                   (eq (or ptab (egaf-untracked (egaf-get app :profile-tab))) 'history)))
      (when (null (egaf-untracked (egaf-get app :history-loaded)))
        (egaf-set app :history-loaded t)
        (egaf-xyz-api-load-history cl app)))))

(defun egaf-xyz-ui--go-back (app)
  "Return to previous Xiaoyuzhou view on APP."
  (if (egaf-untracked (egaf-get app :player-open))
      (egaf-set app :player-open nil)
    (let ((nh (egaf-untracked (egaf-get app :nav-history))))
      (if nh
          (egaf-batch
            (egaf-set app :nav (car nh))
            (egaf-set app :nav-history (cdr nh)))
        (egaf-set app :nav 'discover)))))

(defun egaf-xyz-ui--open-podcast (app podcast)
  "Open `podcast-detail' page for PODCAST plist on APP."
  (when (and podcast (plist-get podcast :pid))
    (let ((cur (egaf-untracked (egaf-get app :nav)))
          (nh (egaf-untracked (egaf-get app :nav-history))))
      (egaf-batch
        (egaf-set app :player-open nil)
        (unless (eq cur 'podcast-detail)
          (egaf-set app :nav-history
                    (cons cur (cl-subseq nh 0 (min 20 (length nh))))))
        (egaf-set app :nav 'podcast-detail)))
    (egaf-xyz-api-open-podcast (egaf-xyz-ui--client app) app podcast)))

(defun egaf-xyz-ui--open-episode-player (app ep &optional source-list tab auto-play)
  "Open immersive Xiaoyuzhou Episode Player for EP (optionally AUTO-PLAY)."
  (let* ((cl (egaf-xyz-ui--client app))
         (cur (egaf-untracked (egaf-get app :current-episode)))
         (same-p (and cur ep (equal (plist-get cur :eid) (plist-get ep :eid))))
         (eff-ep (or ep cur))
         (eff-tab (or tab 'shownotes)))
    (when eff-ep
      (cond
       (auto-play
        (if (and same-p (not (eq (egaf-untracked (egaf-get app :play-state)) 'idle)))
            (egaf-xyz-api-toggle-play cl app)
          (egaf-xyz-api-play-episode cl app eff-ep source-list)))
       ((not same-p)
        (egaf-xyz-api-play-episode cl app eff-ep source-list))
       (t
        (egaf-xyz-api-load-episode-extras cl app eff-ep)))
      (when (eq eff-tab 'comments)
        (egaf-xyz-api-load-comments cl app eff-ep nil t))
      (egaf-batch
        (egaf-set app :queue-open nil)
        (egaf-set app :player-tab eff-tab)
        (egaf-set app :player-open t)))))

(defun egaf-xyz-ui--open-login (app)
  "Open the Xiaoyuzhou Login Modal on APP (defaulting to zero-TCC Web QR)."
  (egaf-batch
    (egaf-set app :login-open t)
    (egaf-set app :login-status nil)
    (egaf-set app :login-tab 'qr))
  (egaf-xyz-api-qr-start (egaf-xyz-ui--client app) app))

(defun egaf-xyz-ui--episode-context-menu (app ev ep &optional source-list)
  "Open right-click context menu for episode EP at pointer event EV."
  (let ((cl (egaf-xyz-ui--client app))
        (fav-p (plist-get ep :favorited))
        (pid (plist-get ep :pid)))
    (egaf-ui-popup-menu
     app ev
     (delq nil
           (list
            (list "立即播放"
                  (lambda () (egaf-xyz-api-play-episode cl app ep source-list))
                  :icon 'play :shortcut "RET")
            (list "展开单集播放页（高能波形 / 文稿）"
                  (lambda () (egaf-xyz-ui--open-episode-player app ep source-list 'shownotes))
                  :icon 'sparkles :shortcut "e")
            (list "下一集播放"
                  (lambda () (egaf-xyz-api-enqueue cl app ep t))
                  :icon 'skip-next)
            (list "加入待播列表"
                  (lambda () (egaf-xyz-api-enqueue cl app ep nil))
                  :icon 'plus)
            'separator
            (list "查看听友评论"
                  (lambda () (egaf-xyz-ui--open-episode-player app ep source-list 'comments))
                  :icon 'comment :shortcut "c")
            (when (and (stringp pid) (not (string-empty-p pid)))
              (list (format "进入播客「%s」" (or (plist-get ep :podcast-title) "主页"))
                    (lambda ()
                      (egaf-xyz-ui--open-podcast
                       app (list :pid pid
                                 :title (plist-get ep :podcast-title)
                                 :cover (plist-get ep :cover)
                                 :color (plist-get ep :podcast-color))))
                    :icon 'radio))
            'separator
            (list (if fav-p "取消单集收藏" "收藏该单集")
                  (lambda () (egaf-xyz-api-toggle-favorite cl app ep))
                  :icon (if fav-p 'heart-filled 'heart) :shortcut "f")
            (list "离线缓存到本地"
                  (lambda () (egaf-xyz-api-download-episode cl app ep))
                  :icon 'download))))))

;;;; Top Clean Xiaoyuzhou Search & Account Chrome

(defun egaf-xyz-ui--top-search-header (app st vw)
  "Render Xiaoyuzhou's airy top search capsule + subtle utility actions."
  (let* ((cl (egaf-xyz-ui--client app))
         (nav (egaf-get app :nav 'discover))
         (subpage-p (memq nav '(podcast-detail search)))
         (acct (egaf-get app :account))
         (logged-in (egaf-get app :logged-in))
         (theme (egaf-get app :theme 'emacs))
         (theme-lbl (pcase theme
                      ('xyz-light "浅色")
                      ('xyz-dark  "深空")
                      (_          "宿主")))
         (compact-p (< vw 640.0)))
    (egaf-hstack
     :id 'xyz-topbar :width 'fill :height 50.0 :flex-shrink 0.0
     :padding (if compact-p '(8 14 4 14) '(10 24 4 24))
     :gap (if compact-p 8.0 12.0) :align 'center :justify 'between
     :bg (egaf-style-get st :bg)
     ;; Left: Back button on sub-pages, or official Xiaoyuzhou Planet mark + wordmark
     (if subpage-p
         (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
           (egaf-ui-button "返回"
                        :id 'xyz-back-btn :variant 'ghost :size 'xs
                        :icon 'chevron-left :radius 999.0
                        :on-click (lambda (_e) (egaf-xyz-ui--go-back app))))
       (egaf-hstack :id 'xyz-brand :gap 8.0 :align 'center :flex-shrink 0.0
                    :cursor 'hand
                    :on-click (lambda (_e) (egaf-xyz-ui--select-nav app 'discover))
         (egaf-xyz-ui--planet-mark st 28.0)
         (unless (< vw 540.0)
           (egaf-text "小宇宙" :size 16.0 :weight 'bold
                      :color (egaf-style-get st :text) :ellipsis nil))))

     ;; Center: Rounded Xiaoyuzhou Search Capsule with built-in `:submit-label'
     (egaf-ui-search-bar
      :id 'xyz-search-bar :input-id 'xyz-search-input
      :bind :search-draft
      :submit-label "搜索" :submit-id 'xyz-search-submit-btn
      :flex 1.0 :height 32.0 :radius 10.0
      :placeholder (if compact-p "搜索播客或粘贴链接" "搜索播客、单集或粘贴小宇宙链接")
      :on-submit (lambda (val) (egaf-xyz-api-search cl app val)))

     ;; Right: Refresh, Built-in Typography Switcher, Theme Switch, Account / QR Login
     (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
       (unless compact-p
         (egaf-ui-icon-button 'refresh :id 'xyz-refresh-btn :size 30.0
                           :variant 'ghost :radius 999.0
                           :tooltip "刷新小宇宙内容 (g)"
                           :on-click (lambda (_e)
                                       (egaf-xyz-api-clear-cache cl)
                                       (egaf-xyz-api-load-home cl app))))
       (egaf-ui-typography-button
        :app app :id 'xyz-font-btn
        :compact compact-p :prefix "字 "
        :tooltip "切换中英文字体组合 (F)"
        :on-select (lambda (pid lbl)
                     (egaf-xyz-ui-apply-style app nil pid)
                     (egaf-xyz-api-save-local-queue-async app)
                     (egaf-xyz-api-notify app (format "已切换字体：%s" lbl) 'info 1.8)))
       (egaf-ui-button (if compact-p "" theme-lbl)
                    :id 'xyz-theme-btn :variant 'ghost :size 'xs
                    :icon 'palette :radius 999.0
                    :tooltip "切换主题：宿主 / 小宇宙白昼 / 深空 (t)"
                    :on-click (lambda (_e)
                                (let ((nxt (pcase (egaf-untracked (egaf-get app :theme))
                                             ('emacs     'xyz-light)
                                             ('xyz-light 'xyz-dark)
                                             (_          'emacs))))
                                  (egaf-xyz-ui-apply-style app nxt nil)
                                  (egaf-xyz-api-save-local-queue-async app))))
       (if (and logged-in acct)
           (let ((nick (or (plist-get acct :nickname) "听友")))
             (egaf-ui-button (if compact-p "" nick)
                          :id 'xyz-account-btn :variant 'secondary :size 'xs
                          :icon 'user :radius 999.0
                          :on-click (lambda (ev)
                                      (egaf-ui-popup-menu
                                       app ev
                                       (list
                                        (list (format "个人主页（%s）" nick)
                                              (lambda () (egaf-xyz-ui--select-nav app 'profile))
                                              :icon 'user)
                                        (list "切换或重新扫码登录"
                                              (lambda () (egaf-xyz-ui--open-login app))
                                              :icon 'refresh)
                                        'separator
                                        (list "退出小宇宙登录"
                                              (lambda () (egaf-xyz-api-logout cl app))
                                              :icon 'close :danger t))))))
         (egaf-ui-button "登录"
                      :id 'xyz-account-btn :variant 'secondary :size 'xs
                      :icon 'user :radius 999.0
                      :on-click (lambda (_e) (egaf-xyz-ui--open-login app))))))))

;;;; Authentic Xiaoyuzhou `EpisodeRow` & Editorial Feed List (`product-discover.png')

(defun egaf-xyz-ui--sky-section-title (st title &optional right-node)
  "Render clean bold section heading TITLE with optional RIGHT-NODE."
  (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0
    (egaf-text title :size 17.5 :weight 'bold
               :color (egaf-style-get st :text) :ellipsis t)
    right-node))

(cl-defun egaf-xyz-ui--episode-row (app st ep idx &key prefix source-list ranked
                                        hide-podcast cw dom-collection tag-text)
  "Render one Xiaoyuzhou `EpisodeRow': 64x64 cover, prose & circular `▶'."
  (let* ((cl (egaf-xyz-ui--client app))
         (eid (plist-get ep :eid))
         (pid (plist-get ep :pid))
         (pfx (or prefix "feed"))
         (cur-ep (egaf-get app :current-episode))
         (is-cur (and cur-ep (equal eid (plist-get cur-ep :eid))))
         (playing-p (and is-cur (eq (egaf-get app :play-state) 'playing)))
         (prog (or (plist-get ep :progress-sec) 0))
         (dur (max 1 (or (plist-get ep :duration) 1)))
         (pct (min 100 (round (* 100.0 (/ (float prog) (float dur))))))
         (done-p (or (plist-get ep :is-finished) (>= pct 96)))
         (resumable-p (and (> prog 10) (not done-p)))
         (summary (or (plist-get ep :summary) ""))
         (pod-title (or (plist-get ep :podcast-title) ""))
         (pod-color (or (plist-get ep :podcast-color) ""))
         (play-cnt (or (plist-get ep :play-count) 0))
         (cm-cnt (or (plist-get ep :comment-count) 0))
         (local-p (not (string-empty-p (or (plist-get ep :local-file) ""))))
         (compact-p (and cw (< cw 480.0))))
    (egaf-hstack
     :key (format "%s-ep-%s" pfx eid)
     :id (intern (format "xyz-ep-row-%s-%d" pfx idx))
     :width 'fill :padding (if compact-p '(11 6) '(14 10))
     :gap (if compact-p 11.0 14.0) :align 'center :radius 12.0 :cursor 'hand
     :bg (when is-cur (egaf-xyz-ui--sky-wash st 0.07))
     :hover-style (unless is-cur
                    (list :bg (egaf-style-get st :surface-hover)))
     :dom-item (when dom-collection
                 (list :collection dom-collection
                       :item-id eid
                       :index idx
                       :object ep
                       :on-activate
                       (lambda ()
                         (egaf-xyz-api-play-episode cl app ep source-list))))
     :on-click (lambda (_e)
                 (egaf-xyz-ui--open-episode-player app ep source-list 'shownotes))
     :on-context-menu (lambda (ev)
                        (egaf-xyz-ui--episode-context-menu app ev ep source-list))
     ;; Optional Chart Rank (`1`, `2`, `3` accented)
     (when ranked
       (egaf-box :width 24.0 :align 'center :flex-shrink 0.0
         (egaf-text (format "%d" (1+ idx))
                    :size 16.5 :weight 'bold :font (egaf-xyz-ui--num-font st)
                    :color (if (< idx 3)
                               (egaf-xyz-ui--sky st)
                             (egaf-style-get st :text-subtle))
                    :ellipsis nil)))
     ;; Rounded-square Real Cover (`56x56`, `r=9`, crisp & compact)
     (egaf-xyz-ui--cover-box st (plist-get ep :cover)
                             :size (if compact-p 48.0 56.0)
                             :radius 9.0
                             :title (if (string-empty-p pod-title)
                                        (plist-get ep :title)
                                      pod-title)
                             :color pod-color)
     ;; Center Stack: Muted Podcast Link -> 2-Line Bold Title -> Shownotes / Meta
     (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
       (if (or hide-podcast (string-empty-p pod-title))
           (egaf-text (egaf-xyz-ui--short-date (plist-get ep :pub-date))
                      :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis nil)
         (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
           (egaf-box :id (intern (format "xyz-ep-pod-%s-%d" pfx idx))
                     :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (when (and (stringp pid) (not (string-empty-p pid)))
                                   (egaf-xyz-ui--open-podcast
                                    app (list :pid pid :title pod-title
                                              :cover (plist-get ep :cover)
                                              :color pod-color))))
             (egaf-text pod-title :size 12.5 :weight 'medium
                        :color (egaf-style-get st :text-muted) :ellipsis t))
           (unless (string-empty-p (or (plist-get ep :pub-date) ""))
             (egaf-text (concat "· " (egaf-xyz-ui--short-date (plist-get ep :pub-date)))
                        :size 11.5 :color (egaf-style-get st :text-subtle)
                        :flex-shrink 0.0 :ellipsis nil))))
       (egaf-text (or (plist-get ep :title) "未命名单集")
                  :width 'fill :size (if compact-p 14.0 15.5) :weight 'bold
                  :line-height 1.34
                  :color (if is-cur
                             (egaf-xyz-ui--sky st)
                           (egaf-style-get st :text))
                  :wrap t :max-lines 2)
       (when (and (not compact-p) (not (string-empty-p summary)))
         (egaf-text summary
                    :width 'fill :size 12.5 :line-height 1.4
                    :color (egaf-style-get st :text-secondary)
                    :ellipsis t))
       (egaf-hstack :gap 8.0 :align 'center :wrap t :overflow 'hidden
         (when tag-text
           (egaf-text tag-text :size 12.0 :weight 'medium
                      :color (egaf-style-get st :text-muted) :ellipsis nil))
         (egaf-text (egaf-xyz-ui--short-minutes dur)
                    :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis nil)
         (when (> play-cnt 0)
           (egaf-text (format "· %s 播放" (egaf-xyz-api-format-count play-cnt))
                      :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis nil))
         (when (and (> cm-cnt 0) (not compact-p))
           (egaf-box :id (intern (format "xyz-ep-cm-%s-%d" pfx idx))
                     :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (egaf-xyz-ui--open-episode-player
                                  app ep source-list 'comments))
             (egaf-text (format "· %s 评论" (egaf-xyz-api-format-count cm-cnt))
                        :size 12.0 :color (egaf-style-get st :text-muted)
                        :ellipsis nil)))
         (when local-p
           (egaf-text "· 已缓存" :size 11.5 :color (egaf-xyz-ui--sky st)
                      :ellipsis nil))
         (cond
          (done-p
           (egaf-text "· 已听完" :size 11.5 :color (egaf-style-get st :text-subtle)
                      :ellipsis nil))
          (resumable-p
           (egaf-text (format "· 已听 %s" (egaf-xyz-api-format-sec prog))
                      :size 11.5 :font (egaf-xyz-ui--num-font st) :weight 'medium
                      :color (egaf-xyz-ui--sky st) :ellipsis nil)))))
     ;; Right: Circular 36x36 Pale-Sky Play Button (`product-discover.png'!)
     (egaf-xyz-ui--circle-play-btn
      st playing-p
      :id (intern (format "xyz-ep-play-%s-%d" pfx idx))
      :size 36.0
      :on-click (lambda (ev)
                  (egaf-stop-propagation ev)
                  (if is-cur
                      (egaf-xyz-api-toggle-play cl app)
                    (egaf-xyz-api-play-episode cl app ep source-list)))))))

(cl-defun egaf-xyz-ui--episode-sheet (app st episodes &key id prefix ranked
                                          hide-podcast cw empty-title empty-sub
                                          dom-collection dom-editable on-dom-commit)
  "Render clean Xiaoyuzhou episode list with subtle inset hairline dividers."
  (let* ((cl (egaf-xyz-ui--client app))
         (cur-ep (egaf-get app :current-episode))
         (cur-eid (and cur-ep (plist-get cur-ep :eid)))
         (vis-eps (if (and dom-collection (fboundp 'egaf-dom-draft-items))
                      (egaf-dom-draft-items app dom-collection episodes)
                    episodes))
         (dom-desc
          (when dom-collection
            (list :role 'collection
                  :collection dom-collection
                  :title (format "%s" dom-collection)
                  :items episodes
                  :get-id (lambda (e i) (or (plist-get e :eid) i))
                  :format-item (lambda (e i)
                                 (egaf-xyz-dom-format-episode e i cur-eid))
                  :editable dom-editable
                  :on-activate (lambda (e _i)
                                 (egaf-xyz-api-play-episode cl app e episodes))
                  :on-commit on-dom-commit))))
    (if (null vis-eps)
        (egaf-box :id id :width 'fill :padding '(28 20) :radius 16.0
                  :bg (egaf-style-get st :bg-subtle)
          (egaf-ui-empty-state (or empty-title "暂无单集")
                            :subtitle (or empty-sub "稍后刷新或去发现页看看")
                            :icon 'radio))
      (egaf-vstack
       :id id :width 'fill
       :dom dom-desc
       (cl-loop for ep in vis-eps
                for idx from 0
                append
                (delq nil
                      (list
                       (when (> idx 0)
                         (egaf-box :width 'fill :padding '(0 10 0 84)
                           (egaf-divider :color (egaf-style-get st :border-subtle))))
                       (egaf-xyz-ui--episode-row
                        app st ep idx
                        :prefix (or prefix "sheet")
                        :source-list vis-eps
                        :ranked ranked
                        :hide-podcast hide-podcast
                        :cw cw
                        :dom-collection dom-collection))))))))

;;;; Tab 1: `发现` (`精选` · `榜单` · `播客寻宝` + Tilted Planet Refresh)

(defun egaf-xyz-ui--discover-typo-tab (app st sym label)
  "Render Xiaoyuzhou's large typographic `精选 / 榜单 / 播客寻宝' heading tab."
  (let* ((cat-id (egaf-get app :discover-cat-id))
         (active (and (null cat-id)
                      (eq (egaf-get app :discover-sub 'picks) sym))))
    (egaf-box
     :key (format "dsub-%s" sym)
     :id (intern (format "xyz-disc-sub-%s" sym))
     :padding '(2 4) :cursor 'hand :focusable t
     :on-click (lambda (_e)
                 (egaf-batch
                   (egaf-set app :discover-cat "全部")
                   (egaf-set app :discover-cat-id nil)
                   (egaf-set app :discover-sub sym)))
     (egaf-text label
                :size (if active 22.0 19.0)
                :weight (if active 'bold 'medium)
                :color (if active
                           (egaf-style-get st :text)
                         (egaf-style-get st :text-subtle))
                :ellipsis nil))))

(defun egaf-xyz-ui--editorial-pick-card (app st ep idx source-list)
  "Render Xiaoyuzhou `编辑精选' card with real cover, circular `▶' & quote box."
  (let* ((cl (egaf-xyz-ui--client app))
         (pid (plist-get ep :pid))
         (pod-title (or (plist-get ep :podcast-title) "编辑精选"))
         (pod-color (or (plist-get ep :podcast-color) ""))
         (quote-txt (let ((q (string-trim (or (plist-get ep :pick-comment) ""))))
                      (if (not (string-empty-p q))
                          q
                        (or (plist-get ep :summary) "小宇宙编辑部每日精选单集"))))
         (cur-ep (egaf-get app :current-episode))
         (is-cur (and cur-ep (equal (plist-get ep :eid) (plist-get cur-ep :eid))))
         (playing-p (and is-cur (eq (egaf-get app :play-state) 'playing))))
    (egaf-vstack
     :key (format "pick-%s" (plist-get ep :eid))
     :id (intern (format "xyz-pick-card-%d" idx))
     :width 'fill :padding '(16 16) :gap 12.0 :radius 16.0 :cursor 'hand
     :bg (egaf-style-get st :bg-subtle)
     :hover-style (list :bg (egaf-style-get st :surface-hover))
     :on-click (lambda (_e)
                 (egaf-xyz-ui--open-episode-player app ep source-list 'shownotes))
     :on-context-menu (lambda (ev)
                        (egaf-xyz-ui--episode-context-menu app ev ep source-list))
     (egaf-hstack :width 'fill :gap 12.0 :align 'center
       (egaf-xyz-ui--cover-box st (plist-get ep :cover)
                               :size 60.0 :radius 10.0
                               :title pod-title :color pod-color)
       (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
         (egaf-box :cursor 'hand
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (when (and (stringp pid) (not (string-empty-p pid)))
                                 (egaf-xyz-ui--open-podcast
                                  app (list :pid pid :title pod-title
                                            :cover (plist-get ep :cover)
                                            :color pod-color))))
           (egaf-text pod-title :size 12.0 :weight 'medium
                      :color (egaf-style-get st :text-muted) :ellipsis t))
         (egaf-text (or (plist-get ep :title) "")
                    :width 'fill :size 14.5 :weight 'bold :line-height 1.34
                    :color (egaf-style-get st :text) :wrap t :max-lines 2))
       (egaf-xyz-ui--circle-play-btn
        st playing-p
        :id (intern (format "xyz-pick-play-%d" idx))
        :size 34.0
        :on-click (lambda (ev)
                    (egaf-stop-propagation ev)
                    (if is-cur
                        (egaf-xyz-api-toggle-play cl app)
                      (egaf-xyz-api-play-episode cl app ep source-list)))))
     ;; Listener / Editor Highlight Quote Box
     (egaf-hstack :width 'fill :padding '(10 12) :gap 8.0 :radius 10.0
                  :bg (egaf-xyz-ui--sheet-bg st)
       (egaf-box :width 3.0 :height 28.0 :radius 99.0 :flex-shrink 0.0
                 :bg (egaf-xyz-ui--sky st))
       (egaf-text (format "“%s”" quote-txt)
                  :flex 1.0 :size 12.0 :line-height 1.45
                  :color (egaf-style-get st :text-secondary)
                  :wrap t :max-lines 2))
     (egaf-text (format "编辑精选 · %s · %s 播放"
                        (egaf-xyz-ui--short-minutes (plist-get ep :duration))
                        (egaf-xyz-api-format-count (plist-get ep :play-count)))
                :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t))))

(defun egaf-xyz-ui--podcast-planet-card (app st pod idx)
  "Render Xiaoyuzhou `播客寻宝' podcast card with real cover & subscribe pill."
  (let* ((cl (egaf-xyz-ui--client app))
         (sub-p (plist-get pod :subscribed))
         (title (or (plist-get pod :title) "未命名播客"))
         (color (or (plist-get pod :color) "")))
    (egaf-vstack
     :key (format "pod-%s" (plist-get pod :pid))
     :id (intern (format "xyz-pod-card-%d" idx))
     :width 'fill :padding '(14 15) :gap 10.0 :radius 14.0 :cursor 'hand
     :bg (egaf-style-get st :bg-subtle)
     :hover-style (list :bg (egaf-style-get st :surface-hover))
     :on-click (lambda (_e) (egaf-xyz-ui--open-podcast app pod))
     (egaf-hstack :width 'fill :gap 12.0 :align 'center
       (egaf-xyz-ui--cover-box st (plist-get pod :cover)
                               :size 60.0 :radius 10.0
                               :title title :color color)
       (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
         (egaf-text title :size 14.5 :weight 'bold
                    :color (egaf-style-get st :text) :ellipsis t)
         (egaf-text (or (plist-get pod :author) "小宇宙播客")
                    :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis t)
         (egaf-text (format "%d 集 · %s 订阅"
                            (or (plist-get pod :episode-count) 0)
                            (egaf-xyz-api-format-count
                             (plist-get pod :subscription-count)))
                    :size 11.0 :color (egaf-style-get st :text-subtle) :ellipsis t))
       (egaf-ui-button (if sub-p "已订阅" "+ 订阅")
                    :id (intern (format "xyz-pod-sub-%d" idx))
                    :variant (if sub-p 'ghost 'secondary)
                    :size 'xs :radius 999.0
                    :on-click (lambda (ev)
                                (egaf-stop-propagation ev)
                                (egaf-xyz-api-toggle-subscribe cl app pod))))
     (unless (string-empty-p (or (plist-get pod :brief) ""))
       (egaf-text (plist-get pod :brief)
                  :width 'fill :size 12.0 :line-height 1.42
                  :color (egaf-style-get st :text-secondary)
                  :wrap t :max-lines 2)))))

(defun egaf-xyz-ui--render-category-channel (app st cw)
  "Render active Xiaoyuzhou Category Channel (`近期热门' · `为你推荐' · `全部')."
  (let* ((cl (egaf-xyz-ui--client app))
         (cat-name (or (egaf-get app :discover-cat) "分类"))
         (cat-id (egaf-get app :discover-cat-id))
         (pods (egaf-get app :category-podcasts))
         (eps (egaf-get app :category-episodes))
         (more (egaf-get app :category-more))
         (loading (egaf-get app :category-loading)))
    (egaf-vstack :id 'xyz-category-channel :width 'fill :gap 18.0
      (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0 :wrap t
        (egaf-hstack :gap 8.0 :align 'center
          (egaf-text (format "分类频道 · %s" cat-name)
                     :size 18.0 :weight 'bold
                     :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-ui-button "返回全部"
                       :id 'xyz-cat-reset-btn :variant 'ghost :size 'xs
                       :radius 999.0
                       :on-click (lambda (_e)
                                   (egaf-xyz-api-load-category cl app "all" "全部"))))
        (egaf-ui-segmented
         (list '(hot "近期热门") '(recommend "为你推荐") '(all "全部节目"))
         :id 'xyz-cat-tabs :bind :category-tab :item-width 82.0
         :on-change (lambda (next)
                      (egaf-xyz-api-load-category cl app cat-id cat-name next))))
      (if (and loading (null pods) (null eps))
          (egaf-ui-skeleton :height 84.0 :lines 4 :gap 14.0 :animate t)
        (egaf-vstack :width 'fill :gap 18.0
          (when pods
            (egaf-vstack :width 'fill :gap 10.0
              (egaf-xyz-ui--sky-section-title
               st (format "%s · 精选播客 (%d)" cat-name (length pods)))
              (egaf-grid :id 'xyz-cat-pods-grid :width 'fill
                         :cols (egaf-xyz-ui--cols-for cw 3 256.0) :gap 14.0
                (cl-loop for p in pods
                         for idx from 0
                         collect (egaf-xyz-ui--podcast-planet-card
                                  app st p (+ 100 idx))))))
          (when eps
            (egaf-vstack :width 'fill :gap 8.0
              (egaf-xyz-ui--sky-section-title
               st (format "%s · 推荐单集 (%d)" cat-name (length eps)))
              (egaf-xyz-ui--episode-sheet
               app st eps
               :id 'xyz-cat-eps-sheet :prefix "catep" :cw cw)))
          (when (and (null pods) (null eps))
            (egaf-ui-empty-state "该分类下暂无节目"
                              :subtitle "切换「全部节目」或选择其他分类看看"
                              :icon 'radio))
          (when more
            (egaf-hstack :width 'fill :justify 'center :padding '(4 0)
              (egaf-ui-button (if loading "加载中…" "加载更多分类节目")
                           :id 'xyz-cat-more-btn :variant 'secondary :size 'sm
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-xyz-api-load-more-category cl app))))))))))

(defun egaf-xyz-ui--render-discover (app st cw)
  "Render Tab 1 `发现' matching official Xiaoyuzhou `product-discover.png'."
  (let* ((cl (egaf-xyz-ui--client app))
         (dsub (egaf-get app :discover-sub 'picks))
         (cats (or (egaf-get app :categories)
                   '((:id "all" :name "全部"))))
         (cur-cat (or (egaf-get app :discover-cat) "全部"))
         (cur-cat-id (egaf-get app :discover-cat-id))
         (picks (or (egaf-get app :editor-picks)
                    (cl-subseq (or (egaf-get app :discover-episodes) nil)
                               0 (min 3 (length (egaf-get app :discover-episodes))))))
         (lpicks (egaf-get app :listener-picks))
         (chart-tab (egaf-get app :chart-tab 'hot))
         (chart-eps (pcase chart-tab
                      ('trending (egaf-get app :chart-trending))
                      ('new-star (egaf-get app :chart-new-star))
                      (_         (egaf-get app :chart-hot))))
         (pods (egaf-get app :discover-podcasts))
         (disc-eps (or (egaf-get app :discover-episodes) chart-eps))
         (pad-x (if (< cw 600.0) 14.0 26.0)))
    (egaf-scroll :key 'xyz-discover-scroll :scroll-id 'xyz-discover-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 8 pad-x 22 pad-x) :gap 18.0
        ;; Official Xiaoyuzhou Large Typographic Sub-Tabs + Tilted Planet Refresh
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-hstack :gap 16.0 :align 'end
            (egaf-xyz-ui--discover-typo-tab app st 'picks "精选")
            (egaf-xyz-ui--discover-typo-tab app st 'charts "榜单")
            (egaf-xyz-ui--discover-typo-tab app st 'podcasts "播客寻宝"))
          (egaf-box :id 'xyz-discover-refresh-btn :padding 4.0 :radius 999.0
                    :cursor 'hand :focusable t
                    :tooltip "点击星球换一批推荐"
                    :hover-style (list :bg (egaf-style-get st :surface-hover))
                    :on-click (lambda (_e)
                                (egaf-xyz-api-refresh-discover cl app))
            (egaf-xyz-ui--planet-mark st 30.0)))

        ;; Full 19+ Category Capsules Strip (zero truncation!)
        (egaf-hstack :id 'xyz-cat-strip :width 'fill :gap 6.0 :align 'center :wrap t
          (cl-loop for c in cats
                   for idx from 0
                   for cid = (plist-get c :id)
                   for nm = (plist-get c :name)
                   for active = (if cur-cat-id
                                    (equal cid cur-cat-id)
                                  (equal nm cur-cat))
                   collect
                   (let ((target-id cid)
                         (target-nm nm))
                     (egaf-ui-button
                      nm
                      :key (format "cat-%s" cid)
                      :id (intern (format "xyz-cat-%d" idx))
                      :variant (if active 'secondary 'ghost)
                      :active active
                      :size 'xs :radius 999.0
                      :on-click (lambda (_e)
                                  (egaf-xyz-api-load-category
                                   cl app target-id target-nm))))))

        (if cur-cat-id
            (egaf-xyz-ui--render-category-channel app st cw)
          (pcase dsub
            ('charts
             (egaf-vstack :width 'fill :gap 12.0
               (egaf-xyz-ui--sky-section-title
                st "小宇宙榜单"
                (egaf-ui-segmented
                 '((hot "最热榜") (trending "锋芒榜") (new-star "新星榜"))
                 :id 'xyz-chart-tabs :bind :chart-tab :item-width 74.0))
               (egaf-xyz-ui--episode-sheet
                app st chart-eps
                :id 'xyz-chart-sheet :prefix "chart" :ranked t :cw cw)))
            ('podcasts
             (egaf-vstack :width 'fill :gap 12.0
               (egaf-xyz-ui--sky-section-title
                st (format "播客寻宝 · 发现新星球 (%d)" (length pods)))
               (if (null pods)
                   (egaf-ui-empty-state "正在探索新播客星球…"
                                     :subtitle "点击右上角小宇宙图标可刷新推荐"
                                     :icon 'radio)
                 (egaf-grid :id 'xyz-pods-grid :width 'fill
                            :cols (egaf-xyz-ui--cols-for cw 3 256.0) :gap 14.0
                   (cl-loop for p in pods
                            for idx from 0
                            collect (egaf-xyz-ui--podcast-planet-card app st p idx))))))
            (_
             (egaf-vstack :width 'fill :gap 22.0
               ;; 1. 今日编辑精选
               (when picks
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-xyz-ui--sky-section-title st "今日编辑精选")
                   (egaf-grid :id 'xyz-picks-grid :width 'fill
                              :cols (egaf-xyz-ui--cols-for cw 3 276.0) :gap 14.0
                     (cl-loop for ep in (cl-subseq picks 0 (min 3 (length picks)))
                              for idx from 0
                              collect (egaf-xyz-ui--editorial-pick-card
                                       app st ep idx picks)))))
               ;; 2. 为你推荐 · 大家都在听
               (when disc-eps
                 (egaf-vstack :width 'fill :gap 8.0
                   (egaf-xyz-ui--sky-section-title
                    st "为你推荐 · 大家都在听"
                    (egaf-ui-button "换一批"
                                 :id 'xyz-recommend-more-btn
                                 :variant 'ghost :size 'xs
                                 :icon 'refresh :radius 999.0
                                 :on-click (lambda (_e)
                                             (egaf-xyz-api-refresh-discover cl app))))
                   (egaf-xyz-ui--episode-sheet
                    app st (cl-subseq disc-eps 0 (min 12 (length disc-eps)))
                    :id 'xyz-discover-sheet :prefix "disc" :cw cw)))
               ;; 3. TA 们的喜欢 (Real listener story picks!)
               (when lpicks
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-xyz-ui--sky-section-title st "TA 们的喜欢")
                   (egaf-grid :id 'xyz-listener-picks-grid :width 'fill
                              :cols (egaf-xyz-ui--cols-for cw 3 276.0) :gap 14.0
                     (cl-loop for ep in (cl-subseq lpicks 0 (min 3 (length lpicks)))
                              for idx from 0
                              collect (egaf-xyz-ui--editorial-pick-card
                                       app st ep (+ 10 idx) lpicks)))))
               ;; 4. 小宇宙榜单预览
               (egaf-vstack :width 'fill :gap 10.0
                 (egaf-xyz-ui--sky-section-title
                  st "小宇宙热榜"
                  (egaf-hstack :gap 8.0 :align 'center
                    (egaf-ui-segmented
                     '((hot "最热榜") (trending "锋芒榜") (new-star "新星榜"))
                     :id 'xyz-chart-tabs :bind :chart-tab :item-width 74.0)
                    (egaf-ui-button "完整榜单"
                                 :id 'xyz-goto-charts-btn :variant 'ghost :size 'xs
                                 :radius 999.0
                                 :on-click (lambda (_e)
                                             (egaf-set app :discover-sub 'charts)))))
                 (egaf-xyz-ui--episode-sheet
                  app st (cl-subseq chart-eps 0 (min 6 (length chart-eps)))
                  :id 'xyz-chart-sheet :prefix "chart" :ranked t :cw cw))
               ;; 5. 播客寻宝
               (when pods
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-xyz-ui--sky-section-title
                    st "播客寻宝"
                    (egaf-ui-button "全部节目"
                                 :id 'xyz-goto-pods-btn :variant 'ghost :size 'xs
                                 :radius 999.0
                                 :on-click (lambda (_e)
                                             (egaf-set app :discover-sub 'podcasts))))
                   (egaf-grid :id 'xyz-pods-grid :width 'fill
                              :cols (egaf-xyz-ui--cols-for cw 3 256.0) :gap 14.0
                     (cl-loop for p in (cl-subseq pods 0 (min 6 (length pods)))
                              for idx from 0
                              collect (egaf-xyz-ui--podcast-planet-card
                                       app st p idx)))))))))))))

;;;; Tab 2: `订阅` (Square Podcast Cover Wall `hero-phone-right.png' + Timeline)

(defun egaf-xyz-ui--subscription-shelf (app st subs cw)
  "Render compact single-row Xiaoyuzhou `我的订阅' strip via `egaf-ui-fold-strip'."
  (let* ((cl (egaf-xyz-ui--client app))
         (filter (egaf-get app :sub-filter 'all))
         (sub-sort (egaf-get app :sub-sort 'updated))
         (sort-loading (egaf-get app :sub-sort-loading))
         (stats (egaf-get app :user-stats))
         (all-subs (if (fboundp 'egaf-dom-draft-items)
                       (egaf-dom-draft-items app 'subscriptions subs)
                     subs))
         (vis-subs (if (eq filter 'starred)
                       (cl-remove-if-not (lambda (p) (plist-get p :starred)) all-subs)
                     all-subs))
         (total-cnt (if (eq filter 'starred)
                        (length vis-subs)
                      (max (length all-subs)
                           (or (and stats (plist-get stats :subscription-count)) 0))))
         (base-sz (float (or (and (boundp 'egaf-xyz-subscription-icon-size)
                                  (numberp egaf-xyz-subscription-icon-size)
                                  egaf-xyz-subscription-icon-size)
                             48.0)))
         (tile-sz (max 36.0 (if (< cw 500.0) (- base-sz 4.0) base-sz)))
         (cell-w (+ tile-sz 10.0))
         (gap-x 8.0)
         (pad-x (if (< cw 600.0) 28.0 52.0))
         (sort-controls
          (egaf-hstack :gap 4.0 :align 'center
            (cl-loop for (mode lbl) in '((updated "最近更新")
                                         (subscribed "订阅时间")
                                         (starred "星标置顶"))
                     for act = (eq sub-sort mode)
                     collect
                     (let ((target-mode mode))
                       (egaf-ui-button
                        (if (and act sort-loading) (concat lbl "…") lbl)
                        :key (format "subsort-%s" mode)
                        :id (intern (format "xyz-sub-sort-%s" mode))
                        :variant (if act 'secondary 'ghost)
                        :active act
                        :size 'xs :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-api-load-subscriptions
                                     cl app target-mode))))))))
    (egaf-vstack
     :width 'fill :gap 8.0
     :dom (list :role 'collection
                :collection 'subscriptions
                :title "我的订阅"
                :items subs
                :get-id (lambda (p i) (or (plist-get p :pid) i))
                :format-item #'egaf-xyz-dom-format-podcast
                :editable t
                :on-commit (lambda (diff rb)
                             (egaf-xyz-dom-commit-subscriptions cl app diff rb)))
     (if (null vis-subs)
         (egaf-vstack :id 'xyz-sub-shelf :width 'fill :gap 8.0
           (egaf-hstack :width 'fill :justify 'between :align 'center
             (egaf-text (if (eq filter 'starred) "星标常听 (0)" "我的订阅 (0)")
                        :size 14.5 :weight 'bold :color (egaf-style-get st :text))
             sort-controls)
           (egaf-text (if (eq filter 'starred)
                          "暂未设置星标常听播客，右键任意已订阅播客即可设为星标。"
                        "暂未订阅播客，去「发现」页点 + 订阅喜欢的节目。")
                      :size 12.5 :color (egaf-style-get st :text-muted)))
       (egaf-ui-fold-strip
        :key 'xyz-sub-fold-strip
        :id 'xyz-sub-shelf
        :toggle-id 'xyz-sub-expand-btn
        :bind :sub-shelf-expanded
        :expanded (eq filter 'starred)
        :title (if (eq filter 'starred) "星标常听" "我的订阅")
        :title-color (egaf-style-get st :text)
        :count total-cnt
        :header-right (unless (< cw 520.0) sort-controls)
        :expand-format "展开全部 %d 档"
        :collapse-label "收起列表"
        :container-width (- cw pad-x)
        :item-width cell-w
        :gap gap-x :row-gap 8.0
        :collapsed-rows 1
        :items vis-subs
        :render-item
        (lambda (pod idx)
          (let ((target-pod pod))
            (egaf-vstack
             :key (format "shelf-%s" (plist-get pod :pid))
             :id (intern (format "xyz-sub-card-%d" idx))
             :width cell-w :padding '(3 2) :radius 8.0
             :gap 4.0 :align 'center :cursor 'hand
             :hover-style (list :bg (egaf-style-get st :surface-hover))
             :dom-item (list :collection 'subscriptions
                             :item-id (plist-get pod :pid)
                             :index idx
                             :object pod)
             :on-click (lambda (_e)
                         (egaf-xyz-ui--open-podcast app target-pod))
             :on-context-menu
             (lambda (ev)
               (let ((star-p (plist-get target-pod :starred)))
                 (egaf-ui-popup-menu
                  app ev
                  (list
                   (list "进入播客主页"
                         (lambda () (egaf-xyz-ui--open-podcast app target-pod))
                         :icon 'radio)
                   (list (if star-p "取消星标常听" "设为星标常听")
                         (lambda () (egaf-xyz-api-toggle-star cl app target-pod))
                         :icon (if star-p 'star 'star-filled))
                   'separator
                   (list "取消订阅该播客"
                         (lambda () (egaf-xyz-api-toggle-subscribe cl app target-pod))
                         :icon 'close :danger t)))))
             (egaf-xyz-ui--cover-box
              st (plist-get pod :cover)
              :size tile-sz :radius 9.0
              :title (plist-get pod :title)
              :color (plist-get pod :color)
              :star-badge (plist-get pod :starred)
              :badge-dot (plist-get pod :has-unread))
             (egaf-text (or (plist-get pod :title) "")
                        :width (- cell-w 2.0) :size 11.0 :align 'center
                        :color (egaf-style-get st :text-secondary)
                        :ellipsis t)))))))))

(defun egaf-xyz-ui--render-subscriptions (app st cw)
  "Render Tab 2 `订阅': Square Cover Grid + Chronological Updates Feed."
  (let* ((cl (egaf-xyz-ui--client app))
         (logged-in (egaf-get app :logged-in))
         (subs (egaf-get app :subscriptions))
         (inbox (egaf-get app :inbox))
         (filter (egaf-get app :sub-filter 'all))
         (starred-pids (cl-loop for p in subs
                                when (plist-get p :starred)
                                collect (plist-get p :pid)))
         (filtered
          (pcase filter
            ('starred
             (cl-remove-if-not
              (lambda (e) (member (plist-get e :pid) starred-pids))
              inbox))
            ('unplayed
             (cl-remove-if (lambda (e) (plist-get e :is-finished)) inbox))
            (_ inbox)))
         (more (egaf-get app :inbox-more))
         (pad-x (if (< cw 600.0) 14.0 26.0)))
    (egaf-scroll :key 'xyz-sub-scroll :scroll-id 'xyz-sub-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 18.0
        (unless logged-in
          (egaf-hstack :width 'fill :padding '(10 14) :radius 12.0
                       :justify 'between :align 'center
                       :bg (egaf-style-get st :bg-subtle)
                       :border (egaf-style-get st :border-subtle) :border-width 1.0
            (egaf-text "当前展示公开热门节目；登录小宇宙可同步你的个人订阅与收听进度"
                       :flex 1.0 :size 12.0 :color (egaf-style-get st :text-secondary)
                       :ellipsis t)
            (egaf-ui-button "扫码登录" :id 'xyz-sub-login-btn
                         :variant 'cta :size 'xs :radius 999.0
                         :on-click (lambda (_e) (egaf-xyz-ui--open-login app)))))

        (egaf-xyz-ui--subscription-shelf app st subs cw)
        (egaf-divider :color (egaf-style-get st :border-subtle))

        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
          (egaf-hstack :gap 6.0 :align 'center
            (egaf-ui-button "全部更新"
                         :id 'xyz-sub-filter-all :size 'xs :radius 999.0
                         :variant (if (eq filter 'all) 'secondary 'ghost)
                         :active (eq filter 'all)
                         :on-click (lambda (_e) (egaf-set app :sub-filter 'all)))
            (egaf-ui-button "星标常听"
                         :id 'xyz-sub-filter-starred :size 'xs :radius 999.0
                         :icon 'star
                         :variant (if (eq filter 'starred) 'secondary 'ghost)
                         :active (eq filter 'starred)
                         :on-click (lambda (_e) (egaf-set app :sub-filter 'starred)))
            (egaf-ui-button "未听完"
                         :id 'xyz-sub-filter-unplayed :size 'xs :radius 999.0
                         :variant (if (eq filter 'unplayed) 'secondary 'ghost)
                         :active (eq filter 'unplayed)
                         :on-click (lambda (_e) (egaf-set app :sub-filter 'unplayed))))
          (when filtered
            (egaf-ui-button "连播最新"
                         :id 'xyz-play-latest-btn :variant 'secondary
                         :size 'xs :icon 'play :radius 999.0
                         :on-click (lambda (_e)
                                     (egaf-xyz-api-play-episode
                                      cl app (car filtered) filtered)))))

        (egaf-xyz-ui--episode-sheet
         app st filtered
         :id 'xyz-inbox-sheet :prefix "inbox" :cw cw
         :dom-collection 'inbox
         :empty-title "该筛选下暂无更新"
         :empty-sub "切换到「全部更新」查看全部订阅单集")

        (when more
          (egaf-hstack :width 'fill :justify 'center :padding '(4 0)
            (egaf-ui-button (if (egaf-get app :inbox-loading) "加载中…" "加载更多更新")
                         :id 'xyz-inbox-more-btn :variant 'secondary :size 'sm
                         :radius 999.0
                         :on-click (lambda (_e)
                                     (egaf-xyz-api-load-more-inbox cl app)))))))))

;;;; Tab 3: `个人` (Listening Stats Bar Chart `product-stats.png' + Stickers)

(defun egaf-xyz-ui--mileage-hero-card (app st subs cw)
  "Render official Xiaoyuzhou `Listening Stats' hero & 100% real bar chart."
  (let* ((cl (egaf-xyz-ui--client app))
         (logged-in (egaf-get app :logged-in))
         (acct (egaf-get app :account))
         (stats (egaf-get app :user-stats))
         (mtab (egaf-get app :mileage-tab 'total))
         (total-sec (or (and stats (plist-get stats :total-played-seconds)) 0))
         (d30-sec (or (and stats (plist-get stats :last-thirty-day-seconds)) 0))
         (d7-sec (or (and stats (plist-get stats :last-seven-day-seconds)) 0))
         (active-sec (pcase mtab
                       ('thirty-days d30-sec)
                       ('seven-days  d7-sec)
                       (_            total-sec)))
         (hrs (/ (max 0 (round (float active-sec))) 3600))
         (mins (/ (mod (max 0 (round (float active-sec))) 3600) 60))
         (sub-cnt (max (length subs)
                       (or (and stats (plist-get stats :subscription-count)) 0)))
         (tagline (string-trim (or (and stats (plist-get stats :tagline)) "")))
         (nick (or (and acct (plist-get acct :nickname))
                   (if logged-in "小宇宙听友" "访客听友")))
         (bio (or (and acct (plist-get acct :bio)) "在 Emacs 里漫游播客小宇宙"))
         (loc (or (and acct (plist-get acct :ip-loc)) ""))
         (raw-ranked (pcase mtab
                       ('thirty-days (egaf-get app :mileage-30d))
                       ('seven-days  (egaf-get app :mileage-7d))
                       (_            (egaf-get app :mileage-total))))
         (real-ranked (cl-remove-if-not
                       (lambda (p)
                         (and (numberp (plist-get p :played-seconds))
                              (> (plist-get p :played-seconds) 0)))
                       raw-ranked))
         (m-expanded (egaf-get app :mileage-expanded))
         (m-more (and (eq mtab 'total) (egaf-get app :mileage-total-more)))
         (m-loading (egaf-get app :mileage-loading))
         (shown-pods (if m-expanded
                         real-ranked
                       (cl-subseq real-ranked 0 (min 5 (length real-ranked)))))
         (max-psec (float (max 1 (if real-ranked
                                     (apply #'max
                                            (mapcar (lambda (p)
                                                      (or (plist-get p :played-seconds) 0))
                                                    real-ranked))
                                   1))))
         (max-bar-w (max 116.0 (min 340.0 (* 0.46 cw)))))
    (egaf-vstack
     :id 'xyz-mileage-card :width 'fill :padding '(18 20) :gap 16.0 :radius 18.0
     :bg (egaf-style-get st :bg-subtle)
     ;; Profile Row
     (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
       (egaf-hstack :gap 12.0 :align 'center :overflow 'hidden
         (egaf-xyz-ui--cover-box st (and acct (plist-get acct :avatar))
                                 :size 46.0 :radius 999.0
                                 :title nick :color "#25B4E5")
         (egaf-vstack :gap 2.0 :overflow 'hidden
           (egaf-hstack :gap 6.0 :align 'center
             (egaf-text nick :size 16.0 :weight 'bold
                        :color (egaf-style-get st :text) :ellipsis t)
             (unless (string-empty-p loc)
               (egaf-ui-badge loc :size 'xs :variant 'neutral :style st)))
           (egaf-text (if (and logged-in (> sub-cnt 0))
                          (format "%s  ·  已订阅 %d 档播客"
                                  (if (string-empty-p bio) "小宇宙听友" bio)
                                  sub-cnt)
                        bio)
                      :size 12.0 :color (egaf-style-get st :text-muted)
                      :ellipsis t)))
       (egaf-ui-button (if logged-in "账号管理" "扫码登录")
                    :id 'xyz-profile-auth-btn
                    :variant (if logged-in 'secondary 'cta)
                    :size 'xs :radius 999.0
                    :on-click (lambda (_e) (egaf-xyz-ui--open-login app))))

     ;; Big Tabular Hours & Minutes + Planetary Rotation (`product-stats.png')
     (egaf-hstack :width 'fill :justify 'between :align 'center :gap 14.0
       (egaf-vstack :gap 4.0
         (egaf-hstack :gap 6.0 :align 'end
           (egaf-text (format "%d" hrs) :size 32.0 :weight 'bold
                      :font (egaf-xyz-ui--num-font st)
                      :color (egaf-style-get st :text) :ellipsis nil)
           (egaf-text "小时" :size 13.5 :color (egaf-style-get st :text-muted)
                      :ellipsis nil)
           (egaf-text (format "%d" mins) :size 32.0 :weight 'bold
                      :font (egaf-xyz-ui--num-font st)
                      :color (egaf-style-get st :text) :ellipsis nil)
           (egaf-text "分钟" :size 13.5 :color (egaf-style-get st :text-muted)
                      :ellipsis nil))
         (egaf-text (cond
                     ((not logged-in)
                      "登录后自动同步你的小宇宙真实收听时长与常听节目分布")
                     ((not (string-empty-p tagline))
                      (format "%s   ·   近 7 天 %s   ·   近 30 天 %s"
                              tagline
                              (egaf-xyz-api-format-hours d7-sec)
                              (egaf-xyz-api-format-hours d30-sec)))
                     (t
                      (format "近 7 天 %s   ·   近 30 天 %s"
                              (egaf-xyz-api-format-hours d7-sec)
                              (egaf-xyz-api-format-hours d30-sec))))
                    :size 12.5 :color (egaf-style-get st :text-secondary) :wrap t))
       (egaf-xyz-ui--planet-mark st 48.0))

     ;; Signature Xiaoyuzhou Per-Podcast Cover-Tip Listening Bars (100% Real `/v1/mileage/list'!)
     (when logged-in
       (egaf-vstack :width 'fill :gap 10.0 :padding '(4 0 0 0)
         (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
           (egaf-text "常听播客分布" :size 12.5 :weight 'bold
                      :color (egaf-style-get st :text-muted))
           (egaf-ui-segmented
            '((total "累计") (thirty-days "近 30 天") (seven-days "近 7 天"))
            :id 'xyz-mileage-tabs :bind :mileage-tab :item-width 68.0))
         (if (null shown-pods)
             (egaf-text "该时段暂无播客收听时长记录"
                        :size 12.0 :color (egaf-style-get st :text-muted))
           (egaf-vstack :width 'fill :gap 8.0
             (cl-loop for pod in shown-pods
                      for idx from 0
                      for psec = (plist-get pod :played-seconds)
                      for ratio = (min 1.0 (max 0.0 (/ (float psec) max-psec)))
                      for bw = (+ 36.0 (* ratio (max 16.0 (- max-bar-w 36.0))))
                      collect
                      (let ((target-pod pod))
                        (egaf-hstack :key (format "sbar-%s-%s" mtab (plist-get pod :pid))
                                     :id (intern (format "xyz-mileage-bar-%d" idx))
                                     :width 'fill :gap 10.0 :align 'center
                                     :cursor 'hand
                                     :on-click (lambda (_e)
                                                 (egaf-xyz-ui--open-podcast app target-pod))
                          (egaf-hstack :width bw :height 36.0 :radius 8.0
                                       :align 'center :justify 'end
                                       :bg (egaf-xyz-ui--sky-wash st 0.18)
                            (egaf-xyz-ui--cover-box st (plist-get pod :cover)
                                                    :size 36.0 :radius 8.0
                                                    :title (plist-get pod :title)
                                                    :color (plist-get pod :color)))
                          (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                            (egaf-text (plist-get pod :title) :size 12.5 :weight 'medium
                                       :color (egaf-style-get st :text) :ellipsis t)
                            (egaf-text (egaf-xyz-api-format-hours psec)
                                       :size 11.0 :font (egaf-xyz-ui--num-font st)
                                       :color (egaf-style-get st :text-muted)
                                       :ellipsis nil)))))
             (when (or (> (length real-ranked) 5) m-more)
               (egaf-hstack :width 'fill :justify 'start :padding '(2 0 0 0)
                 (when (> (length real-ranked) 5)
                   (egaf-ui-button (if m-expanded
                                    "收起常听列表"
                                  (format "展开全部 %d 档常听播客" (length real-ranked)))
                                :id 'xyz-mileage-expand-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-update app :mileage-expanded #'not))))
                 (when (and m-expanded m-more)
                   (egaf-ui-button (if m-loading "加载中…" "加载更多收听排行")
                                :id 'xyz-mileage-more-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-xyz-api-load-more-mileage cl app)))))))))))))

(defun egaf-xyz-ui--sticker-wall (app st stickers cw)
  "Render Xiaoyuzhou `我的贴纸特藏' badge grid with full paginated stickers."
  (when stickers
    (let* ((expanded (egaf-get app :stickers-expanded))
           (total (max (length stickers) (or (egaf-get app :stickers-total) 0)))
           (preview-cnt 8)
           (shown (if expanded
                      stickers
                    (cl-subseq stickers 0 (min preview-cnt (length stickers))))))
      (egaf-vstack :id 'xyz-sticker-board :width 'fill :gap 10.0
        (egaf-xyz-ui--sky-section-title
         st (format "我的贴纸 (%d)" total)
         (when (> (length stickers) preview-cnt)
           (egaf-ui-button (if expanded "收起" (format "查看全部 %d 枚" total))
                        :id 'xyz-sticker-expand-btn
                        :variant 'ghost :size 'xs :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-update app :stickers-expanded #'not)))))
        (egaf-grid :width 'fill :cols (egaf-xyz-ui--cols-for cw 4 172.0) :gap 12.0
          (cl-loop for s in shown
                   for idx from 0
                   for colors = '("#25B4E5" "#FC7C04" "#10B981" "#8B5CF6")
                   for col = (nth (mod idx 4) colors)
                   collect
                   (egaf-hstack
                    :key (format "stk-%s" (plist-get s :id))
                    :id (intern (format "xyz-sticker-%d" idx))
                    :width 'fill :padding '(12 14) :gap 10.0 :radius 14.0
                    :align 'center :bg (egaf-style-get st :bg-subtle)
                    (egaf-xyz-ui--cover-box st (plist-get s :image)
                                            :size 40.0 :radius 10.0
                                            :title (plist-get s :name)
                                            :color col)
                    (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                      (egaf-text (plist-get s :name) :size 13.0 :weight 'bold
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-text (or (plist-get s :issuer) "小宇宙")
                                 :size 11.0 :color (egaf-style-get st :text-muted)
                                 :ellipsis t)))))))))

(defun egaf-xyz-ui--render-profile (app st cw)
  "Render Tab 3 `个人': Listening Stats, Cover-Tip Chart, Stickers & History."
  (let* ((cl (egaf-xyz-ui--client app))
         (ptab (egaf-get app :profile-tab 'history))
         (subs (egaf-get app :subscriptions))
         (stickers (egaf-get app :stickers))
         (fav-more (egaf-get app :favorites-more))
         (hist-more (egaf-get app :history-more))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (rows (pcase ptab
                 ('favorites (egaf-get app :favorites))
                 ('downloads (egaf-get app :downloads))
                 (_          (egaf-get app :history)))))
    (egaf-scroll :key 'xyz-profile-scroll :scroll-id 'xyz-profile-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 20.0
        (egaf-xyz-ui--mileage-hero-card app st subs cw)
        (egaf-xyz-ui--sticker-wall app st stickers cw)
        (egaf-vstack :width 'fill :gap 12.0
          (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0 :wrap t
            (egaf-ui-segmented
             '((history "收听历史") (favorites "我的收藏") (downloads "离线下载"))
             :id 'xyz-profile-tabs :bind :profile-tab :item-width 88.0
             :on-change (lambda (next)
                          (pcase next
                            ('favorites
                             (when (null (egaf-untracked (egaf-get app :favorites)))
                               (egaf-xyz-api-load-favorites cl app)))
                            ('history
                             (when (null (egaf-untracked (egaf-get app :history-loaded)))
                               (egaf-set app :history-loaded t)
                               (egaf-xyz-api-load-history cl app))))))
            (when (eq ptab 'downloads)
              (egaf-ui-button "打开下载目录"
                           :id 'xyz-open-dl-dir-btn :variant 'ghost :size 'xs
                           :icon 'folder :radius 999.0
                           :on-click (lambda (_e)
                                       (let ((d (egaf-xyz-api-download-dir)))
                                         (make-directory d t)
                                         (dired-other-window d))))))
          (pcase ptab
            ('favorites
             (egaf-vstack :width 'fill :gap 10.0
               (egaf-xyz-ui--episode-sheet
                app st rows :id 'xyz-favorites-sheet :prefix "fav" :cw cw
                :dom-collection 'favorites :dom-editable t
                :on-dom-commit (lambda (diff rb)
                                 (egaf-xyz-dom-commit-favorites cl app diff rb))
                :empty-title "暂无收藏单集"
                :empty-sub "在播放页点星标或按 f 即可收藏单集")
               (when fav-more
                 (egaf-hstack :width 'fill :justify 'center
                   (egaf-ui-button (if (egaf-get app :favorites-loading)
                                    "加载中…"
                                  "加载更多收藏")
                                :id 'xyz-favorites-more-btn
                                :variant 'secondary :size 'sm :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-xyz-api-load-more-favorites cl app)))))))
            ('downloads
             (egaf-xyz-ui--episode-sheet
              app st rows :id 'xyz-downloads-sheet :prefix "dl" :cw cw
              :dom-collection 'downloads
              :empty-title "暂无离线下载单集"
              :empty-sub "右键单集或在播放页点下载即可离线收听"))
            (_
             (egaf-vstack :width 'fill :gap 10.0
               (egaf-xyz-ui--episode-sheet
                app st rows :id 'xyz-history-sheet :prefix "hist" :cw cw
                :dom-collection 'history
                :empty-title "暂无收听历史"
                :empty-sub "收听过的单集会自动记录在这里")
               (when hist-more
                 (egaf-hstack :width 'fill :justify 'center
                   (egaf-ui-button (if (egaf-get app :history-loading)
                                    "加载中…"
                                  "加载更多收听历史")
                                :id 'xyz-history-more-btn
                                :variant 'secondary :size 'sm :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-xyz-api-load-more-history cl app)))))))))))))

;;;; Podcast Detail Page & Search Results Page

(defun egaf-xyz-ui--render-podcast-detail (app st cw)
  "Render Podcast Detail page with cover-tinted banner and episodes."
  (let* ((cl (egaf-xyz-ui--client app))
         (det (egaf-get app :podcast-detail))
         (pod (plist-get det :podcast))
         (eps (plist-get det :episodes))
         (order (or (plist-get det :order) "desc"))
         (more (plist-get det :more))
         (rel (plist-get det :related))
         (sub-p (and pod (plist-get pod :subscribed)))
         (pod-color (or (and pod (plist-get pod :color)) ""))
         (pad-x (if (< cw 600.0) 14.0 26.0)))
    (egaf-scroll :key 'xyz-pod-scroll :scroll-id 'xyz-pod-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 10 pad-x 24 pad-x) :gap 18.0
        (if (null pod)
            (egaf-ui-skeleton :height 136.0 :lines 4 :gap 12.0 :animate t)
          (egaf-vstack :width 'fill :gap 18.0
            (egaf-vstack :id 'xyz-pod-hero :width 'fill :padding '(20 22) :gap 14.0
                         :radius 18.0
                         :bg (egaf-style-get st :bg-subtle)
                         :border (egaf-style-get st :border-subtle) :border-width 1.0
              (egaf-hstack :width 'fill :gap 16.0 :align 'center :wrap (< cw 480.0)
                (egaf-xyz-ui--cover-box st (plist-get pod :cover)
                                        :size 86.0 :radius 14.0
                                        :title (plist-get pod :title)
                                        :color pod-color)
                (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
                  (egaf-text (or (plist-get pod :title) "")
                             :size 20.0 :weight 'bold
                             :color (egaf-style-get st :text) :wrap t)
                  (egaf-text (format "%s   ·   %s 订阅   ·   %d 集"
                                     (if (string-empty-p (or (plist-get pod :author) ""))
                                         "播客主播"
                                       (plist-get pod :author))
                                     (egaf-xyz-api-format-count
                                      (plist-get pod :subscription-count))
                                     (or (plist-get pod :episode-count) (length eps)))
                             :size 12.0 :color (egaf-style-get st :text-secondary)
                             :wrap t)
                  (egaf-hstack :gap 8.0 :align 'center :padding '(4 0 0 0) :wrap t
                    (egaf-ui-button (if sub-p "已订阅" "+ 订阅")
                                 :id 'xyz-sub-btn
                                 :variant (if sub-p 'secondary 'cta)
                                 :size 'sm :radius 999.0
                                 :icon (if sub-p 'check 'plus)
                                 :on-click (lambda (_e)
                                             (egaf-xyz-api-toggle-subscribe cl app pod)))
                    (when sub-p
                      (let ((star-p (plist-get pod :starred)))
                        (egaf-ui-button (if star-p "已星标" "设为星标")
                                     :id 'xyz-pod-star-btn
                                     :variant (if star-p 'accent-soft 'ghost)
                                     :size 'xs :radius 999.0
                                     :icon (if star-p 'star-filled 'star)
                                     :on-click (lambda (_e)
                                                 (egaf-xyz-api-toggle-star cl app pod)))))
                    (egaf-ui-button (if (equal order "asc") "最早发布 ↑" "最新发布 ↓")
                                 :id 'xyz-pod-order-btn
                                 :variant 'ghost :size 'xs :radius 999.0
                                 :on-click (lambda (_e)
                                             (egaf-xyz-api-open-podcast
                                              cl app pod
                                              (if (equal order "asc") "desc" "asc")))))))
              (unless (string-empty-p (or (plist-get pod :description) ""))
                (egaf-text (plist-get pod :description)
                           :width 'fill :size 12.5 :line-height 1.5
                           :color (egaf-style-get st :text-secondary)
                           :wrap t :max-lines 4)))

            (egaf-xyz-ui--episode-sheet
             app st eps
             :id 'xyz-pod-ep-sheet :prefix "podep" :hide-podcast t :cw cw
             :empty-title "正在加载单集…" :empty-sub "请稍候")

            (when more
              (egaf-hstack :width 'fill :justify 'center
                (egaf-ui-button (if (egaf-get app :detail-loading) "加载中…" "加载更多单集")
                             :id 'xyz-pod-more-btn :variant 'secondary :size 'sm
                             :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-xyz-api-load-more-podcast-episodes cl app)))))

            (when rel
              (egaf-vstack :width 'fill :gap 12.0
                (egaf-xyz-ui--sky-section-title st "相关播客推荐")
                (egaf-grid :width 'fill :cols (egaf-xyz-ui--cols-for cw 3 250.0) :gap 12.0
                  (cl-loop for rp in (cl-subseq rel 0 (min 3 (length rel)))
                           for idx from 0
                           collect (egaf-xyz-ui--podcast-planet-card
                                    app st rp (+ 20 idx))))))))))))

(defun egaf-xyz-ui--render-search (app st cw)
  "Render Search Results page (`单集' & `播客' tabs)."
  (let* ((kw (or (egaf-get app :search-query) ""))
         (tab (egaf-get app :search-tab 'episodes))
         (eps (egaf-get app :search-episodes))
         (pods (egaf-get app :search-podcasts))
         (loading (egaf-get app :search-loading))
         (pad-x (if (< cw 600.0) 14.0 26.0)))
    (egaf-scroll :key 'xyz-search-scroll :scroll-id 'xyz-search-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 16.0
        (egaf-xyz-ui--sky-section-title
         st (format "搜索：%s" kw)
         (egaf-ui-segmented
          (list (list 'episodes (format "单集 (%d)" (length eps)))
                (list 'podcasts (format "播客 (%d)" (length pods))))
          :id 'xyz-search-tabs :bind :search-tab :item-width 104.0))
        (cond
         (loading
          (egaf-ui-skeleton :height 72.0 :lines 5 :gap 12.0 :animate t))
         ((eq tab 'podcasts)
          (if (null pods)
              (egaf-ui-empty-state "未找到匹配的播客节目" :icon 'search)
            (egaf-grid :width 'fill :cols (egaf-xyz-ui--cols-for cw 3 250.0) :gap 14.0
              (cl-loop for p in pods
                       for idx from 0
                       collect (egaf-xyz-ui--podcast-planet-card app st p (+ 40 idx))))))
         (t
          (egaf-xyz-ui--episode-sheet
           app st eps :id 'xyz-search-sheet :prefix "srch" :cw cw
           :empty-title "未找到匹配的单集"
           :empty-sub "也可直接粘贴 xiaoyuzhoufm.com 单集或播客链接")))))))

;;;; Floating Mini-Player Capsule (Circular Progress Ring) + Bottom 3-Tab Bar

(defun egaf-xyz-ui--ring-play-button (st playing-p frac on-click)
  "Render 36x36 circular Play/Pause button via `egaf-ui-progress-ring'."
  (egaf-ui-progress-ring
   (max 0.03 (min 1.0 (float (or frac 0.0))))
   :id 'xyz-play-btn
   :size 36.0
   :thickness 2.5
   :icon (if playing-p 'pause 'play)
   :color (egaf-xyz-ui--sky st)
   :track-color (egaf-style-get st :track)
   :inner-color (egaf-style-get st :text)
   :hover-bg (egaf-style-get st :surface-hover)
   :tooltip "播放 / 暂停 (SPC)"
   :on-click on-click
   :style st))

(egaf-defcomponent egaf-xyz-ui--mini-player-time (&key ep pod-title narrow-time)
  "Component-isolated mini-player elapsed/total subtitle (`:dom-ignore t')."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec) 1.0))))
         (loading (when (null ep) (egaf-get app :loading))))
    (egaf-text (cond
                ((null ep)
                 (if loading
                     "正在同步小宇宙数据…"
                   "点击任意单集即可起播"))
                (narrow-time
                 (format "%s/%s"
                         (egaf-xyz-api-format-sec pos)
                         (egaf-xyz-api-format-sec
                          (max 1.0 (or (plist-get ep :duration) dur)))))
                (t
                 (format "%s/%s  ·  %s"
                         (egaf-xyz-api-format-sec pos)
                         (egaf-xyz-api-format-sec
                          (max 1.0 (or (plist-get ep :duration) dur)))
                         pod-title)))
               :dom-ignore (not (null ep))
               :size 11.5 :font (egaf-xyz-ui--num-font st)
               :color (egaf-style-get st :text-muted) :ellipsis t)))

(egaf-defcomponent egaf-xyz-ui--mini-player-ring ()
  "Component-isolated circular progress ring Play/Pause button."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (cl (egaf-xyz-ui--client app))
         (playing (eq (egaf-get app :play-state) 'playing))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec) 1.0))))
         (frac (min 1.0 (max 0.0 (/ pos dur)))))
    (egaf-xyz-ui--ring-play-button
     st playing frac
     (lambda (_e) (egaf-xyz-api-toggle-play cl app)))))

(defun egaf-xyz-ui--mini-player-bar (app st vw)
  "Render floating Xiaoyuzhou Mini-Player Capsule with progress ring."
  (let* ((cl (egaf-xyz-ui--client app))
         (ep (egaf-get app :current-episode))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "小宇宙 FM"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (narrow-p (< vw 500.0)))
    (egaf-box :width 'fill :flex-shrink 0.0
              :padding (if narrow-p '(2 10 6 10) '(4 20 8 20))
              :bg (egaf-style-get st :bg)
      (egaf-hstack
       :id 'xyz-player-bar :width 'fill :height 56.0
       :padding (if narrow-p '(0 10) '(0 14))
       :gap (if narrow-p 8.0 12.0) :radius 14.0
       :align 'center :justify 'between
       :bg (egaf-xyz-ui--sheet-bg st)
       :border (egaf-style-get st :border) :border-width 1.0
       :shadow '(:blur 18.0 :dy 3.0 :color "#0F172A14")
       ;; Left clickable cover + title + `10:23/1:23:23' (`product-discover.png'!)
       (egaf-hstack
        :id 'xyz-open-player-btn :flex 1.0 :gap 11.0 :align 'center
        :overflow 'hidden :cursor 'hand
        :tooltip "点击展开单集全屏高能波形播放页 (e)"
        :on-click (lambda (_e)
                    (egaf-xyz-ui--open-episode-player app ep nil 'shownotes))
        (egaf-xyz-ui--cover-box st (and ep (plist-get ep :cover))
                                :size 40.0 :radius 8.0
                                :title pod-title :color pod-color)
        (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
          (egaf-text (or (and ep (plist-get ep :title)) "选择一集播客开始收听")
                     :size 13.5 :weight 'bold
                     :color (egaf-style-get st :text) :ellipsis t)
          (egaf-xyz-ui--mini-player-time
           :key 'xyz-mini-time
           :ep ep :pod-title pod-title :narrow-time (< vw 660.0))))

       ;; Right Controls: optional desktop transport + Circular Sky-Ring Play + Pale-Sky Queue
       (egaf-hstack :gap (if narrow-p 8.0 8.0) :align 'center :flex-shrink 0.0
         (unless (< vw 600.0)
           (egaf-ui-button "-15s" :id 'xyz-seek-back-btn :variant 'ghost :size 'xs
                        :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-api-seek-relative cl app -15.0))))
         (unless (< vw 600.0)
           (egaf-ui-button "+30s" :id 'xyz-seek-fwd-btn :variant 'ghost :size 'xs
                        :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-api-seek-relative cl app 30.0))))
         (unless (< vw 700.0)
           (egaf-ui-button (format "%.2gx" spd)
                        :id 'xyz-speed-btn :variant 'ghost :size 'xs
                        :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-api-cycle-speed cl app))))
         (unless (< vw 820.0)
           (egaf-ui-button "简介" :id 'xyz-notes-btn :variant 'ghost :size 'xs
                        :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-ui--open-episode-player
                                     app ep nil 'shownotes))))
         (unless (< vw 880.0)
           (egaf-ui-button "评论" :id 'xyz-comments-btn :variant 'ghost :size 'xs
                        :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-xyz-ui--open-episode-player
                                     app ep nil 'comments))))
         ;; Signature Circular Sky-Ring Play/Pause Button (`product-discover.png')
         (egaf-xyz-ui--mini-player-ring :key 'xyz-mini-ring)
         ;; Calm Circular Playlist Button
         (egaf-box
          :id 'xyz-queue-btn :width 36.0 :height 36.0 :radius 999.0
          :align 'center :justify 'center :cursor 'hand :focusable t
          :bg (egaf-style-get st :surface-2)
          :border (egaf-style-get st :border-subtle) :border-width 1.0
          :hover-style (list :bg (egaf-style-get st :surface-hover))
          :tooltip "打开待播列表 (u)"
          :on-click (lambda (_e) (egaf-update app :queue-open #'not))
          (egaf-icon 'list :size 15.0 :color (egaf-style-get st :text-secondary))))))))

(defun egaf-xyz-ui--bottom-tab-bar (app st)
  "Render Xiaoyuzhou's docked bottom 3-tab bar (`发现' · `订阅' · `个人')."
  (let* ((nav (egaf-get app :nav 'discover))
         (active-tab (if (memq nav '(discover subscriptions profile))
                         nav
                       'discover))
         (subs (egaf-get app :subscriptions))
         (has-unread (cl-some (lambda (p) (plist-get p :has-unread)) subs))
         (sky (egaf-xyz-ui--sky st))
         (muted (egaf-style-get st :text-muted)))
    (egaf-set-bottom-inset app 116.0)
    (egaf-grid
     :id 'xyz-bottom-nav :cols '((:fr 1) (:fr 1) (:fr 1))
     :width 'fill :height 52.0 :flex-shrink 0.0
     :bg (egaf-style-get st :surface-chrome)
     :border-top (list 1.0 (egaf-style-get st :border-chrome))
     ;; Tab 1: 发现 (Official tilted-ring Xiaoyuzhou Planet icon!)
     (let ((act (eq active-tab 'discover)))
       (egaf-vstack :id 'xyz-tab-discover :height 52.0 :gap 2.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e) (egaf-xyz-ui--select-nav app 'discover))
         (egaf-xyz-ui--planet-mark st 22.0 (if act sky muted))
         (egaf-text "发现" :size 11.0 :weight (if act 'bold 'medium)
                    :color (if act sky muted) :ellipsis nil)))
     ;; Tab 2: 订阅
     (let ((act (eq active-tab 'subscriptions)))
       (egaf-vstack :id 'xyz-tab-subscriptions :height 52.0 :gap 3.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e)
                                (egaf-xyz-ui--select-nav app 'subscriptions))
         (egaf-zstack :width 22.0 :height 18.0 :align 'center :justify 'center
           (egaf-icon 'layers :size 17.0 :color (if act sky muted))
           (when has-unread
             (egaf-box :position 'absolute :right -2.0 :top -1.0
                       :width 6.5 :height 6.5 :radius 999.0 :bg sky)))
         (egaf-text "订阅" :size 11.0 :weight (if act 'bold 'medium)
                    :color (if act sky muted) :ellipsis nil)))
     ;; Tab 3: 个人
     (let ((act (eq active-tab 'profile)))
       (egaf-vstack :id 'xyz-tab-profile :height 52.0 :gap 3.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e) (egaf-xyz-ui--select-nav app 'profile))
         (egaf-icon 'user :size 17.0 :color (if act sky muted))
         (egaf-text "个人" :size 11.0 :weight (if act 'bold 'medium)
                    :color (if act sky muted) :ellipsis nil))))))

;;;; Deep Cover-Atmosphere Full-Screen Episode Player (`hero-phone-left.png')

(defun egaf-xyz-ui--clap-waveform (app st pos dur bins claps bar-accent &optional light-surface)
  "Render slender 40-bar 52px clap waveform with glowing peak dots."
  (let* ((cl (egaf-xyz-ui--client app))
         (safe-dur (max 1.0 (float (or dur 1.0))))
         (frac (min 1.0 (max 0.0 (/ (float (or pos 0.0)) safe-dur))))
         (eff-bins (if (and (listp bins) (>= (length bins) 8))
                       bins
                     (make-list 40 1)))
         (n (length eff-bins))
         (max-v (float (max 1 (apply #'max eff-bins))))
         (sorted (sort (copy-sequence eff-bins) #'<))
         (median (float (max 1 (nth (/ n 2) sorted))))
         (time-col (if light-surface "#334155" "#FFFFFFEC"))
         (rem-col (if light-surface "#64748B" "#FFFFFFA8"))
         (box-bg (if light-surface "#0F172A0D" "#FFFFFF14"))
         (played-fill (if light-surface
                          (egaf-color-alpha bar-accent 0.12)
                        "#FFFFFF12"))
         (unplayed-col (if light-surface "#94A3B855" "#FFFFFF2E"))
         (line-col (if light-surface bar-accent "#FFFFFFE8"))
         (seek-ev
          (lambda (ev commit-p)
            (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.5)))))
                   (target (* f safe-dur)))
              (if commit-p
                  (egaf-xyz-api-seek cl app target)
                (egaf-set app :pos-sec target))))))
    (egaf-vstack :width 'fill :gap 7.0
      ;; Elapsed `04:35' left & Negative Remaining `-21:80' right
      (egaf-hstack :width 'fill :justify 'between :align 'center :dom-ignore t
        (egaf-text (egaf-xyz-api-format-sec pos)
                   :size 14.0 :weight 'bold :font (egaf-xyz-ui--num-font st)
                   :color time-col :ellipsis nil)
        (egaf-text (egaf-xyz-api-format-remaining pos safe-dur)
                   :size 14.0 :weight 'bold :font (egaf-xyz-ui--num-font st)
                   :color rem-col :ellipsis nil))

      ;; 52px Rounded Glass High-Energy Histogram Scrubber (`product-moments.png')
      (egaf-zstack
       :id 'xyz-waveform-box :width 'fill :height 52.0 :radius 10.0 :clip t
       :cursor 'hand :focusable t
       :bg box-bg
       :on-click (lambda (ev) (funcall seek-ev ev t))
       :on-drag (lambda (ev)
                  (funcall seek-ev ev (eq (plist-get ev :phase) 'end)))
       (when (> frac 0.004)
         (egaf-box :width (list :ratio frac) :height 52.0
                   :bg played-fill :pointer-events 'none))
       ;; 40 Slender Bottom-Aligned Bars (`:max-width 5.5' prevents wide stretching!)
       (egaf-hstack :width 'fill :height 52.0 :padding '(8 10 6 10) :gap 2.5
                    :align 'end :justify 'between :pointer-events 'none
         (cl-loop for v in eff-bins
                  for i from 0
                  for bar-f = (/ (+ (float i) 0.5) (float n))
                  for norm = (sqrt (/ (float (max 0 v)) max-v))
                  for bh = (+ 7.0 (* 30.0 norm))
                  for played-p = (<= bar-f frac)
                  for peak-p = (and (> max-v 2.0)
                                    (>= (float v) (max 3.0 (* 1.65 median))))
                  collect
                  (egaf-zstack :key (format "wfb-%d" i)
                               :flex 1.0 :max-width 5.2 :height bh
                               :align 'center :justify 'end
                    (egaf-box :width 'fill :height bh :radius 99.0
                              :bg (if played-p bar-accent unplayed-col))
                    ;; Glowing High-Energy Peak Dot at Base (`product-moments.png'!)
                    (when peak-p
                      (egaf-box :width 4.5 :height 4.5 :radius 999.0
                                :bg (if played-p "#FFFFFF" bar-accent))))))
       ;; Full-Height Playhead Line + Base Dot
       (egaf-box :position 'absolute
                 :left (list :calc '- (list :ratio frac) 1.0)
                 :top 0.0 :width 2.0 :height 52.0
                 :bg line-col :pointer-events 'none)
       (egaf-box :position 'absolute
                 :left (list :calc '- (list :ratio frac) 3.2)
                 :top 41.0 :width 6.4 :height 6.4 :radius 999.0
                 :bg "#FFFFFF"
                 :border bar-accent :border-width 1.8
                 :pointer-events 'none))

      ;; High-Energy Moment Jump Pills
      (when claps
        (egaf-hstack :width 'fill :gap 6.0 :wrap t :align 'center
          (cl-loop for c in (cl-subseq claps 0 (min 5 (length claps)))
                   for idx from 0
                   for sec = (plist-get c :sec)
                   collect
                   (let ((target-sec sec))
                     (egaf-box
                      :key (format "cldot-%d" idx)
                      :id (intern (format "xyz-clap-dot-%d" idx))
                      :padding '(3 9) :radius 999.0 :cursor 'hand
                      :bg (if light-surface
                              (egaf-color-alpha bar-accent 0.14)
                            "#FFFFFF18")
                      :on-click (lambda (_e)
                                  (egaf-xyz-api-seek cl app target-sec))
                      (egaf-text (concat "★ " (egaf-xyz-api-format-sec sec))
                                 :size 11.0 :weight 'bold :font (egaf-xyz-ui--num-font st)
                                 :color (if light-surface bar-accent "#FFFFFFD8")
                                 :ellipsis nil)))))))))

(egaf-defcomponent egaf-xyz-ui--live-waveform (&key ep bins claps bar-accent light-surface)
  "Component-isolated 52px clap waveform subscribing locally to `:pos-sec'."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec)
                                  (and ep (plist-get ep :duration)) 1.0)))))
    (egaf-xyz-ui--clap-waveform app st pos dur bins claps bar-accent light-surface)))

(defun egaf-xyz-ui--player-console-pane (app st ep &optional full-height)
  "Render deep cover-atmosphere Xiaoyuzhou Player (`hero-phone-left.png')."
  (let* ((cl (egaf-xyz-ui--client app))
         (playing (eq (egaf-get app :play-state) 'playing))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (sleep (egaf-get app :sleep-mode))
         (bins (egaf-get app :clap-bins))
         (claps (egaf-get app :claps))
         (q-len (length (egaf-get app :queue)))
         (cm-cnt (or (and ep (plist-get ep :comment-count))
                     (egaf-get app :comments-total) 0))
         (fav-p (and ep (plist-get ep :favorited)))
         (pid (and ep (plist-get ep :pid)))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "小宇宙播客"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (atmo-bg (egaf-xyz-ui--player-atmosphere st pod-color))
         (acc-col (egaf-xyz-ui--player-accent st pod-color)))
    (egaf-vstack
     :id 'xyz-player-console
     :width (if full-height 432.0 'fill)
     :height (when full-height 'fill)
     :flex-shrink (when full-height 0.0)
     :padding (if full-height '(20 26 24 26) '(16 24 20 24))
     :gap 16.0 :justify 'between
     :radius (if full-height 0.0 20.0)
     :bg atmo-bg
     ;; 1. Top Bar: `⌄' Collapse + `• 正在收听' Pill + Star/Download/Org Icons
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-hstack :gap 10.0 :align 'center
         (egaf-box :id 'xyz-player-close-btn :width 32.0 :height 32.0
                   :radius 999.0 :align 'center :justify 'center
                   :cursor 'hand :focusable t :bg "#FFFFFF14"
                   :tooltip "收起单集播放页 (ESC / e)"
                   :on-click (lambda (_e) (egaf-set app :player-open nil))
           (egaf-icon 'chevron-down :size 16.0 :color "#FFFFFF"))
         (egaf-hstack :padding '(4 10) :gap 6.0 :radius 999.0
                      :align 'center :bg "#FFFFFF14"
           (egaf-box :width 6.0 :height 6.0 :radius 999.0 :bg acc-col)
           (egaf-text (if sleep
                          (format "定时关闭 · %s"
                                  (if (eq sleep 'after-episode)
                                      "本集播完"
                                    (format "%dm" sleep)))
                        "小宇宙正在播放")
                      :size 11.0 :color "#FFFFFFCC" :ellipsis nil)))
       (egaf-hstack :gap 8.0 :align 'center
         (egaf-box :id 'xyz-fav-btn :width 32.0 :height 32.0 :radius 999.0
                   :align 'center :justify 'center :cursor 'hand :bg "#FFFFFF14"
                   :tooltip "收藏单集 (f)"
                   :on-click (lambda (_e)
                               (when ep (egaf-xyz-api-toggle-favorite cl app ep)))
           (egaf-icon (if fav-p 'star-filled 'star)
                      :size 15.0 :color (if fav-p "#FBBF24" "#FFFFFF")))
         (egaf-box :id 'xyz-dl-btn :width 32.0 :height 32.0 :radius 999.0
                   :align 'center :justify 'center :cursor 'hand :bg "#FFFFFF14"
                   :tooltip "离线缓存到本地"
                   :on-click (lambda (_e)
                               (when ep (egaf-xyz-api-download-episode cl app ep)))
           (egaf-icon 'download :size 14.5 :color "#FFFFFF"))
         (egaf-box :id 'xyz-sleep-btn :width 32.0 :height 32.0 :radius 999.0
                   :align 'center :justify 'center :cursor 'hand :bg "#FFFFFF14"
                   :tooltip "睡眠定时关闭"
                   :on-click (lambda (ev)
                               (egaf-ui-popup-menu
                                app ev
                                (list
                                 (list "本集播完自动暂停"
                                       (lambda ()
                                         (egaf-xyz-api-set-sleep cl app 'after-episode))
                                       :icon 'clock)
                                 (list "15 分钟后暂停"
                                       (lambda () (egaf-xyz-api-set-sleep cl app 15)))
                                 (list "30 分钟后暂停"
                                       (lambda () (egaf-xyz-api-set-sleep cl app 30)))
                                 (list "60 分钟后暂停"
                                       (lambda () (egaf-xyz-api-set-sleep cl app 60)))
                                 'separator
                                 (list "关闭睡眠定时"
                                       (lambda () (egaf-xyz-api-set-sleep cl app nil))
                                       :icon 'close))))
           (egaf-icon 'clock :size 14.5 :color (if sleep acc-col "#FFFFFF")))))

     ;; 2. Centered Large Cover Artwork + Centered White Title + Accent Podcast Link
     (egaf-vstack :width 'fill :gap 12.0 :align 'center
       (egaf-xyz-ui--cover-box
        st (and ep (plist-get ep :cover))
        :size 168.0 :radius 14.0
        :title pod-title :color pod-color
        :shadow '(:blur 28.0 :dy 10.0 :color "#00000055"))
       (egaf-text (or (and ep (plist-get ep :title)) "未选择单集")
                  :width 'fill :size 16.5 :weight 'bold :line-height 1.36
                  :align 'center :color "#FFFFFF" :wrap t :max-lines 2)
       (egaf-box :id 'xyz-player-pod-btn :cursor 'hand
                 :on-click (lambda (_e)
                             (when (and (stringp pid) (not (string-empty-p pid)))
                               (egaf-xyz-ui--open-podcast
                                app (list :pid pid :title pod-title
                                          :cover (plist-get ep :cover)
                                          :color pod-color))))
         (egaf-text pod-title :size 13.5 :weight 'medium
                    :align 'center :color acc-col :ellipsis t)))

     ;; 3. Exact 52px Wide Clap Waveform Scrubber
     (egaf-xyz-ui--live-waveform
      :key 'xyz-live-waveform
      :ep ep :bins bins :claps claps :bar-accent acc-col :light-surface nil)

     ;; 4. Transport Row (`1.25x' · `-15s' · Large White Play · `+30s' · `高能')
     (egaf-hstack :width 'fill :justify 'between :align 'center :padding '(0 6)
       (egaf-box :id 'xyz-player-speed-btn :padding '(6 11) :radius 999.0
                 :cursor 'hand :focusable t :bg "#FFFFFF16"
                 :tooltip "循环切换倍速 (v)"
                 :on-click (lambda (_e) (egaf-xyz-api-cycle-speed cl app))
         (egaf-text (format "%.2gx" spd) :size 12.5 :weight 'bold
                    :font (egaf-xyz-ui--num-font st)
                    :color "#FFFFFFE0" :ellipsis nil))
       (egaf-box :id 'xyz-player-back-btn :padding '(6 10) :radius 999.0
                 :cursor 'hand :focusable t
                 :on-click (lambda (_e) (egaf-xyz-api-seek-relative cl app -15.0))
         (egaf-text "-15" :size 15.0 :weight 'bold
                    :font (egaf-xyz-ui--num-font st)
                    :color "#FFFFFFE6" :ellipsis nil))
       (egaf-box :id 'xyz-player-play-btn :width 56.0 :height 56.0 :radius 999.0
                 :align 'center :justify 'center :cursor 'hand :focusable t
                 :bg "#FFFFFF"
                 :shadow '(:blur 16.0 :dy 4.0 :color "#00000044")
                 :on-click (lambda (_e) (egaf-xyz-api-toggle-play cl app))
         (egaf-icon (if playing 'pause 'play) :size 22.0 :color "#13141A"))
       (egaf-box :id 'xyz-player-fwd-btn :padding '(6 10) :radius 999.0
                 :cursor 'hand :focusable t
                 :on-click (lambda (_e) (egaf-xyz-api-seek-relative cl app 30.0))
         (egaf-text "+30" :size 15.0 :weight 'bold
                    :font (egaf-xyz-ui--num-font st)
                    :color "#FFFFFFE6" :ellipsis nil))
       (egaf-box :id 'xyz-clap-btn :width 38.0 :height 38.0 :radius 999.0
                 :align 'center :justify 'center :cursor 'hand :focusable t
                 :bg "#FFFFFF18"
                 :tooltip "标记当前秒为高能精彩时刻 (m)"
                 :on-click (lambda (_e) (egaf-xyz-api-create-clap cl app))
         (egaf-icon 'flame :size 16.5 :color acc-col)))

     ;; 5. Bottom Xiaoyuzhou Footer (`ⓘ 简介' · `☰ 待播列表' · `💬 99+')
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-box :padding '(6 10) :radius 999.0 :cursor 'hand
                 :on-click (lambda (_e) (egaf-set app :player-tab 'shownotes))
         (egaf-icon 'info :size 16.5 :color "#FFFFFFB8"))
       (egaf-hstack :id 'xyz-player-queue-btn :padding '(6 16) :gap 6.0
                    :radius 999.0 :align 'center :cursor 'hand :bg "#FFFFFF16"
                    :on-click (lambda (_e) (egaf-update app :queue-open #'not))
         (egaf-icon 'list :size 13.5 :color "#FFFFFFCC")
         (egaf-text (format "待播列表 (%d)" q-len)
                    :size 12.0 :weight 'medium :color "#FFFFFFCC" :ellipsis nil))
       (egaf-hstack :padding '(6 10) :gap 5.0 :radius 999.0 :align 'center
                    :cursor 'hand
                    :on-click (lambda (_e)
                                (when ep
                                  (egaf-xyz-api-load-comments cl app ep nil t))
                                (egaf-set app :player-tab 'comments))
         (egaf-icon 'comment :size 15.0 :color "#FFFFFFB8")
         (egaf-text (egaf-xyz-api-format-count cm-cnt)
                    :size 11.5 :font (egaf-xyz-ui--num-font st)
                    :color "#FFFFFFB8" :ellipsis nil))))))

(defun egaf-xyz-ui--player-shownotes-body (app st ep pos)
  "Render Shownotes and clickable `[MM:SS]' chapter outline in Player."
  (let* ((cl (egaf-xyz-ui--client app))
         (clean (egaf-xyz-api-clean-shownotes (and ep (plist-get ep :shownotes))))
         (chapters (egaf-xyz-api-extract-timestamps
                    clean (and ep (plist-get ep :duration))))
         (active-ch
          (let ((hit -1) (i 0))
            (dolist (ch chapters)
              (when (<= (plist-get ch :sec) (+ pos 1.0))
                (setq hit i))
              (setq i (1+ i)))
            hit)))
    (egaf-vstack :width 'fill :gap 16.0
      (when chapters
        (egaf-vstack :width 'fill :padding '(12 14) :gap 6.0 :radius 14.0
                     :bg (egaf-style-get st :bg-subtle)
          (egaf-text "内容索引 · 点击时间点直达" :size 12.0 :weight 'bold
                     :color (egaf-style-get st :text-muted))
          (cl-loop for ch in chapters
                   for idx from 0
                   for is-act = (= idx active-ch)
                   collect
                   (let ((target-sec (plist-get ch :sec)))
                     (egaf-hstack
                      :key (format "pch-%d" idx)
                      :id (intern (format "xyz-chapter-%d" idx))
                      :width 'fill :padding '(6 8) :gap 10.0 :radius 8.0
                      :align 'center :cursor 'hand
                      :bg (when is-act (egaf-xyz-ui--sky-wash st 0.16))
                      :hover-style (unless is-act
                                     (list :bg (egaf-style-get st :surface-hover)))
                      :on-click (lambda (_e)
                                  (egaf-xyz-api-seek cl app target-sec))
                      (egaf-text (plist-get ch :time)
                                 :size 12.5 :weight 'bold :font (egaf-xyz-ui--num-font st)
                                 :underline t
                                 :color (egaf-xyz-ui--sky st) :ellipsis nil)
                      (egaf-text (plist-get ch :label)
                                 :flex 1.0 :size 13.0
                                 :weight (if is-act 'bold 'normal)
                                 :color (if is-act
                                            (egaf-xyz-ui--sky st)
                                          (egaf-style-get st :text))
                                 :ellipsis t))))))
      (egaf-text (if (string-empty-p clean) "本集暂无文字 Shownotes。" clean)
                 :width 'fill :size 13.5 :line-height 1.65
                 :color (egaf-style-get st :text) :wrap t))))

(defun egaf-xyz-ui--player-transcript-body (app st ep pos)
  "Render clickable timestamped transcript segments inside Episode Player."
  (let* ((cl (egaf-xyz-ui--client app))
         (tlines (egaf-get app :transcript-lines))
         (tstatus (egaf-get app :transcript-status))
         (active-idx (if tlines
                         (egaf-xyz-api-active-transcript-index tlines pos)
                       -1)))
    (cond
     ((eq tstatus 'loading)
      (egaf-ui-skeleton :height 42.0 :lines 5 :gap 10.0 :animate t))
     ((eq tstatus 'transcribing)
      (egaf-ui-empty-state "正在后台语音转写…"
                        :subtitle "完成后自动加载可点击时间轴逐字稿"
                        :icon 'sparkles))
     ((null tlines)
      (egaf-ui-empty-state
       "该单集暂无官方 AI 文稿"
       :subtitle "可启动本地或远端 Whisper 生成时间轴文稿"
       :icon 'code
       :action (egaf-ui-button "启动语音转写"
                            :id 'xyz-transcribe-btn :variant 'cta :size 'sm
                            :radius 999.0 :icon 'sparkles
                            :on-click (lambda (_e)
                                        (egaf-xyz-api-transcribe-episode cl app ep)))))
     (t
      (egaf-vstack :width 'fill :gap 8.0
        (cl-loop for seg in tlines
                 for idx from 0
                 for sec = (car seg)
                 for txt = (cdr seg)
                 for is-act = (= idx active-idx)
                 collect
                 (let ((target-sec sec))
                   (egaf-vstack
                    :key (format "ptx-%d" idx)
                    :id (intern (format "xyz-tx-seg-%d" idx))
                    :width 'fill :padding '(10 12) :gap 4.0 :radius 12.0
                    :cursor 'hand
                    :bg (if is-act
                            (egaf-xyz-ui--sky-wash st 0.16)
                          (egaf-style-get st :bg-subtle))
                    :on-click (lambda (_e)
                                (egaf-xyz-api-seek cl app target-sec))
                    (egaf-text (egaf-xyz-api-format-sec sec)
                               :size 11.5 :weight 'bold :font (egaf-xyz-ui--num-font st)
                               :color (egaf-xyz-ui--sky st) :ellipsis nil)
                    (egaf-text txt :width 'fill :size 13.5 :line-height 1.55
                               :weight (if is-act 'bold 'normal)
                               :color (egaf-style-get st :text) :wrap t)))))))))

(egaf-defcomponent egaf-xyz-ui--shownotes-pane (&key ep)
  "Component-isolated Shownotes & active chapter outline."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (pos (float (or (egaf-get app :pos-sec) 0.0))))
    (egaf-xyz-ui--player-shownotes-body app st ep pos)))

(egaf-defcomponent egaf-xyz-ui--transcript-pane (&key ep)
  "Component-isolated timestamped transcript body."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (pos (float (or (egaf-get app :pos-sec) 0.0))))
    (egaf-xyz-ui--player-transcript-body app st ep pos)))

(egaf-defcomponent egaf-xyz-ui--comment-ts-chip ()
  "Component-isolated comment composer current-timestamp button (`:dom-ignore t')."
  (let* ((app (egaf-use-app))
         (pos (float (or (egaf-get app :pos-sec) 0.0))))
    (egaf-box :dom-ignore t
      (egaf-ui-button (egaf-xyz-api-format-sec pos)
                   :id 'xyz-cm-ts-btn :variant 'secondary :size 'xs
                   :tooltip "插入当前播放时间点"
                   :on-click (lambda (_e)
                               (egaf-xyz-api-insert-comment-timestamp app))))))

(defun egaf-xyz-ui--player-comments-body (app st ep)
  "Render Xiaoyuzhou Comments sheet matching `product-discussions.png'."
  (let* ((cl (egaf-xyz-ui--client app))
         (cms (egaf-get app :comments-list))
         (total (or (egaf-get app :comments-total) (length cms)))
         (order (or (egaf-get app :comments-order) "HOT"))
         (reply (egaf-get app :comment-reply-target))
         (loading (egaf-get app :comments-loading)))
    (egaf-vstack :width 'fill :gap 14.0
      ;; Top Sort Bar (`最热 | 最新' matching `product-discussions.png')
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-hstack :gap 14.0 :align 'center
          (egaf-box :id 'xyz-comments-order-btn :cursor 'hand
                    :on-click (lambda (_e)
                                (when ep
                                  (egaf-xyz-api-load-comments
                                   cl app ep
                                   (if (equal order "TIME") "HOT" "TIME")
                                   t)))
            (egaf-text (if (equal order "TIME") "最热   |   最新 ●" "最热 ●   |   最新")
                       :size 13.0 :weight 'bold
                       :color (egaf-xyz-ui--sky st) :ellipsis nil)))
        (egaf-text (format "共 %d 条评论" total)
                   :size 12.0 :color (egaf-style-get st :text-muted)))

      ;; Rounded Comment Composer with `[12:34]' Timestamp Chip (`product-discussions.png')
      (egaf-vstack :width 'fill :gap 6.0
        (when reply
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text (format "回复 @%s" (plist-get reply :author))
                       :size 11.5 :color (egaf-xyz-ui--sky st))
            (egaf-ui-button "取消" :variant 'ghost :size 'xs
                         :on-click (lambda (_e)
                                     (egaf-set app :comment-reply-target nil)))))
        (egaf-hstack :width 'fill :gap 8.0 :align 'center
          (egaf-ui-input :id 'xyz-comment-ed :bind :comment-draft :flex 1.0
                      :placeholder "添加评论，保持友善…"
                      :on-submit (lambda (_v) (egaf-xyz-api-submit-comment cl app)))
          (egaf-xyz-ui--comment-ts-chip :key 'xyz-cm-ts-chip)
          (egaf-ui-button "发送" :id 'xyz-comment-send-btn :variant 'cta :size 'sm
                       :radius 999.0
                       :on-click (lambda (_e)
                                   (egaf-xyz-api-submit-comment cl app)))))

      ;; Comments Feed with Circular Avatars, `100h+' Badges & Nested Reply Cards
      (cond
       (loading
        (egaf-ui-skeleton :height 56.0 :lines 4 :gap 12.0 :animate t))
       ((null cms)
        (egaf-ui-empty-state "暂无评论" :subtitle "留下第一条带时间点的评论吧"
                          :icon 'comment))
       (t
        (egaf-vstack :width 'fill :gap 16.0
          (cl-loop for c in cms
                   for idx from 0
                   collect
                   (let ((target-c c))
                     (egaf-hstack
                      :key (format "pcm-%s" (plist-get c :id))
                      :width 'fill :gap 11.0 :align 'start
                      (egaf-xyz-ui--cover-box st (plist-get c :avatar)
                                              :size 34.0 :radius 999.0
                                              :title (plist-get c :author)
                                              :color "#25B4E5")
                      (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
                        (egaf-hstack :width 'fill :justify 'between :align 'center
                          (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
                            (egaf-text (plist-get c :author) :size 13.0 :weight 'medium
                                       :color (egaf-style-get st :text-secondary)
                                       :ellipsis t)
                            (when (plist-get c :pinned)
                              (egaf-ui-badge "置顶" :size 'xs :variant 'info))
                            (when-let* ((b (car (plist-get c :badges))))
                              (egaf-ui-badge b :size 'xs :variant 'neutral)))
                          (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
                            (egaf-ui-button (format "赞 %d" (or (plist-get c :like-count) 0))
                                         :id (intern (format "xyz-cm-like-%d" idx))
                                         :variant (if (plist-get c :liked)
                                                      'accent-soft
                                                    'ghost)
                                         :size 'xs :radius 999.0
                                         :on-click (lambda (_e)
                                                     (egaf-xyz-api-toggle-comment-like
                                                      cl app target-c)))
                            (egaf-ui-button "回复" :variant 'ghost :size 'xs
                                         :radius 999.0
                                         :on-click (lambda (_e)
                                                     (egaf-set app :comment-reply-target
                                                               target-c)
                                                     (egaf-focus app 'xyz-comment-ed)))))
                        (egaf-text (format "%s%s"
                                           (or (plist-get c :created-at) "")
                                           (if (string-empty-p (or (plist-get c :ip-loc) ""))
                                               ""
                                             (concat " · " (plist-get c :ip-loc))))
                                   :size 11.0 :color (egaf-style-get st :text-muted))
                        (egaf-text (plist-get c :text)
                                   :width 'fill :size 13.5 :line-height 1.52
                                   :color (egaf-style-get st :text) :wrap t)
                        (when (plist-get c :replies)
                          (let ((reps (plist-get c :replies))
                                (rep-tot (or (plist-get c :reply-count) 0)))
                            (egaf-vstack :width 'fill :padding '(9 12) :gap 5.0
                                         :radius 8.0 :bg (egaf-style-get st :bg-subtle)
                              (cl-loop for r in reps
                                       collect
                                       (egaf-text (format "%s：%s"
                                                          (plist-get r :author)
                                                          (plist-get r :text))
                                                  :width 'fill :size 12.5 :wrap t
                                                  :color (egaf-style-get st :text-secondary)))
                              (when (> rep-tot (length reps))
                                (egaf-ui-button (format "展开全部 %d 条回复" rep-tot)
                                             :id (intern (format "xyz-cm-thread-%d" idx))
                                             :variant 'ghost :size 'xs
                                             :on-click (lambda (_e)
                                                         (egaf-xyz-api-load-comment-thread
                                                          cl app target-c)))))))))))
          (when (egaf-get app :comments-more)
            (egaf-hstack :width 'fill :justify 'center :padding '(4 0)
              (egaf-ui-button (if loading "加载中…" "加载更多评论")
                           :id 'xyz-comments-more-btn
                           :variant 'secondary :size 'sm :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-xyz-api-load-more-comments cl app)))))))))))

(defun egaf-xyz-ui--render-episode-player (app st vw)
  "Render full-screen / 2-column split Xiaoyuzhou Episode Player view."
  (let* ((cl (egaf-xyz-ui--client app))
         (ep (egaf-get app :current-episode))
         (ptab (egaf-get app :player-tab 'shownotes))
         (cm-cnt (or (and ep (plist-get ep :comment-count))
                     (egaf-get app :comments-total) 0))
         (wide-split-p (>= vw 940.0))
         (compact-p (< vw 640.0))
         (tab-items
          (list '(shownotes "节目简介")
                '(transcript "时间轴文稿")
                (list 'comments
                      (if (> cm-cnt 0)
                          (format "评论 %s" (egaf-xyz-api-format-count cm-cnt))
                        "评论"))))
         (tab-header
          (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
            (egaf-ui-segmented
             tab-items
             :id 'xyz-player-tabs :bind :player-tab
             :item-width (if compact-p 86.0 104.0)
             :on-change (lambda (next)
                          (when (and (eq next 'comments) ep)
                            (egaf-xyz-api-load-comments cl app ep nil t))))
            (unless compact-p
              (egaf-hstack :gap 6.0 :align 'center
                (egaf-ui-button "Buffer" :id 'xyz-emacs-notes-btn
                             :variant 'ghost :size 'xs :radius 999.0
                             :on-click (lambda (_e)
                                         (if (eq ptab 'transcript)
                                             (egaf-xyz-transcript-buffer)
                                           (egaf-xyz-shownotes-buffer))))
                (egaf-ui-button "Org 链接" :id 'xyz-emacs-org-btn
                             :variant 'ghost :size 'xs :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-xyz-api-notify
                                          app "在 Org 笔记按 M-x egaf-xyz-org-insert-link 插入当前秒数链接"
                                          'info 2.4)))))))
         (tab-body
          (pcase ptab
            ('transcript (egaf-xyz-ui--transcript-pane :key 'xyz-tx-pane :ep ep))
            ('comments   (egaf-xyz-ui--player-comments-body app st ep))
            (_           (egaf-xyz-ui--shownotes-pane :key 'xyz-sn-pane :ep ep)))))
    (if wide-split-p
        ;; Desktop 2-Column Split: Full-Height Deep Cover-Tinted Player Left + White Sheet Right
        (egaf-hstack :id 'xyz-player-screen :width 'fill :flex 1.0
                     :overflow 'hidden :bg (egaf-style-get st :bg)
          (egaf-xyz-ui--player-console-pane app st ep t)
          (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
                       :bg (egaf-style-get st :bg)
            (egaf-hstack :width 'fill :padding '(14 24 10 24)
                         :flex-shrink 0.0
                         :justify 'between :align 'center
                         :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
              tab-header)
            (egaf-scroll :key 'xyz-pl-right-scroll :scroll-id 'xyz-pl-right-scroll
                         :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                         :show-scrollbar t
              (egaf-vstack :width 'fill :padding '(18 26 26 26)
                tab-body))))
      ;; Medium / Mobile Single Vertical Scroll: Deep Cover Player Card + Shownotes Sheet
      (egaf-scroll :id 'xyz-player-screen
                   :key 'xyz-pl-stack-scroll :scroll-id 'xyz-pl-stack-scroll
                   :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                   :bg (egaf-style-get st :bg) :show-scrollbar t
        (egaf-vstack :width 'fill :padding (if compact-p '(10 12 20 12) '(14 20 24 20))
                     :gap 16.0
          (egaf-xyz-ui--player-console-pane app st ep nil)
          (egaf-vstack :width 'fill :padding '(14 16) :gap 14.0 :radius 18.0
                       :bg (egaf-xyz-ui--sheet-bg st)
                       :border (egaf-style-get st :border) :border-width 1.0
            tab-header
            (egaf-divider :color (egaf-style-get st :border-subtle))
            tab-body))))))

;;;; Cloud-Synced Play Queue Slide-Over Drawer & Login Modal

(defun egaf-xyz-ui--queue-drawer (app st vw)
  "Render cloud-synced Xiaoyuzhou `待播列表' slide-over drawer."
  (let* ((open (egaf-get app :queue-open))
         (cl (egaf-xyz-ui--client app))
         (queue (egaf-get app :queue))
         (cur-ep (egaf-get app :current-episode))
         (cur-eid (and cur-ep (plist-get cur-ep :eid)))
         (dw (min 392.0 (max 288.0 (* 0.42 vw)))))
    (egaf-ui-drawer
     open
     :key 'xyz-queue-drawer :id 'xyz-queue-drawer-panel
     :side 'right :width dw
     :title (format "待播列表 (%d)" (length queue))
     :subtitle "与小宇宙云端播放列表同步 · C-x C-q 原位编辑"
     :on-close (lambda () (egaf-set app :queue-open nil))
     :header-right
     (when queue
       (egaf-ui-button "清空" :id 'xyz-queue-clear-btn :variant 'ghost :size 'xs
                    :on-click (lambda (_e)
                                (egaf-set app :queue nil)
                                (egaf-xyz-api--sync-cloud-queue cl app))))
     :body
     (if (null queue)
         (egaf-ui-empty-state "待播列表为空" :subtitle "右键任意单集可加入待播列表"
                           :icon 'list)
       (egaf-ui-virtual-list
        app queue
        :key 'xyz-queue-vlist :id 'xyz-queue-vlist :scroll-id 'xyz-queue-scroll
        :flex 1.0 :item-height 58.0
        :dom-collection 'queue
        :dom-editable t
        :dom-format-item (lambda (ep idx)
                           (egaf-xyz-dom-format-episode ep idx cur-eid))
        :on-dom-commit (lambda (diff rb)
                         (egaf-xyz-dom-commit-queue cl app diff rb))
        :on-activate (lambda (ep _idx)
                       (egaf-xyz-api-play-episode cl app ep))
        :render-item
        (lambda (ep idx)
          (let* ((eid (plist-get ep :eid))
                 (is-cur (and cur-eid (equal eid cur-eid))))
            (egaf-hstack
             :key (format "qrow-%s" eid)
             :id (intern (format "xyz-qrow-%d" idx))
             :width 'fill :height 56.0 :padding '(6 12) :gap 10.0 :align 'center
             :bg (when is-cur (egaf-xyz-ui--sky-wash st 0.14))
             :cursor 'hand
             :hover-style (unless is-cur
                            (list :bg (egaf-style-get st :surface-hover)))
             :on-click (lambda (_e) (egaf-xyz-api-play-episode cl app ep))
             (egaf-xyz-ui--cover-box st (plist-get ep :cover)
                                     :size 38.0 :radius 7.0
                                     :title (plist-get ep :podcast-title)
                                     :color (plist-get ep :podcast-color))
             (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
               (egaf-text (plist-get ep :title) :size 12.5
                          :weight (if is-cur 'bold 'medium)
                          :color (if is-cur
                                     (egaf-xyz-ui--sky st)
                                   (egaf-style-get st :text))
                          :ellipsis t)
               (egaf-text (format "%s · %s"
                                  (plist-get ep :podcast-title)
                                  (egaf-xyz-ui--short-minutes
                                   (plist-get ep :duration)))
                          :size 11.0 :color (egaf-style-get st :text-muted)
                          :ellipsis t))
             (egaf-ui-icon-button
              'close :size 24.0 :variant 'ghost
              :tooltip "移出待播列表"
              :on-click (lambda (ev)
                          (egaf-stop-propagation ev)
                          (egaf-xyz-api-queue-remove cl app eid)))))))))))

(defun egaf-xyz-ui--login-modal (app st)
  "Render Xiaoyuzhou Login Modal (`手机扫码' / `本机 App 导入' / `粘贴 Token')."
  (let* ((open (egaf-get app :login-open))
         (cl (egaf-xyz-ui--client app))
         (tab (egaf-get app :login-tab 'qr))
         (qr-png (egaf-get app :login-qr-path))
         (status (egaf-get app :login-status))
         (has-mac (egaf-get app :has-mac-container)))
    (egaf-ui-modal
     open
     :key 'xyz-login-modal
     :title "登录小宇宙 FM"
     :subtitle (if has-mac
                   "官方手机扫码或一键复用本机小宇宙 App 登录态（零滑块验证码）"
                 "使用小宇宙 App 手机扫码或粘贴 Token 登录（零滑块验证码）")
     :width 440.0
     :on-close (lambda ()
                 (egaf-xyz-api-qr-cancel cl)
                 (egaf-set app :login-open nil))
     :footer
     (egaf-hstack :width 'fill :justify 'end :gap 8.0
       (egaf-ui-button "关闭" :id 'xyz-login-cancel-btn :variant 'secondary :size 'sm
                    :radius 999.0
                    :on-click (lambda (_e)
                                (egaf-xyz-api-qr-cancel cl)
                                (egaf-set app :login-open nil)))
       (when (eq tab 'token)
         (egaf-ui-button "验证并登录" :id 'xyz-login-submit-btn :variant 'cta :size 'sm
                      :radius 999.0
                      :on-click (lambda (_e)
                                  (egaf-xyz-api-submit-token-login
                                   cl app
                                   (egaf-untracked (egaf-get app :login-token)))))))
     :body
     (egaf-vstack :width 'fill :gap 14.0 :align 'center
       (egaf-ui-segmented
        (if has-mac
            '((qr "手机扫码") (mac "本机 App") (token "粘贴 Token"))
          '((qr "手机扫码") (token "粘贴 Token")))
        :bind :login-tab :id 'xyz-login-tabs :item-width (if has-mac 114.0 168.0)
        :on-change (lambda (next)
                     (cond
                      ((eq next 'qr)
                       (egaf-xyz-api-qr-start cl app))
                      ((eq next 'token)
                       (egaf-xyz-api-qr-cancel cl)
                       (egaf-focus app 'xyz-token-ed))
                      (t
                       (egaf-xyz-api-qr-cancel cl)))))
       (pcase tab
         ('mac
          (egaf-vstack :width 'fill :padding '(12 8) :gap 12.0 :align 'center
            (egaf-text (if has-mac
                           "仅在点击下方按钮时按需读取本机小宇宙 App 容器登录态（首次点击系统会询问授权；无需授权可直接用「手机扫码」登录）。"
                         "当前系统非 macOS，请使用「手机扫码」或「粘贴 Token」登录。")
                       :width 'fill :size 12.5 :line-height 1.45 :wrap t
                       :color (egaf-style-get st :text-secondary))
            (egaf-ui-button "一键导入本机小宇宙 App 登录态"
                         :id 'xyz-mac-import-btn :variant 'cta :size 'md
                         :icon 'user :radius 999.0
                         :disabled (not has-mac)
                         :on-click (lambda (_e)
                                     (egaf-xyz-api-import-mac-login cl app)))))
         ('token
          (egaf-vstack :width 'fill :gap 8.0
            (egaf-text "粘贴 x-jike-refresh-token（或包含 access/refresh token 的 JSON）："
                       :size 12.0 :color (egaf-style-get st :text-secondary))
            (egaf-ui-input :id 'xyz-token-ed
                        :bind :login-token :width 'fill
                        :placeholder "eyJhbGciOiJIUzI1NiIs..."
                        :on-submit (lambda (v)
                                     (egaf-xyz-api-submit-token-login cl app v)))))
         (_
          (egaf-vstack :width 'fill :gap 10.0 :align 'center
            (egaf-box :width 184.0 :height 184.0 :radius 16.0 :padding 8.0
                      :align 'center :justify 'center
                      :bg "#FFFFFF"
                      :border (egaf-style-get st :border) :border-width 1.0
              (if (and (stringp qr-png) (file-readable-p qr-png))
                  (egaf-image qr-png :width 168.0 :height 168.0 :radius 6.0)
                (egaf-xyz-ui--planet-mark st 68.0 "#161517")))
            (egaf-ui-button "刷新二维码" :id 'xyz-qr-refresh-btn
                         :variant 'secondary :size 'xs :icon 'refresh :radius 999.0
                         :on-click (lambda (_e) (egaf-xyz-api-qr-start cl app))))))
       (when (and status (not (string-empty-p status)))
         (egaf-text status :width 'fill :size 12.0 :align 'center :wrap t
                    :color (egaf-xyz-ui--sky st)))))))

;;;; Root Xiaoyuzhou Renderer & Docked Mini-Player Sidebar

(defun egaf-xyz-ui-render (app st vw _vh)
  "Render 1:1 Xiaoyuzhou FM App (`发现' · `订阅' · `个人' + Capsule + Player)."
  (let ((nav (egaf-get app :nav 'discover))
        (player-open (egaf-get app :player-open)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (if player-open
          (egaf-xyz-ui--render-episode-player app st vw)
        (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
          (egaf-xyz-ui--top-search-header app st vw)
          (egaf-ui-nodejs-banner
           :key 'xyz-node-banner :id 'xyz-node-missing-banner
           :program-var 'egaf-xyz-node-program
           :on-ready (lambda (_info)
                       (when (egaf-live-p app)
                         (egaf-xyz-api-load-home (egaf-xyz-ui--client app) app))))
          (pcase nav
            ('subscriptions  (egaf-xyz-ui--render-subscriptions app st vw))
            ('profile        (egaf-xyz-ui--render-profile app st vw))
            ('podcast-detail (egaf-xyz-ui--render-podcast-detail app st vw))
            ('search         (egaf-xyz-ui--render-search app st vw))
            (_               (egaf-xyz-ui--render-discover app st vw)))
          (egaf-xyz-ui--mini-player-bar app st vw)
          (egaf-xyz-ui--bottom-tab-bar app st)))
      (egaf-xyz-ui--queue-drawer app st vw)
      (egaf-xyz-ui--login-modal app st))))

(defun egaf-xyz-ui-render-sidebar (app st _vw _vh)
  "Render compact 36-column Xiaoyuzhou docked side-window mini-player."
  (let* ((cl (egaf-xyz-ui--client app))
         (ep (egaf-get app :current-episode))
         (playing (eq (egaf-get app :play-state) 'playing))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (bins (egaf-get app :clap-bins))
         (claps (egaf-get app :claps))
         (queue (egaf-get app :queue))
         (cur-eid (and ep (plist-get ep :eid)))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "小宇宙 FM"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (atmo-bg (egaf-xyz-ui--player-atmosphere st pod-color))
         (acc-col (egaf-xyz-ui--player-accent st pod-color)))
    (egaf-vstack :width 'fill :height 'fill :padding '(12 12) :gap 12.0
                 :bg (egaf-style-get st :bg)
      ;; Deep Cover-Atmosphere Mini Console Card
      (egaf-vstack :width 'fill :padding '(14 14) :gap 10.0 :radius 16.0
                   :bg atmo-bg
        (egaf-hstack :width 'fill :gap 10.0 :align 'center
          (egaf-xyz-ui--cover-box st (and ep (plist-get ep :cover))
                                  :size 48.0 :radius 9.0
                                  :title pod-title :color pod-color)
          (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
            (egaf-text pod-title :size 11.0 :weight 'bold
                       :color acc-col :ellipsis t)
            (egaf-text (or (and ep (plist-get ep :title)) "小宇宙播客")
                       :size 12.5 :weight 'bold :color "#FFFFFF"
                       :wrap t :max-lines 2)))
        (egaf-xyz-ui--live-waveform
         :key 'xyz-sb-waveform
         :ep ep :bins bins :claps claps :bar-accent acc-col :light-surface nil)
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-box :id 'xyz-sb-back :padding '(4 8) :radius 999.0 :cursor 'hand
                    :on-click (lambda (_e)
                                (egaf-xyz-api-seek-relative cl app -15.0))
            (egaf-text "-15s" :size 11.5 :weight 'bold :color "#FFFFFFD8"))
          (egaf-box
           :id 'xyz-sb-play :width 38.0 :height 38.0 :radius 999.0
           :align 'center :justify 'center :cursor 'hand :focusable t
           :bg "#FFFFFF"
           :on-click (lambda (_e) (egaf-xyz-api-toggle-play cl app))
           (egaf-icon (if playing 'pause 'play) :size 15.0 :color "#13141A"))
          (egaf-box :id 'xyz-sb-fwd :padding '(4 8) :radius 999.0 :cursor 'hand
                    :on-click (lambda (_e)
                                (egaf-xyz-api-seek-relative cl app 30.0))
            (egaf-text "+30s" :size 11.5 :weight 'bold :color "#FFFFFFD8"))
          (egaf-box :id 'xyz-sb-speed :padding '(4 9) :radius 999.0
                    :cursor 'hand :bg "#FFFFFF18"
                    :on-click (lambda (_e) (egaf-xyz-api-cycle-speed cl app))
            (egaf-text (format "%.2gx" spd) :size 11.0 :weight 'bold
                       :color "#FFFFFFE0"))))
      ;; Upcoming Queue Sheet
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-hstack :gap 6.0 :align 'center
          (egaf-xyz-ui--planet-mark st 20.0)
          (egaf-text (format "待播列表 (%d)" (length queue))
                     :size 12.0 :weight 'bold
                     :color (egaf-style-get st :text-secondary)))
        (egaf-ui-button "主界面" :variant 'ghost :size 'xs :radius 999.0
                     :on-click (lambda (_e) (egaf-xyz))))
      (egaf-scroll :key 'xyz-sb-scroll :scroll-id 'xyz-sb-scroll
                   :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                   :show-scrollbar t
        (egaf-vstack :width 'fill :gap 2.0
          (cl-loop for item in queue
                   for is-cur = (and cur-eid (equal cur-eid (plist-get item :eid)))
                   collect
                   (let ((target item))
                     (egaf-hstack
                      :key (format "sbq-%s" (plist-get item :eid))
                      :width 'fill :padding '(7 8) :gap 9.0 :radius 9.0
                      :align 'center :cursor 'hand
                      :bg (when is-cur (egaf-xyz-ui--sky-wash st 0.12))
                      :hover-style (unless is-cur
                                     (list :bg (egaf-style-get st :surface-hover)))
                      :on-click (lambda (_e)
                                  (egaf-xyz-api-play-episode cl app target))
                      (egaf-xyz-ui--cover-box
                       st (plist-get item :cover)
                       :size 34.0 :radius 7.0
                       :title (plist-get item :podcast-title)
                       :color (plist-get item :podcast-color))
                      (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
                        (egaf-text (plist-get item :title) :size 12.0
                                   :weight (if is-cur 'bold 'medium)
                                   :color (if is-cur
                                              (egaf-xyz-ui--sky st)
                                            (egaf-style-get st :text))
                                   :ellipsis t)
                        (egaf-text (format "%s · %s"
                                           (plist-get item :podcast-title)
                                           (egaf-xyz-ui--short-minutes
                                            (plist-get item :duration)))
                                   :size 10.5
                                   :color (egaf-style-get st :text-muted)
                                   :ellipsis t))))))))))

(provide 'egaf-xyz-ui)
;;; egaf-xyz-ui.el ends here
