;;; egaf-ncm-ui.el --- Pure declarative NetEase Cloud Music 3.x UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;;; Commentary:
;; Pure declarative GPU UI for `egaf-ncm', modeled 1:1 after NetEase Cloud
;; Music 3.1 desktop using official `egaf' widgets (`egaf-ui-sidebar-nav',
;; `egaf-ui-tabs', `egaf-ui-section-header', `egaf-ui-media-card', `egaf-ui-avatar',
;; `egaf-ui-drawer', `egaf-ui-data-table', `egaf-ui-slider', `egaf-ui-search-bar',
;; `egaf-ui-modal', `egaf-ui-popup-menu', `egaf-ui-notify').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-ncm-api)
(require 'egaf-ncm-dom)

(declare-function egaf-ncm "egaf-ncm" ())
(declare-function egaf-ncm-mode-line-mode "egaf-ncm-emacs" (&optional arg))

;;;; Authentic NetEase Cloud Music 3.1 Palettes & Constants

(defconst egaf-ncm-ui--brand-red "#FC3D49"
  "Primary NetEase Cloud Music brand red.")

(defconst egaf-ncm-ui--red-gradient '(:linear 90 "#FC3D49" "#FA3E54")
  "Active sidebar pill and CTA red gradient.")

(defconst egaf-ncm-ui--light-palette
  (list :dark nil
        :bg "#F7F9FC" :bg-subtle "#F0F3F6"
        :surface "#F0F3F6" :surface-2 "#EAEFF5"
        :surface-hover "#E4E8EE" :surface-active "#DCE2EA"
        :surface-elevated "#FFFFFF" :input-bg "#EDF0F6"
        :surface-chrome "#FAFAFA" :border-chrome "#EBECEF" :track "#E5E7EB"
        :border "#E5E8EE" :border-subtle "#ECEFF4" :border-strong "#CFD5E0"
        :border-focus "#FC3D49"
        :text "#283248" :text-secondary "#5E687B"
        :text-muted "#8B93A3" :text-subtle "#A7AFBE"
        :accent "#FC3D49" :accent-hover "#E62E3B" :accent-text "#FFFFFF"
        :accent-soft "#FFF0F1" :accent-border "#FCD4D7"
        :cta-bg "#FC3D49" :cta-hover "#E62E3B" :cta-active "#C92430"
        :cta-text "#FFFFFF"
        :brand-gradient egaf-ncm-ui--red-gradient
        :like-color "#FC3D49")
  "NetEase Cloud Music 3.1 macOS light theme palette.")

(defconst egaf-ncm-ui--dark-palette
  (list :dark t
        :bg "#13131A" :bg-subtle "#191922"
        :surface "#1A1A23" :surface-2 "#23232F"
        :surface-hover "#2A2A38" :surface-active "#323242"
        :surface-elevated "#1E1E29" :input-bg "#23232F"
        :surface-chrome "#181822" :border-chrome "#282836" :track "#323244"
        :border "#2B2B39" :border-subtle "#232330" :border-strong "#3C3C4E"
        :border-focus "#FC3D49"
        :text "#F2F4F8" :text-secondary "#A8B0C2"
        :text-muted "#737B8E" :text-subtle "#545B6C"
        :accent "#FC3D49" :accent-hover "#FF5460" :accent-text "#FFFFFF"
        :accent-soft "#36181D" :accent-border "#6B2630"
        :cta-bg "#FC3D49" :cta-hover "#FF5460" :cta-active "#D92A37"
        :cta-text "#FFFFFF"
        :brand-gradient egaf-ncm-ui--red-gradient
        :like-color "#FC3D49")
  "NetEase Cloud Music dark studio vinyl theme palette.")

(defconst egaf-ncm-ui--editorial-tints
  ["#253346" "#1D4C78" "#AD7774" "#4C3527" "#346982" "#8C7D6B"]
  "Editorial caption footer tints matching NetEase 3.1 home poster cards.")

(defconst egaf-ncm-ui--moods
  '((night  "夜晚" "夜深人静，慢歌陪你" "#0F1219" "#1F2633" "#F3D39C" 2884035)
    (focus  "专注" "纯音乐与轻器乐伴学" "#101B24" "#1D3547" "#7DD3FC" 3778678)
    (sleep  "助眠" "舒缓白噪与温柔钢琴" "#151326" "#28224A" "#C4B5FD" 3779629)
    (energy "燃脂" "节奏律动瞬间提神" "#211216" "#421D26" "#FDA4AF" 19723756))
  "Scene mood card presets `(ID LABEL DESC BG1 BG2 GLOW PLAYLIST-ID)'.")

(defconst egaf-ncm-ui--podcast-cats
  '("全部" "情感" "有声书" "脱口秀" "知识" "二次元" "生活" "音乐播客")
  "Podcast category filter pills.")

(defconst egaf-ncm-ui--themes
  '((emacs         "原生" :long "原生（跟随 Emacs）" :desc "自动同步 Emacs 主题色相与明暗")
    (netease-light "浅色" :long "浅色（网易云亮色）" :desc "清爽明亮云音乐桌面配色")
    (netease-dark  "深色" :long "深色（黑胶暗夜）"   :desc "沉静黑胶录音室深色配色"))
  "Three-state appearance metadata for `egaf-ncm'.")

(defun egaf-ncm-ui-palette (theme)
  "Resolve THEME symbol (`netease-light', `netease-dark', `emacs') to EGAF palette."
  (pcase theme
    ('netease-dark egaf-ncm-ui--dark-palette)
    ('emacs 'emacs)
    (_ egaf-ncm-ui--light-palette)))

(defun egaf-ncm-ui--resolve-typography-spec (preset)
  "Resolve typography PRESET (symbol or custom pair plist) to EGAF spec."
  (let* ((eff (if (symbolp preset)
                  (egaf-normalize-typography-id preset)
                preset)))
    (cond
     ((and (consp eff) (keywordp (car eff)))
      (egaf-typography-preset eff))
     ((assq eff egaf-typography-presets)
      eff)
     (t
      (let* ((entries (and (boundp 'egaf-ncm-font-presets) egaf-ncm-font-presets))
             (entry (or (and (symbolp eff) (alist-get eff entries))
                        (egaf-typography-preset eff)))
             (sans (or (plist-get entry :font-sans) (plist-get entry :sans))))
        (list :typography eff
              :font-sans sans
              :font-num (or (plist-get entry :font-num) sans "tabular")
              :font-mono (plist-get entry :font-mono)))))))

(defun egaf-ncm-ui-apply-style (app &optional theme font-preset)
  "Apply THEME and FONT-PRESET onto APP (and sibling sidebar/main session)."
  (let* ((eff-theme (or theme (egaf-untracked (egaf-get app :theme)) 'emacs))
         (raw-font (or font-preset
                       (egaf-untracked (egaf-get app :font-preset))
                       (and (boundp 'egaf-ncm-default-font) egaf-ncm-default-font)
                       'wenkai))
         (eff-font (if (symbolp raw-font)
                       (egaf-normalize-typography-id raw-font)
                     raw-font))
         (pal (egaf-ncm-ui-palette eff-theme))
         (typo (egaf-ncm-ui--resolve-typography-spec eff-font)))
    (dolist (target (delq nil (list app
                                    (egaf-app-find 'egaf-ncm)
                                    (egaf-app-find 'egaf-ncm-sidebar))))
      (when (egaf-live-p target)
        (egaf-batch
          (egaf-set target :theme eff-theme)
          (egaf-set target :font-preset eff-font))
        (egaf-set-style target :palette pal :typography typo :overrides nil)))))

(defun egaf-ncm-ui--accent (st)
  "Return primary brand or host-theme accent color for style ST."
  (or (egaf-style-get st :accent) egaf-ncm-ui--brand-red))

(defun egaf-ncm-ui--accent-fg (st)
  "Return legible foreground over primary accent for style ST."
  (or (egaf-style-get st :accent-text)
      (egaf-style-get st :cta-text)
      "#ffffff"))

(defun egaf-ncm-ui--pill-bg (st)
  "Return active pill/CTA fill (NetEase gradient or pure Emacs accent) for ST."
  (or (egaf-style-get st :brand-gradient)
      (egaf-ncm-ui--accent st)))

(defun egaf-ncm-ui--like-color (st)
  "Return heart-favorite red (brand red or OKLCH-calmed Emacs danger red)."
  (or (egaf-style-get st :like-color)
      (egaf-style-get st :danger)
      egaf-ncm-ui--brand-red))

(defun egaf-ncm-ui--greeting ()
  "Return time-of-day Chinese greeting matching NetEase home card."
  (let ((hr (nth 2 (decode-time))))
    (cond
     ((< hr 6)  "夜深了，")
     ((< hr 11) "早上好，")
     ((< hr 14) "中午好，")
     ((< hr 18) "下午好，")
     ((< hr 22) "晚上好，")
     (t         "夜深了，"))))

(defun egaf-ncm-ui--cols-for (cw &optional max-cols min-card-w)
  "Return responsive card grid column count for content width CW."
  (let* ((mc (or max-cols 6))
         (minw (float (or min-card-w 152.0)))
         (pad (if (< cw 620.0) 24.0 56.0))
         (avail (max 160.0 (- cw pad)))
         (raw (floor (/ avail minw)))
         (n (cond ((< cw 270.0) 1)
                  ((< cw 480.0) (min mc 2))
                  (t (max 2 (min mc raw))))))
    (make-list n '(:fr 1))))

(defun egaf-ncm-ui--quality-tag (level)
  "Return compact badge label for audio quality LEVEL."
  (pcase level
    ("jymaster" "超清母带")
    ("hires"    "Hi-Res")
    ("lossless" "无损")
    ("sq"       "SQ")
    ("standard" "标准")
    (_          "HQ")))

(defun egaf-ncm-ui--initial-char (str fallback)
  "Return the first character of STR, or FALLBACK when STR is nil/empty."
  (if (and (stringp str) (> (length str) 0))
      (substring str 0 1)
    fallback))

(defun egaf-ncm-ui--truncate (str max-len)
  "Truncate STR to MAX-LEN characters with ellipsis when needed."
  (let ((s (or str "")))
    (if (> (length s) max-len)
        (concat (substring s 0 (max 1 (1- max-len))) "…")
      s)))

(defun egaf-ncm-ui--toggle-mute (app)
  "Toggle mute on APP while remembering the previous non-zero volume."
  (let* ((cl (egaf-ncm-ui--client app))
         (cur (float (or (egaf-untracked (egaf-get app :volume)) 70.0))))
    (if (<= cur 0.5)
        (let ((prev (egaf-untracked (egaf-get app :pre-mute-volume))))
          (egaf-ncm-api-set-volume
           cl app (if (and (numberp prev) (> prev 0.5)) (float prev) 70.0)))
      (egaf-set app :pre-mute-volume cur)
      (egaf-ncm-api-set-volume cl app 0.0))))

(defun egaf-ncm-ui--toggle-queue (app)
  "Toggle right-hand Play Queue drawer on APP, dismissing Comments if open."
  (let ((open (not (egaf-untracked (egaf-get app :queue-open)))))
    (egaf-batch
      (when open
        (egaf-set app :comments-open nil)
        (egaf-set app :comment-reply-target nil))
      (egaf-set app :queue-open open))))

(defun egaf-ncm-ui--playlist-description (det pl-entry subtitle)
  "Return real playlist description without falling back to synthetic track counts."
  (cond
   ((and det (plist-member det :description))
    (or (plist-get det :description) ""))
   ((and pl-entry (plist-member pl-entry :description))
    (or (plist-get pl-entry :description) ""))
   ((and (stringp subtitle)
         (not (string-match-p "\\`[0-9]+ 首歌曲" subtitle)))
    subtitle)
   (t "")))

;;;; Navigation & Action Helpers

(defun egaf-ncm-ui--client (app)
  "Retrieve the `egaf-ncm-client' stored on APP."
  (egaf-untracked (egaf-get app :client)))

(defun egaf-ncm-ui--active-scroll-id (nav)
  "Return primary scroll container ID for navigation view NAV."
  (pcase nav
    ('home 'ncm-home-scroll)
    ('featured 'ncm-feat-scroll)
    ('podcast 'ncm-pod-scroll)
    ('search 'ncm-srch-scroll)
    ('rank 'ncm-rank-scroll)
    ('settings 'ncm-settings-scroll)
    ((or 'detail 'liked 'daily 'recent 'downloads) 'ncm-det-scroll)
    (_ nil)))

(defun egaf-ncm-ui--nav-snapshot (app)
  "Capture current navigation view, detail payload, and scroll offset."
  (let* ((cur (egaf-untracked (egaf-get app :nav)))
         (sid (egaf-ncm-ui--active-scroll-id cur))
         (sy (if sid (cdr (egaf-scroll-offset app sid)) 0.0)))
    (list :nav cur
          :scroll-id sid
          :scroll-y sy
          :detail (when (memq cur '(detail liked recent daily))
                    (egaf-untracked (egaf-get app :detail)))
          :artist-albums (when (eq cur 'detail)
                           (egaf-untracked (egaf-get app :artist-albums)))
          :artist-desc (when (eq cur 'detail)
                         (egaf-untracked (egaf-get app :artist-desc)))
          :artist-followed (when (eq cur 'detail)
                             (egaf-untracked (egaf-get app :artist-followed)))
          :detail-tab (when (eq cur 'detail)
                        (egaf-untracked (egaf-get app :detail-tab))))))

(defun egaf-ncm-ui--restore-snapshot (app snap)
  "Restore navigation snapshot SNAP and scroll position onto APP."
  (let ((nav (if (listp snap) (plist-get snap :nav) snap))
        (det (and (listp snap) (plist-get snap :detail)))
        (albs (and (listp snap) (plist-get snap :artist-albums)))
        (adesc (and (listp snap) (plist-get snap :artist-desc)))
        (afol (and (listp snap) (plist-get snap :artist-followed)))
        (dtab (and (listp snap) (plist-get snap :detail-tab)))
        (sid (and (listp snap) (plist-get snap :scroll-id)))
        (sy (float (or (and (listp snap) (plist-get snap :scroll-y)) 0.0))))
    (egaf-set app :nav nav)
    (egaf-set app :multi-select-on nil)
    (egaf-set app :selected-song-ids nil)
    (egaf-set app :detail-filter "")
    (egaf-set app :detail-scrolled (and (> sy 120.0)
                                        (> (length (plist-get det :songs)) 12)))
    (when det (egaf-set app :detail det))
    (when (eq nav 'detail)
      (egaf-set app :artist-albums albs)
      (egaf-set app :artist-desc adesc)
      (egaf-set app :artist-followed afol)
      (egaf-set app :detail-tab (or dtab 'songs)))
    (when sid
      (if (egaf-ncm-api--mock-p)
          (egaf-scroll-to app sid sy nil)
        (run-at-time 0.03 nil
                     (lambda ()
                       (when (egaf-live-p app)
                         (egaf-scroll-to app sid sy nil))))))))

(defun egaf-ncm-ui--push-view (app view &optional keep-detail)
  "Navigate APP to VIEW, push snapshot onto back stack, and clear forward stack."
  (let ((cur (egaf-untracked (egaf-get app :nav)))
        (hist (egaf-untracked (egaf-get app :history)))
        (snap (egaf-ncm-ui--nav-snapshot app))
        (dest-sid (egaf-ncm-ui--active-scroll-id view)))
    (unless (and (equal cur view) (not keep-detail))
      (egaf-batch
        (when (and cur (or (not (equal cur view)) keep-detail))
          (egaf-set app :history (cons snap (cl-subseq hist 0 (min 15 (length hist))))))
        (egaf-set app :forward-history nil)
        (egaf-set app :search-popover-open nil)
        (egaf-set app :multi-select-on nil)
        (egaf-set app :selected-song-ids nil)
        (egaf-set app :detail-filter "")
        (egaf-set app :detail-scrolled nil)
        (egaf-set app :nav view))
      (when dest-sid
        (egaf-scroll-to app dest-sid 0.0 nil)))))

(defun egaf-ncm-ui--go-back (app)
  "Pop previous snapshot from back stack and push current onto forward stack."
  (let ((hist (egaf-untracked (egaf-get app :history)))
        (fwd (egaf-untracked (egaf-get app :forward-history))))
    (when (consp hist)
      (let ((cur-snap (egaf-ncm-ui--nav-snapshot app)))
        (egaf-batch
          (egaf-ncm-ui--restore-snapshot app (car hist))
          (egaf-set app :history (cdr hist))
          (egaf-set app :forward-history
                    (cons cur-snap (cl-subseq fwd 0 (min 15 (length fwd))))))))))

(defun egaf-ncm-ui--go-forward (app)
  "Pop next snapshot from forward stack and push current onto back stack."
  (let ((hist (egaf-untracked (egaf-get app :history)))
        (fwd (egaf-untracked (egaf-get app :forward-history))))
    (when (consp fwd)
      (let ((cur-snap (egaf-ncm-ui--nav-snapshot app)))
        (egaf-batch
          (egaf-ncm-ui--restore-snapshot app (car fwd))
          (egaf-set app :forward-history (cdr fwd))
          (egaf-set app :history
                    (cons cur-snap (cl-subseq hist 0 (min 15 (length hist))))))))))

(defun egaf-ncm-ui--open-playlist (app pl)
  "Open playlist PL plist in detail view and load its tracks asynchronously."
  (let* ((id (plist-get pl :id))
         (title (or (plist-get pl :name) "歌单"))
         (cover (plist-get pl :cover))
         (cnt (plist-get pl :track-count))
         (pc (plist-get pl :play-count))
         (sub (string-join
               (delq nil (list (when (and cnt (> cnt 0)) (format "%d 首歌曲" cnt))
                               (when (and pc (> pc 0))
                                 (format "播放 %s" (egaf-ncm-api-format-count pc)))))
               " · ")))
    (egaf-ncm-ui--push-view app 'detail t)
    (egaf-ncm-api-load-collection
     (egaf-ncm-ui--client app) app 'playlist id title cover sub)))

(defun egaf-ncm-ui--open-album (app alb)
  "Open album ALB plist (or name/id) in detail view."
  (let* ((id (plist-get alb :id))
         (name (or (plist-get alb :name) "专辑"))
         (cover (or (plist-get alb :cover-lg) (plist-get alb :cover)))
         (art (plist-get alb :artist))
         (yr (plist-get alb :year))
         (sub (string-join
               (delq nil (list (when (and (stringp art) (not (string-empty-p art))) art)
                               (when (and (numberp yr) (> yr 0)) (format "%d年" yr))))
               " · ")))
    (egaf-ncm-ui--push-view app 'detail t)
    (egaf-ncm-api-load-collection
     (egaf-ncm-ui--client app) app 'album id name cover
     (unless (string-empty-p sub) sub))))

(defun egaf-ncm-ui--open-artist (app art)
  "Open artist ART top tracks and albums in detail view."
  (let ((id (plist-get art :id))
        (name (or (plist-get art :name) "歌手"))
        (cover (plist-get art :cover))
        (msz (plist-get art :music-size)))
    (egaf-ncm-ui--push-view app 'detail t)
    (egaf-ncm-api-load-collection
     (egaf-ncm-ui--client app) app 'artist id name cover
     (if (and msz (> msz 0)) (format "热门单曲 · 共 %d 首作品" msz) "热门单曲"))))

(defun egaf-ncm-ui--open-podcast (app pod)
  "Open podcast POD episodes in detail view."
  (let ((id (plist-get pod :id))
        (name (or (plist-get pod :name) "播客"))
        (cover (plist-get pod :cover))
        (dj (plist-get pod :dj)))
    (egaf-ncm-ui--push-view app 'detail t)
    (egaf-ncm-api-load-collection
     (egaf-ncm-ui--client app) app 'podcast id name cover
     (if (and (stringp dj) (not (string-empty-p dj)))
         (format "播主：%s" dj)
       "播客节目"))))

(defun egaf-ncm-ui--open-comments (app song)
  "Open slide-over Comments drawer for SONG."
  (when (and song (plist-get song :id))
    (let ((prev (egaf-untracked (egaf-get app :comments-song))))
      (egaf-set app :queue-open nil)
      (unless (and prev (egaf-ncm-ui--id-equal (plist-get prev :id) (plist-get song :id)))
        (egaf-scroll-to app 'ncm-cmt-scroll 0.0 nil))
      (egaf-ncm-api-load-comments (egaf-ncm-ui--client app) app song nil))))

(defun egaf-ncm-ui--run-search (app query)
  "Submit QUERY to NetEase search, record history, and dismiss search popover."
  (let ((trim (string-trim (or query "")))
        (cl (egaf-ncm-ui--client app)))
    (unless (string-empty-p trim)
      (egaf-batch
        (egaf-set app :search-draft trim)
        (egaf-set app :search-popover-open nil))
      (egaf-ncm-api-search-history-add app trim)
      (egaf-ncm-ui--push-view app 'search)
      (egaf-ncm-api-search cl app trim))))

(defun egaf-ncm-ui--schedule-search-blur (app)
  "Defer closing search popover slightly on blur so popover clicks land first."
  (let ((cl (egaf-ncm-ui--client app)))
    (when (timerp (egaf-ncm-client-blur-timer cl))
      (ignore-errors (cancel-timer (egaf-ncm-client-blur-timer cl))))
    (setf (egaf-ncm-client-blur-timer cl)
          (run-at-time
           0.16 nil
           (lambda ()
             (setf (egaf-ncm-client-blur-timer cl) nil)
             (when (and (egaf-live-p app)
                        (not (eq (egaf-app-focused-id app) 'ncm-search-input)))
               (egaf-set app :search-popover-open nil)))))))

(defun egaf-ncm-ui--select-nav (app target)
  "Handle sidebar navigation click for TARGET."
  (let ((cl (egaf-ncm-ui--client app)))
    (cond
     ((and (consp target) (eq (car target) 'pl))
      (let* ((pid (cdr target))
             (all (append (egaf-untracked (egaf-get app :my-playlists))
                          (egaf-untracked (egaf-get app :playlists))
                          (egaf-untracked (egaf-get app :charts))))
             (pl (cl-find pid all :key (lambda (p) (plist-get p :id))
                          :test #'egaf-ncm-ui--id-equal)))
        (when pl (egaf-ncm-ui--open-playlist app pl))))
     ((eq target 'daily)
      (egaf-ncm-ui--push-view app 'daily)
      (egaf-ncm-api-load-collection
       cl app 'daily nil "每日推荐" nil "根据你的音乐口味生成，每天 6:00 更新"))
     ((eq target 'liked)
      (egaf-ncm-ui--push-view app 'liked)
      (egaf-ncm-api-load-collection cl app 'liked nil "我喜欢的音乐" nil "红心收藏歌单"))
     ((eq target 'collections)
      (egaf-ncm-ui--push-view app 'collections)
      (egaf-ncm-api-load-collections cl app))
     ((eq target 'rank)
      (egaf-ncm-ui--push-view app 'rank)
      (egaf-ncm-api-load-rank cl app))
     ((eq target 'recent)
      (egaf-ncm-ui--push-view app 'recent)
      (egaf-ncm-api-load-collection cl app 'recent nil "最近播放" nil "最近听过的单曲"))
     ((eq target 'downloads)
      (egaf-ncm-ui--push-view app 'downloads))
     ((eq target 'fm)
      (egaf-ncm-ui--push-view app 'fm)
      (unless (egaf-untracked (egaf-get app :fm-songs))
        (egaf-ncm-api-load-fm cl app)))
     (t
      (egaf-ncm-ui--push-view app target)))))

(defun egaf-ncm-ui-toggle-settings (app)
  "Toggle `egaf-ncm' between Preferences (`settings') and the previous view."
  (if (eq (egaf-untracked (egaf-get app :nav)) 'settings)
      (if (consp (egaf-untracked (egaf-get app :history)))
          (egaf-ncm-ui--go-back app)
        (egaf-set app :nav 'home))
    (egaf-batch
      (egaf-set app :lyrics-open nil)
      (egaf-set app :queue-open nil))
    (egaf-ncm-ui--push-view app 'settings)))

(defconst egaf-ncm-ui--pod-fm-channels
  '("睡前夜话" "人间剧场" "真实故事")
  "Three interactive channels shown on the Podcast `随心听 FM' tuner.")

(defun egaf-ncm-ui--micro-tag (text color &optional bg)
  "Render a crisp NetEase micro quality/VIP tag pill."
  (egaf-box :padding '(1 4) :radius 3.0 :flex-shrink 0.0
            :bg bg :border color :border-width 0.8
    (egaf-text text :size 9.0 :weight 'medium :color color :ellipsis nil)))

(defvar egaf-ncm-ui--liked-set-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping `:liked-ids' list identity to O(1) lookup hash table.")

(defun egaf-ncm-ui--id-equal (a b)
  "Compare two NetEase numeric/string IDs A and B robustly."
  (and a b
       (or (eql a b)
           (and (stringp a) (stringp b) (string= a b))
           (string= (format "%s" a) (format "%s" b)))))

(defun egaf-ncm-ui--liked-p (song-id liked-ids)
  "Return non-nil when SONG-ID is present in LIKED-IDS (O(1) memoized lookup)."
  (when (and song-id (consp liked-ids))
    (let ((ht (or (gethash liked-ids egaf-ncm-ui--liked-set-cache)
                  (let ((fresh (make-hash-table :test #'equal
                                                :size (max 16 (* 2 (length liked-ids))))))
                    (dolist (id liked-ids)
                      (when id
                        (puthash id t fresh)
                        (puthash (if (integerp id)
                                     (number-to-string id)
                                   (format "%s" id))
                                 t fresh)))
                    (puthash liked-ids fresh egaf-ncm-ui--liked-set-cache)))))
      (and (or (gethash song-id ht)
               (gethash (if (integerp song-id)
                            (number-to-string song-id)
                          (format "%s" song-id))
                        ht))
           t))))

(defun egaf-ncm-ui--song-index-in (songs song &optional fallback)
  "Locate 0-based index of SONG inside SONGS by ID, or FALLBACK."
  (or (and song songs
           (cl-position (plist-get song :id) songs
                        :key (lambda (s) (plist-get s :id))
                        :test #'egaf-ncm-ui--id-equal))
      fallback
      0))

(defun egaf-ncm-ui--open-login (app &optional tab)
  "Open the Login modal on APP, defaulting to TAB (`sms', `qr', or `cookie')."
  (let ((cl (egaf-ncm-ui--client app))
        (tname (or tab 'sms)))
    (egaf-ncm-api-qr-cancel cl)
    (egaf-batch
      (egaf-set app :login-tab tname)
      (egaf-set app :login-status nil)
      (egaf-set app :login-open t))
    (pcase tname
      ('qr (egaf-ncm-api-qr-start cl app))
      ('cookie (egaf-focus app 'ncm-cookie-ed))
      (_ (egaf-focus app 'ncm-phone-ed)))))

(defun egaf-ncm-ui--close-login (app)
  "Close the Login modal and cancel any in-flight QR poll."
  (egaf-ncm-api-qr-cancel (egaf-ncm-ui--client app))
  (egaf-batch
    (egaf-set app :login-open nil)
    (egaf-set app :login-status nil)))

(defun egaf-ncm-ui--open-quality-menu (app ev)
  "Open an interactive audio quality selector popup menu at EV."
  (let* ((cl (egaf-ncm-ui--client app))
         (cur (or (egaf-untracked (egaf-get app :audio-quality)) "lossless"))
         (opts '(("standard" "标准音质 (128k)")
                 ("exhigh"   "极高音质 (320k)")
                 ("lossless" "无损音质 (FLAC)")
                 ("hires"    "Hi-Res 超清母带"))))
    (egaf-ui-popup-menu
     app ev
     (mapcar (lambda (opt)
               (let ((lv (car opt))
                     (lbl (cadr opt)))
                 (list lbl
                       (lambda () (egaf-ncm-api-set-quality cl app lv))
                       :icon (if (equal lv cur) 'check 'music))))
             opts))))

(defun egaf-ncm-ui--open-volume-menu (app ev)
  "Open a compact volume preset popup menu at EV for narrow viewports."
  (let* ((cl (egaf-ncm-ui--client app))
         (cur (float (or (egaf-untracked (egaf-get app :volume)) 70.0)))
         (opts '((100.0 "音量 100%")
                 (75.0  "音量 75%")
                 (50.0  "音量 50%")
                 (25.0  "音量 25%")
                 (0.0   "静音"))))
    (egaf-ui-popup-menu
     app ev
     (mapcar (lambda (opt)
               (let* ((v (car opt))
                      (lbl (cadr opt))
                      (active (< (abs (- cur v)) 12.5)))
                 (list lbl
                       (lambda () (egaf-ncm-api-set-volume cl app v))
                       :icon (if active 'check (if (<= v 0.5) 'volume-mute 'volume)))))
             opts))))

(defun egaf-ncm-ui--open-speed-sleep-menu (app ev)
  "Open playback speed, sleep timer, and EQ equalizer popup menu at EV."
  (let* ((cl (egaf-ncm-ui--client app))
         (cur-sp (float (or (egaf-untracked (egaf-get app :playback-speed)) 1.0)))
         (sleep (egaf-untracked (egaf-get app :sleep-mode)))
         (cur-eq (or (egaf-untracked (egaf-get app :eq-preset)) 'flat))
         (sleep-mins (and (listp sleep) (plist-get sleep :mins)))
         (speeds '((0.75 "倍速 0.75x")
                   (1.0  "倍速 1.0x (正常)")
                   (1.25 "倍速 1.25x")
                   (1.5  "倍速 1.5x")
                   (2.0  "倍速 2.0x")))
         (eqs '((flat    "均衡器：平直 (关闭)")
                (pop     "均衡器：流行")
                (rock    "均衡器：摇滚")
                (vocal   "均衡器：人声增强")
                (bass    "均衡器：重低音")
                (classic "均衡器：古典")))
         (items
          (append
           (mapcar (lambda (opt)
                     (let ((sp (car opt))
                           (lbl (cadr opt)))
                       (list lbl
                             (lambda () (egaf-ncm-api-set-speed cl app sp))
                             :icon (if (< (abs (- cur-sp sp)) 0.03) 'check 'sliders))))
                   speeds)
           (list 'separator)
           (mapcar (lambda (opt)
                     (let ((preset (car opt))
                           (lbl (cadr opt)))
                       (list lbl
                             (lambda () (egaf-ncm-api-set-eq cl app preset))
                             :icon (if (eq cur-eq preset) 'check 'sliders))))
                   eqs)
           (list 'separator
                 (list "定时关闭：15 分钟"
                       (lambda () (egaf-ncm-api-set-sleep cl app 15))
                       :icon (if (equal sleep-mins 15) 'check 'clock))
                 (list "定时关闭：30 分钟"
                       (lambda () (egaf-ncm-api-set-sleep cl app 30))
                       :icon (if (equal sleep-mins 30) 'check 'clock))
                 (list "定时关闭：60 分钟"
                       (lambda () (egaf-ncm-api-set-sleep cl app 60))
                       :icon (if (equal sleep-mins 60) 'check 'clock))
                 (list "播完当前曲目暂停"
                       (lambda () (egaf-ncm-api-set-sleep cl app 'after-track))
                       :icon (if (eq sleep 'after-track) 'check 'pause)))
           (when sleep
             (list (list "取消定时关闭"
                         (lambda () (egaf-ncm-api-set-sleep cl app nil))
                         :icon 'close :danger t))))))
    (egaf-ui-popup-menu app ev items)))

(defun egaf-ncm-ui--speed-label (speed sleep &optional eq-preset)
  "Return compact badge label for current SPEED, SLEEP timer, and EQ-PRESET."
  (let* ((sp (float (or speed 1.0)))
         (sp-mod (> (abs (- sp 1.0)) 0.02))
         (eq-mod (and eq-preset (not (eq eq-preset 'flat)))))
    (cond
     ((eq sleep 'after-track) "播完停")
     ((and (listp sleep) (plist-get sleep :mins))
      (let* ((until (plist-get sleep :until))
             (rem (max 1 (ceiling (/ (max 0.0 (- (or until (float-time)) (float-time))) 60.0)))))
        (format "%dm" rem)))
     (sp-mod (format "%.3gx" sp))
     (eq-mod (egaf-ncm-api-eq-label eq-preset))
     (t "音效"))))

;;;; Left Sidebar (`egaf-ui-sidebar-nav`)

(defun egaf-ncm-ui--render-sidebar (app st vw)
  "Render responsive left sidebar: 204px desktop, 60px tablet, hidden <540px."
  (let* ((nav (egaf-get app :nav))
         (compact (< vw 900.0))
         (my-pls (egaf-get app :my-playlists))
         (rec-pls (egaf-get app :playlists))
         (dls (egaf-get app :downloads))
         (liked-ids (egaf-get app :liked-ids))
         (created-pls (cl-remove-if (lambda (p) (plist-get p :sub)) my-pls))
         (sub-pls (cl-remove-if-not (lambda (p) (plist-get p :sub)) my-pls))
         (fallback-pls (unless (consp my-pls) (cl-subseq rec-pls 0 (min 6 (length rec-pls)))))
         (brand
          (egaf-hstack :gap 9.0 :align 'center :cursor 'hand
                       :on-click (lambda (_e) (egaf-ncm-ui--select-nav app 'home))
            (egaf-box :width 28.0 :height 28.0 :radius 999.0 :flex-shrink 0.0
                      :bg (egaf-ncm-ui--pill-bg st)
                      :align 'center :justify 'center
              (egaf-icon 'music :size 15.0 :color (egaf-ncm-ui--accent-fg st)))
            (unless compact
              (egaf-text "网易云音乐" :size 16.0 :weight 'bold
                         :color (egaf-style-get st :text) :ellipsis nil))))
         (create-btn
          (egaf-ui-icon-button
           'plus :id 'ncm-create-pl-btn :size 20.0 :variant 'ghost :style st
           :tooltip "新建歌单"
           :on-click (lambda (_e)
                       (egaf-set app :create-pl-open t)
                       (egaf-focus app 'ncm-create-pl-input))))
         (groups
          (list
           (list :items
                 '((home     "推荐" :icon home)
                   (featured "精选" :icon music)
                   (podcast  "播客" :icon radio)
                   (fm       "漫游" :icon infinity)))
           (list :title "我的"
                 :items
                 (list '(daily "每日推荐" :icon sparkles)
                       (list 'liked "我喜欢的音乐" :icon 'heart
                             :badge (when (consp liked-ids) (length liked-ids)))
                       '(collections "我的收藏" :icon star)
                       '(rank "听歌排行" :icon flame)
                       '(recent "最近播放" :icon clock)
                       (list 'downloads "本地与下载" :icon 'download
                             :badge (when (consp dls) (length dls)))
                       '(settings "偏好设置" :icon settings)))
           (when (or (consp created-pls) (egaf-get app :account))
             (list :title (format "创建的歌单 %d" (length created-pls))
                   :right create-btn
                   :items
                   (mapcar (lambda (p)
                             (list (cons 'pl (plist-get p :id))
                                   (or (plist-get p :name) "歌单")
                                   :thumb (or (plist-get p :cover-sm)
                                              (plist-get p :cover))))
                           (cl-subseq created-pls 0 (min 10 (length created-pls))))))
           (when (consp sub-pls)
             (list :title (format "收藏的歌单 %d" (length sub-pls))
                   :right (unless (or (consp created-pls) (egaf-get app :account))
                            create-btn)
                   :items
                   (mapcar (lambda (p)
                             (list (cons 'pl (plist-get p :id))
                                   (or (plist-get p :name) "歌单")
                                   :thumb (or (plist-get p :cover-sm)
                                              (plist-get p :cover))))
                           (cl-subseq sub-pls 0 (min 10 (length sub-pls))))))
           (when (consp fallback-pls)
             (list :title "推荐歌单"
                   :right create-btn
                   :items
                   (mapcar (lambda (p)
                             (list (cons 'pl (plist-get p :id))
                                   (or (plist-get p :name) "歌单")
                                   :thumb (or (plist-get p :cover-sm)
                                              (plist-get p :cover))))
                           fallback-pls))))))
    (egaf-ui-sidebar-nav
     :key 'ncm-sidebar :id 'ncm-sidebar
     :style st :width 204.0 :compact-below (when compact t) :hide-below nil
     :bg (egaf-style-get st :surface)
     :border-color (egaf-style-get st :border-subtle)
     :active-bg (egaf-ncm-ui--pill-bg st)
     :active-color (egaf-ncm-ui--accent-fg st)
     :brand brand
     :value (if (eq nav 'detail)
                (let ((det (egaf-get app :detail)))
                  (if (and det (eq (plist-get det :kind) 'playlist))
                      (cons 'pl (plist-get det :id))
                    nav))
              nav)
     :on-change (lambda (target) (egaf-ncm-ui--select-nav app target))
     :groups (delq nil groups))))

(egaf-defcomponent egaf-ncm-ui--sidebar (&key st compact)
  "Isolated left navigation rail cached across content switches and resizes."
  (egaf-ncm-ui--render-sidebar (egaf-use-app) st (if compact 700.0 1200.0)))

;;;; Top Header Bar

(defun egaf-ncm-ui--render-header (app st cw &optional mobile-p)
  "Render responsive top bar adapting across mobile, tablet, and desktop."
  (let* ((tight (or mobile-p (< cw 480.0)))
         (compact (< cw 700.0))
         (hist (egaf-get app :history))
         (fwd (egaf-get app :forward-history))
         (acct (egaf-get app :account))
         (nav (egaf-get app :nav))
         (in-settings-p (eq nav 'settings))
         (theme (egaf-get app :theme))
         (font-preset (egaf-get app :font-preset 'wenkai))
         (cl (egaf-ncm-ui--client app)))
    (egaf-hstack
     :key 'ncm-header :id 'ncm-header
     :width 'fill :height (if tight 50.0 56.0) :flex-shrink 0.0
     :padding (cond (tight '(0 10)) (compact '(0 14)) (t '(0 28)))
     :gap (if tight 6.0 12.0) :align 'center :justify 'between
     ;; Left: Mobile drawer or Back/Forward + elastic search bar + desktop refresh
     (egaf-hstack :gap (if tight 6.0 8.0) :align 'center :flex 1.0 :overflow 'hidden
       (if (and mobile-p (not (memq (egaf-get app :nav) '(detail search))))
           (egaf-box :id 'ncm-mobile-menu-btn
                     :width 32.0 :height 32.0 :radius 8.0 :flex-shrink 0.0
                     :align 'center :justify 'center
                     :bg (egaf-style-get st :surface-elevated)
                     :border (egaf-style-get st :border) :border-width 1.0
                     :cursor 'hand :tooltip "打开歌单与导航"
                     :hover-style (list :bg (egaf-style-get st :surface-hover))
                     :on-click (lambda (_e) (egaf-update app :mobile-nav-open #'not))
             (egaf-icon 'menu :size 14.0 :color (egaf-style-get st :text-secondary)))
         (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
           (egaf-box :id 'ncm-back-btn
                     :width 30.0 :height 30.0 :radius 8.0 :flex-shrink 0.0
                     :align 'center :justify 'center
                     :bg (if (consp hist) (egaf-style-get st :surface-elevated) nil)
                     :border (egaf-style-get st :border) :border-width 1.0
                     :cursor (if (consp hist) 'hand 'default)
                     :opacity (if (consp hist) 1.0 0.45)
                     :tooltip "后退"
                     :on-click (lambda (_e) (egaf-ncm-ui--go-back app))
             (egaf-icon 'chevron-left :size 12.5 :color (egaf-style-get st :text-secondary)))
           (when (>= cw 400.0)
             (egaf-box :id 'ncm-forward-btn
                       :width 30.0 :height 30.0 :radius 8.0 :flex-shrink 0.0
                       :align 'center :justify 'center
                       :bg (if (consp fwd) (egaf-style-get st :surface-elevated) nil)
                       :border (egaf-style-get st :border) :border-width 1.0
                       :cursor (if (consp fwd) 'hand 'default)
                       :opacity (if (consp fwd) 1.0 0.45)
                       :tooltip "前进"
                       :on-click (lambda (_e) (egaf-ncm-ui--go-forward app))
               (egaf-icon 'chevron-right :size 12.5 :color (egaf-style-get st :text-secondary))))))
       (egaf-ui-search-bar
        :key 'ncm-search :id 'ncm-search :input-id 'ncm-search-input
        :bind :search-draft
        :placeholder (if tight "搜索歌曲/歌手" "搜索歌曲、歌手、专辑、歌单")
        :keycap nil :height (if tight 32.0 34.0) :radius 16.0
        :flex (when compact 1.0)
        :width (unless compact 272.0) :style st
        :on-focus (lambda (_e)
                    (when (timerp (egaf-ncm-client-blur-timer cl))
                      (ignore-errors (cancel-timer (egaf-ncm-client-blur-timer cl)))
                      (setf (egaf-ncm-client-blur-timer cl) nil))
                    (egaf-set app :search-popover-open t))
        :on-blur (lambda (_e)
                   (egaf-ncm-ui--schedule-search-blur app))
        :on-change (lambda (v)
                     (egaf-set app :search-popover-open t)
                     (egaf-ncm-api-suggest cl app v))
        :on-submit (lambda (q) (egaf-ncm-ui--run-search app q)))
       (unless compact
         (egaf-ui-icon-button
          'refresh :id 'ncm-refresh-btn :size 32.0 :variant 'ghost :style st
          :tooltip "刷新推荐与状态 (g)"
          :on-click (lambda (_e)
                      (egaf-ncm-api-clear-cache cl)
                      (egaf-ncm-api-notify app "正在刷新网易云数据…" 'info 1.6)
                      (egaf-ncm-api-load-home cl app)))))
     ;; Right: Batch download badge + Account profile / Login + Theme switcher
     (egaf-hstack :gap (if tight 4.0 8.0) :align 'center :flex-shrink 0.0
       (when-let* ((dp (egaf-get app :download-progress)))
         (let ((acc (egaf-ncm-ui--accent st)))
           (egaf-hstack :id 'ncm-dl-progress-pill
                        :padding '(3 8) :gap 5.0 :radius 999.0 :align 'center :flex-shrink 0.0
                        :bg (egaf-style-get st :accent-soft)
                        :border acc :border-width 0.8
             (egaf-icon 'download :size 11.0 :color acc)
             (egaf-text (format "下载中 %d/%d"
                                (1+ (or (plist-get dp :done) 0))
                                (max 1 (or (plist-get dp :total) 1)))
                        :size 10.5 :font "tabular" :weight 'medium
                        :color acc :ellipsis nil))))
       (egaf-hstack
        :id 'ncm-account-btn :gap 8.0 :align 'center
        :padding (if compact '(2 2) '(4 10 4 4))
        :radius 999.0 :cursor 'hand :flex-shrink 0.0
        :hover-style (list :bg (egaf-style-get st :surface-hover))
        :active-style (list :bg (egaf-style-get st :surface-active))
        :on-click (lambda (ev)
                    (let ((ml-on (bound-and-true-p egaf-ncm-mode-line-mode)))
                      (if acct
                          (egaf-ui-popup-menu
                           app ev
                           (list (list (format "%s%s"
                                               (plist-get acct :nickname)
                                               (if (plist-get acct :vip) " (SVIP)" ""))
                                       #'ignore :icon 'user)
                                 'separator
                                 (list "听歌排行"
                                       (lambda () (egaf-ncm-ui--select-nav app 'rank))
                                       :icon 'flame)
                                 (list "外观与偏好设置"
                                       (lambda () (egaf-ncm-ui--select-nav app 'settings))
                                       :icon 'settings :shortcut ",")
                                 (list "Mode-Line 状态与歌词"
                                       (lambda ()
                                         (egaf-ncm-mode-line-mode (if ml-on -1 1)))
                                       :icon (if ml-on 'check 'music))
                                 'separator
                                 (list "刷新个人歌单与红心"
                                       (lambda ()
                                         (egaf-ncm-api-clear-cache cl)
                                         (egaf-ncm-api-notify app "正在同步个人数据…" 'info 1.6)
                                         (egaf-ncm-api-load-home cl app))
                                       :icon 'refresh)
                                 (list "切换账号 / 重新登录"
                                       (lambda () (egaf-ncm-ui--open-login app 'sms))
                                       :icon 'lock)
                                 (list "退出登录"
                                       (lambda ()
                                         (egaf-ui-confirm
                                          app
                                          :title "确定退出当前网易云账号？"
                                          :subtitle "退出后将清除本机保存的 Cookie 登录态，可随时重新扫码或短信登录。"
                                          :confirm-label "退出登录"
                                          :cancel-label "取消"
                                          :danger t
                                          :on-confirm (lambda () (egaf-ncm-api-logout cl app))))
                                       :icon 'close :danger t)))
                        (egaf-ncm-ui--open-login app 'sms))))
        (egaf-ui-avatar (and acct (plist-get acct :avatar))
                     :size 28.0 :style st
                     :fallback-text (if acct
                                        (egaf-ncm-ui--initial-char
                                         (plist-get acct :nickname) "云")
                                      "云")
                     :bg (egaf-ncm-ui--pill-bg st)
                     :fg (egaf-ncm-ui--accent-fg st))
        (unless compact
          (egaf-text (if acct (plist-get acct :nickname) "登录")
                     :size 12.5 :weight 'medium
                     :color (egaf-style-get st :text) :ellipsis nil))
        (when (and (not compact) acct (plist-get acct :vip))
          (let ((em-p (eq (egaf-style-get st :palette) 'emacs)))
            (egaf-box :padding '(2 6) :radius 999.0 :flex-shrink 0.0
                      :bg (if em-p (egaf-style-get st :warning-soft) "#1C1917")
                      :border (when em-p (egaf-style-get st :border))
                      :border-width (if em-p 1.0 0.0)
              (egaf-text "SVIP" :size 9.5 :weight 'bold
                         :color (if em-p (egaf-style-get st :warning) "#F5D08A")
                         :ellipsis nil)))))
       (egaf-ui-appearance-button
        :app app :id 'ncm-appearance-btn
        :compact compact :radius 8.0 :style st
        :themes egaf-ncm-ui--themes
        :current-theme theme
        :apply-theme (lambda (th) (egaf-ncm-ui-apply-style app th nil))
        :presets (or (and (boundp 'egaf-ncm-font-presets) egaf-ncm-font-presets)
                     egaf-typography-presets)
        :current-typography font-preset
        :apply-typography (lambda (fp) (egaf-ncm-ui-apply-style app nil fp))
        :on-font-select (lambda (_pid lbl)
                          (egaf-ncm-api-notify
                           app (format "已切换字体：%s" lbl) 'info 1.8))
        :on-open-settings (lambda () (egaf-ncm-ui-toggle-settings app)))
       (let ((th-ico (egaf-theme-icon theme st))
             (th-lbl (egaf-theme-label theme)))
         (if compact
             (egaf-ui-icon-button
              th-ico :id 'ncm-theme-btn :size 28.0 :variant 'ghost :style st
              :tooltip (format "切换主题：%s (t)" th-lbl)
              :on-click (lambda (_e)
                          (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                                        ('netease-light 'netease-dark)
                                        ('netease-dark  'emacs)
                                        (_              'netease-light))))
                            (egaf-ncm-ui-apply-style app next nil))))
           (egaf-ui-button
            th-lbl
            :id 'ncm-theme-btn :icon th-ico :variant 'ghost :size 'xs :style st
            :tooltip "切换主题：原生 / 浅色 / 深色 (t)"
            :on-click (lambda (_e)
                        (let ((next (pcase (egaf-untracked (egaf-get app :theme))
                                       ('netease-light 'netease-dark)
                                       ('netease-dark  'emacs)
                                       (_              'netease-light))))
                          (egaf-ncm-ui-apply-style app next nil))))))
       (egaf-ui-icon-button
        'settings :id 'ncm-settings-btn
        :size 28.0 :radius 8.0 :style st
        :variant (if in-settings-p 'secondary 'ghost)
        :active in-settings-p
        :tooltip "偏好设置 (,)"
        :on-click (lambda (_e) (egaf-ncm-ui-toggle-settings app)))))))

(egaf-defcomponent egaf-ncm-ui--header (&key st cw mobile-p)
  "Isolated top bar avoiding re-render & layout on sibling content switches."
  (egaf-ncm-ui--render-header (egaf-use-app) st cw mobile-p))

(egaf-defcomponent egaf-ncm-ui--dom-bg ()
  "Isolated background Text-DOM collection descriptors (`queue' & `my-playlists')."
  (apply #'egaf-box
         :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
         (egaf-ncm-dom-background-nodes (egaf-use-app))))

;;;; Home View (`推荐' — 1:1 with `ncm-ref-01-home.png')

(defun egaf-ncm-ui--render-mood-art (glow)
  "Draw the atmospheric full-moon + pine silhouette vector for the mood card."
  (egaf-vector
   :width 'fill :height 118.0 :view-box '(0 0 220 120)
   :render
   (lambda (_w _h)
     (list
      (list :circle :cx 110.0 :cy 64.0 :r 42.0 :fill (egaf-color-alpha glow 0.14))
      (list :circle :cx 110.0 :cy 64.0 :r 31.0 :fill (egaf-color-alpha glow 0.30))
      (list :circle :cx 110.0 :cy 64.0 :r 24.0 :fill glow)
      (list :circle :cx 102.0 :cy 58.0 :r 5.0  :fill (egaf-color-alpha "#000000" 0.08))
      (list :circle :cx 119.0 :cy 70.0 :r 7.0  :fill (egaf-color-alpha "#000000" 0.06))
      ;; Foreground dark pine ridge silhouette
      (list :polyline
            :points '((0 120) (26 98) (42 108) (64 88) (78 102) (95 84)
                      (108 98) (124 82) (140 100) (158 86) (178 104) (200 92) (220 120))
            :stroke "#0A0C12" :line-width 1.5 :fill-under "#0A0C12")))))

(egaf-defcomponent egaf-ncm-ui--banner-carousel (&key app banners b-idx cur-b
                                                          playlists cl bento-h bento-ar arrow-top)
  "Hero banner carousel with hover-revealed prev/next arrows that stay visible."
  (let* ((hov-sig (egaf-use-signal :hov nil))
         (is-hov (egaf-sig-get hov-sig))
         (atop (float (or arrow-top (if bento-h 66.0 48.0))))
         (on-hov (lambda (ev)
                   (let ((enter (eq (plist-get ev :type) 'hover-enter)))
                     (unless (eq enter (egaf-sig-peek hov-sig))
                       (egaf-sig-set hov-sig enter))))))
    (egaf-zstack
     :key 'home-banner :id 'ncm-home-banner
     :width 'fill :height bento-h :aspect-ratio bento-ar
     :radius 12.0 :overflow 'hidden
     :bg '(:linear 135 "#2B3242" "#1A1E29")
     :cursor 'hand
     :on-hover on-hov
     :on-click (lambda (_e)
                 (when cur-b
                   (let ((tid (plist-get cur-b :target-id))
                         (tt (plist-get cur-b :target-type)))
                     (cond
                      ((and (equal tt 1) (numberp tid) (> tid 0))
                       (egaf-ncm-api-play-query cl app tid))
                      ((and (equal tt 10) (numberp tid) (> tid 0))
                       (egaf-ncm-ui--open-album
                        app (list :id tid :name (or (plist-get cur-b :title) "精选专辑")
                                  :cover (plist-get cur-b :image))))
                      ((and (equal tt 1000) (numberp tid) (> tid 0))
                       (egaf-ncm-ui--open-playlist
                        app (list :id tid :name (or (plist-get cur-b :title) "精选歌单")
                                  :cover (plist-get cur-b :image))))
                      ((consp playlists)
                       (egaf-ncm-ui--open-playlist app (car playlists)))))))
     (if (and cur-b (plist-get cur-b :image))
         (egaf-image (plist-get cur-b :image)
                     :width 'fill :height (or bento-h 'fill)
                     :aspect-ratio bento-ar :fit 'cover
                     :radius 12.0 :fallback-bg "#232836" :fallback-icon 'music)
       (egaf-vstack :width 'fill :height (or bento-h 148.0) :padding 20.0 :justify 'center :gap 6.0
                    :bg '(:linear 135 "#3D2A37" "#1E263A")
         (egaf-text (or (and cur-b (plist-get cur-b :title)) "网易云音乐 · 精选推荐")
                    :size 20.0 :weight 'bold :color "#ffffff" :ellipsis t)
         (egaf-text "实时接入网易云榜单、歌单与无损播放"
                    :size 12.5 :color "#ffffffbb" :ellipsis t)))
     ;; Bottom subtle scrim + pagination dots + category tag
     (egaf-box :position 'absolute :left 0.0 :bottom 0.0 :width 'fill :height 44.0
               :bg '(:linear 180 "#00000000" "#00000077"))
     (egaf-hstack :position 'absolute :left 12.0 :bottom 11.0 :gap 6.0 :align 'center
       (cl-loop for i from 0 below (max 1 (length banners))
                collect
                (let ((idx i)
                      (act (= i b-idx)))
                  (egaf-box :key (format "bdot-%d" i)
                            :width (if act 16.0 6.0) :height 6.0 :radius 999.0
                            :bg (if act "#ffffff" "#ffffff66")
                            :cursor 'hand
                            :on-click (lambda (ev)
                                        (egaf-stop-propagation ev)
                                        (egaf-set app :banner-idx idx))))))
     (when (and cur-b (plist-get cur-b :tag))
       (egaf-box :position 'absolute :right 10.0 :bottom 9.0
                 :padding '(2 8) :radius 4.0 :bg "#ffffffdd"
         (egaf-text (plist-get cur-b :tag) :size 10.0 :weight 'bold
                    :color "#22262E" :ellipsis nil)))
     ;; Hover-revealed carousel arrows (stay visible via ancestor `hovered-keys')
     (when (> (length banners) 1)
       (egaf-box :id 'ncm-banner-prev :position 'absolute :left 8.0
                 :top atop
                 :width 28.0 :height 28.0 :radius 999.0
                 :bg "#00000066" :opacity (if is-hov 0.88 0.0)
                 :hover-style '(:bg "#00000099" :opacity 1.0)
                 :active-style '(:bg "#000000bb")
                 :align 'center :justify 'center :cursor 'hand
                 :on-click (lambda (ev)
                             (egaf-stop-propagation ev)
                             (egaf-set app :banner-idx
                                       (mod (1- b-idx) (length banners))))
         (egaf-icon 'chevron-left :size 12.0 :color "#ffffff")))
     (when (> (length banners) 1)
       (egaf-box :id 'ncm-banner-next :position 'absolute :right 8.0
                 :top atop
                 :width 28.0 :height 28.0 :radius 999.0
                 :bg "#00000066" :opacity (if is-hov 0.88 0.0)
                 :hover-style '(:bg "#00000099" :opacity 1.0)
                 :active-style '(:bg "#000000bb")
                 :align 'center :justify 'center :cursor 'hand
                 :on-click (lambda (ev)
                             (egaf-stop-propagation ev)
                             (egaf-set app :banner-idx
                                       (mod (1+ b-idx) (length banners))))
         (egaf-icon 'chevron-right :size 12.0 :color "#ffffff"))))))

(defun egaf-ncm-ui--render-home-bento (app st cw)
  "Render the 3-column top hero bento row on Home (`推荐')."
  (let* ((raw-banners (egaf-get app :banners))
         (banners (cl-subseq raw-banners 0 (min 8 (length raw-banners))))
         (b-idx (mod (or (egaf-get app :banner-idx) 0) (max 1 (length banners))))
         (cur-b (nth b-idx banners))
         (playlists (egaf-get app :playlists))
         (queue (egaf-get app :queue))
         (downloads (egaf-get app :downloads))
         (mood-idx (mod (or (egaf-get app :mood-idx) 0) (length egaf-ncm-ui--moods)))
         (mood (nth mood-idx egaf-ncm-ui--moods))
         (cl (egaf-ncm-ui--client app))
         (quick-tiles
          (let ((src (append (cl-subseq playlists 0 (min 4 (length playlists)))
                             (cl-subseq queue 0 (min 4 (length queue))))))
            (cl-subseq src 0 (min 4 (length src)))))
         (cols (cond ((>= cw 960.0) '((:fr 1.62) (:fr 1.52) (:fr 0.72)))
                     ((>= cw 640.0) '((:fr 1.28) (:fr 1.0)))
                     (t             '((:fr 1)))))
         (bento-h (if (< cw 640.0) nil 164.0))
         (bento-ar (when (< cw 640.0) 2.571))
         (arrow-top (max 20.0 (- (* 0.5 (or bento-h
                                            (/ (max 200.0 (- cw 24.0))
                                               (or bento-ar 2.571))))
                                 14.0)))
         (banner-card
          (egaf-ncm-ui--banner-carousel
           :key 'home-banner-comp :app app :banners banners :b-idx b-idx
           :cur-b cur-b :playlists playlists :cl cl
           :bento-h bento-h :bento-ar bento-ar :arrow-top arrow-top))
         (quick-card
          (egaf-vstack
           :key 'home-quick :width 'fill :height 164.0 :radius 12.0 :overflow 'hidden
           :padding '(12 14) :gap 10.0 :justify 'between
           :bg (egaf-style-get st :surface-elevated)
           :border (egaf-style-get st :border-subtle) :border-width 1.0
           (egaf-hstack :width 'fill :align 'center :justify 'between
             (egaf-hstack :gap 4.0 :align 'center :overflow 'hidden :flex 1.0
               (egaf-text (egaf-ncm-ui--greeting) :size 14.5 :weight 'bold
                          :color (egaf-style-get st :text) :ellipsis nil)
               (egaf-text "猜你最近喜欢听" :size 12.0
                          :color (egaf-style-get st :text-muted) :ellipsis t))
             (egaf-text (if (consp downloads) (format "本地 %d 首无损" (length downloads)) "常听")
                        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis nil
                        :cursor 'hand
                        :on-click (lambda (_e) (egaf-ncm-ui--select-nav app 'downloads))))
           (egaf-grid :cols '((:fr 1) (:fr 1) (:fr 1) (:fr 1)) :gap 10.0 :width 'fill
             (cl-loop for item in quick-tiles
                      for qi from 0
                      collect
                      (let ((it item)
                            (is-pl (plist-get item :play-count)))
                        (egaf-zstack
                         :key (format "qt-%d" qi) :width 'fill :height 100.0
                         :dom-item (list :collection (if is-pl 'home-playlists 'home-new-songs)
                                         :item-id (plist-get it :id)
                                         :index qi
                                         :object it)
                         :radius 8.0 :overflow 'hidden
                         :bg (egaf-style-get st :surface-2)
                         :cursor 'hand
                         :on-click (lambda (_e)
                                     (if is-pl
                                         (egaf-ncm-ui--open-playlist app it)
                                       (egaf-ncm-api-play-songs cl app (list it) 0)))
                         (egaf-image (or (plist-get it :cover) "")
                                     :width 'fill :height 'fill :radius 8.0 :fit 'cover
                                     :fallback-bg (egaf-style-get st :surface-2)
                                     :fallback-icon 'music)
                         (egaf-box :position 'absolute :left 0.0 :top 0.0 :width 'fill :height 44.0
                                   :bg '(:linear 180 "#00000088" "#00000000"))
                         (egaf-box :position 'absolute :left 0.0 :bottom 0.0 :width 'fill :height 32.0
                                   :bg '(:linear 180 "#00000000" "#00000088"))
                         (egaf-text (or (plist-get it :name) "")
                                    :position 'absolute :left 6.0 :top 5.0
                                    :width 'fill :padding '(0 10 0 0)
                                    :size 10.0 :weight 'medium :color "#ffffff"
                                    :wrap t :max-lines 2 :line-height 1.22)
                         (egaf-box :position 'absolute :left 5.0 :bottom 5.0
                                   :padding '(1 5) :radius 4.0 :bg "#00000066"
                           (egaf-text (if is-pl "歌单" "无损") :size 9.0
                                      :color "#ffffff" :ellipsis nil))))))))
         (mood-card
          (egaf-zstack
           :key 'home-mood :id 'ncm-mood-card
           :width 'fill :height 164.0 :radius 12.0 :overflow 'hidden
           :bg (list :linear 165 (nth 3 mood) (nth 4 mood))
           :cursor 'hand
           :on-click (lambda (_e)
                       (egaf-ncm-api-play-playlist-id
                        cl app (nth 6 mood) (nth 1 mood)))
           (egaf-vstack :width 'fill :height 164.0 :justify 'between
             (egaf-hstack :width 'fill :padding '(12 12 0 14) :align 'center :justify 'between
               (egaf-text (nth 1 mood) :size 16.0 :weight 'bold :color "#ffffff" :ellipsis nil)
               (egaf-box :id 'ncm-mood-cycle
                         :padding '(3 8) :radius 999.0 :bg "#ffffff22"
                         :cursor 'hand
                         :on-click (lambda (ev)
                                     (egaf-stop-propagation ev)
                                     (egaf-set app :mood-idx (1+ mood-idx)))
                 (egaf-text "选场景 ▾" :size 10.5 :color "#ffffffdd" :ellipsis nil)))
             (egaf-ncm-ui--render-mood-art (nth 5 mood)))
           (egaf-text (nth 2 mood)
                      :position 'absolute :left 14.0 :bottom 10.0
                      :size 10.5 :color "#ffffffaa" :ellipsis t))))
    (egaf-grid
     :key 'home-bento :cols cols :gap 14.0 :width 'fill
     (cond
      ((>= cw 960.0) (list banner-card quick-card mood-card))
      ((>= cw 640.0) (list banner-card quick-card))
      (t             (list banner-card))))))

(defun egaf-ncm-ui--render-home (app st cw)
  "Render the Home (`推荐') view modeled 1:1 on `ncm-ref-01-home.png'."
  (let* ((playlists (egaf-get app :playlists))
         (charts (egaf-get app :charts))
         (new-songs (egaf-get app :new-songs))
         (cl (egaf-ncm-ui--client app))
         (cols (egaf-ncm-ui--cols-for cw 6 155.0))
         (ncols (length cols))
         (pad-h (if (< cw 620.0) 12.0 28.0))
         ;; Build 6 editorial tall cards matching `精选推荐'
         (editorial-items
          (append
           (list
            (list :id 'daily :badge "每日推荐" :title "每日推荐 | 发现今日好歌"
                  :cover (or (and (car new-songs) (plist-get (car new-songs) :cover-lg))
                             (and (car playlists) (plist-get (car playlists) :cover)))
                  :tint (aref egaf-ncm-ui--editorial-tints 0)
                  :action (lambda () (egaf-ncm-ui--select-nav app 'daily))
                  :play (lambda ()
                          (egaf-ncm-api-play-collection-kind cl app 'daily "每日推荐")))
            (list :id 'fm :badge "私人漫游" :title "开启无限音乐漫游"
                  :cover (or (and (nth 1 new-songs) (plist-get (nth 1 new-songs) :cover-lg))
                             (and (nth 1 playlists) (plist-get (nth 1 playlists) :cover)))
                  :tint (aref egaf-ncm-ui--editorial-tints 1)
                  :action (lambda () (egaf-ncm-ui--select-nav app 'fm))
                  :play (lambda ()
                          (egaf-ncm-api-play-collection-kind cl app 'fm "私人漫游 FM"))))
           (cl-loop for ch in (cl-subseq charts 0 (min 4 (length charts)))
                    for ci from 2
                    collect
                    (let ((chart ch))
                      (list :id (plist-get ch :id)
                            :badge (plist-get ch :name)
                            :title (format "%s · %s" (plist-get ch :name) (plist-get ch :freq))
                            :cover (plist-get ch :cover)
                            :tracks (plist-get ch :tracks)
                            :tint (aref egaf-ncm-ui--editorial-tints
                                        (mod ci (length egaf-ncm-ui--editorial-tints)))
                            :action (lambda () (egaf-ncm-ui--open-playlist app chart))
                            :play (lambda ()
                                    (egaf-ncm-api-play-playlist-id
                                     cl app (plist-get chart :id) (plist-get chart :name)))))))))
    (egaf-scroll
     :key 'home-scroll :scroll-id 'ncm-home-scroll
     :width 'fill :flex 1.0 :show-scrollbar t
     :padding (list 4.0 pad-h 24.0 pad-h)
     (egaf-vstack :width 'fill :gap 16.0
       (if (and (egaf-get app :loading) (null playlists))
           (egaf-vstack :width 'fill :gap 18.0
             (egaf-grid :cols (if (>= cw 760.0) '((:fr 1.6) (:fr 1.4)) '((:fr 1))) :gap 14.0 :width 'fill
               (delq nil (list (egaf-ui-skeleton :height 164.0 :radius 12.0 :style st)
                               (when (>= cw 760.0) (egaf-ui-skeleton :height 164.0 :radius 12.0 :style st)))))
             (egaf-ui-skeleton :width 120.0 :height 20.0 :radius 6.0 :style st)
             (egaf-grid :cols cols :gap 14.0 :width 'fill
               (cl-loop for i from 0 below ncols collect
                        (egaf-vstack :key (format "hsk-%d" i) :width 'fill :gap 8.0
                          (egaf-ui-skeleton :width 'fill :height 156.0 :radius 10.0 :style st)
                          (egaf-ui-skeleton :lines 2 :height 12.0 :gap 6.0 :style st)))))
         (list
          ;; Row 1: 3-column hero bento
          (egaf-ncm-ui--render-home-bento app st cw)
          ;; Row 2: 精选推荐 (Tall overlay editorial cards)
          (egaf-vstack :width 'fill :gap 10.0
            (egaf-ui-section-header
             "精选推荐" :style st
             :right (egaf-ui-icon-button
                     'refresh :size 26.0 :variant 'ghost :style st
                     :on-click (lambda (_e)
                                 (egaf-ncm-api-clear-cache cl)
                                 (egaf-ncm-api-notify app "正在刷新推荐…" 'info 1.5)
                                 (egaf-ncm-api-load-home cl app))))
            (egaf-grid
             :key 'home-ed-grid :cols cols :gap 14.0 :width 'fill
             (cl-loop for item in (cl-subseq editorial-items
                                             0 (min ncols (length editorial-items)))
                      for ei from 0
                      collect
                      (let* ((it item)
                             (t3 (plist-get it :tracks))
                             (overlay-node
                              (when (consp t3)
                                (egaf-vstack :position 'absolute :left 0.0 :bottom 0.0
                                             :width 'fill :padding '(8 9) :gap 2.0
                                             :bg '(:linear 180 "#00000000" "#000000aa")
                                  (cl-loop for tr in (cl-subseq t3 0 (min 3 (length t3)))
                                           for ti from 1
                                           collect
                                           (egaf-text (format "%d %s" ti (car tr))
                                                      :size 10.5 :color "#ffffffdd"
                                                      :ellipsis t))))))
                        (egaf-ui-media-card
                         :key (format "ed-%d" ei)
                         :id (intern (format "ncm-ed-card-%d" ei))
                         :style st
                         :caption-mode 'overlay
                         :caption-bg (plist-get it :tint)
                         :image (plist-get it :cover)
                         :aspect-ratio 1.0
                         :caption-height 46.0
                         :top-left-badge (plist-get it :badge)
                         :body-overlay overlay-node
                         :title (plist-get it :title)
                         :show-play-badge t
                         :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (funcall (plist-get it :action)))
                         :on-play (when (plist-get it :play)
                                    (lambda (_e) (funcall (plist-get it :play)))))))))
          ;; Row 3: 推荐歌单 >
          (egaf-vstack :width 'fill :gap 12.0
            (egaf-ui-section-header
             "推荐歌单" :style st
             :on-click (lambda (_e)
                         (egaf-set app :featured-tab 'playlists)
                         (egaf-ncm-ui--push-view app 'featured))
             :right (egaf-ui-icon-button
                     'refresh :size 26.0 :variant 'ghost :style st
                     :on-click (lambda (_e)
                                 (egaf-ncm-api-clear-cache cl)
                                 (egaf-ncm-api-notify app "正在刷新推荐…" 'info 1.5)
                                 (egaf-ncm-api-load-home cl app))))
            (egaf-grid
             :key 'home-pl-grid :cols cols :gap 14.0 :width 'fill
             (cl-loop for pl in (cl-subseq playlists 0 (min (* 2 ncols) (length playlists)))
                      for pi from 0
                      collect
                      (let ((p pl))
                        (egaf-ui-media-card
                         :key (format "pl-%s" (plist-get p :id))
                         :id (intern (format "ncm-pl-card-%d" pi))
                         :style st
                         :caption-mode 'below
                         :image (plist-get p :cover)
                         :aspect-ratio 1.0
                         :top-right-badge (let ((pc (egaf-ncm-api-format-count
                                                     (plist-get p :play-count))))
                                            (unless (string-empty-p pc) (format "▶ %s" pc)))
                         :title (plist-get p :name)
                         :show-play-badge t
                         :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (egaf-ncm-ui--open-playlist app p))
                         :on-play (lambda (_e)
                                    (egaf-ncm-api-play-playlist-id
                                     cl app (plist-get p :id) (plist-get p :name)))))))
           (egaf-box :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
             (when (consp playlists)
               (egaf-dom-node
                :role 'collection :collection 'home-playlists
                :title "推荐歌单 (Recommended Playlists)"
                :items playlists
                :get-id (lambda (p i) (or (plist-get p :id) i))
                :editable nil
                :format-item #'egaf-ncm-dom-format-playlist-item
                :on-activate (lambda (pl _id _idx)
                               (egaf-ncm-ui--open-playlist app pl))))
             (when (consp new-songs)
               (egaf-dom-node
                :role 'collection :collection 'home-new-songs
                :title "推荐新歌 (Recommended Songs)"
                :items new-songs
                :get-id (lambda (s i) (or (plist-get s :id) i))
                :editable nil
                :format-item #'egaf-ncm-dom-format-song
                :on-activate (lambda (_s _id idx)
                               (egaf-ncm-api-play-songs cl app new-songs idx))))))))))))

;;;; Featured View (`精选' — 1:1 with `ncm-ref-02-featured.png')

(defun egaf-ncm-ui--render-featured (app st cw)
  "Render the Featured (`精选') view with tabs, playlists, charts, and artists."
  (let* ((ftab (egaf-get app :featured-tab))
         (playlists (egaf-get app :playlists))
         (new-songs (egaf-get app :new-songs))
         (charts (egaf-get app :charts))
         (artists (egaf-get app :artists))
         (cur-song (egaf-get app :current-song))
         (cur-id (and cur-song (plist-get cur-song :id)))
         (cl (egaf-ncm-ui--client app))
         (pad-h (if (< cw 620.0) 12.0 28.0)))
    (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
      (egaf-box :width 'fill :padding (list 0.0 pad-h 8.0 pad-h)
        (egaf-ui-tabs '((pick "精选") (playlists "歌单广场") (charts "排行榜") (artists "歌手"))
                   :bind :featured-tab :id 'ncm-featured-tabs
                   :on-change (lambda (_v) (egaf-scroll-to app 'ncm-feat-scroll 0.0 nil))
                   :accent (egaf-ncm-ui--accent st) :style st))
      (egaf-scroll
       :key (format "feat-sc-%s" ftab) :scroll-id 'ncm-feat-scroll
       :width 'fill :flex 1.0 :show-scrollbar t
       :padding (list 8.0 pad-h 24.0 pad-h)
       (pcase ftab
         ('playlists
          (egaf-vstack :width 'fill :gap 14.0
            (egaf-ui-section-header "全部推荐歌单" :subtitle (format "%d 个歌单" (length playlists)) :style st)
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 6 155.0) :gap 14.0 :width 'fill
             (cl-loop for pl in playlists for i from 0 collect
                      (let ((p pl))
                        (egaf-ui-media-card
                         :key (format "fpl-%s" (plist-get p :id)) :style st
                         :image (plist-get p :cover) :aspect-ratio 1.0
                         :top-right-badge (let ((pc (egaf-ncm-api-format-count (plist-get p :play-count))))
                                            (unless (string-empty-p pc) (format "▶ %s" pc)))
                         :title (plist-get p :name)
                         :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (egaf-ncm-ui--open-playlist app p))
                         :on-play (lambda (_e)
                                    (egaf-ncm-api-play-playlist-id
                                     cl app (plist-get p :id) (plist-get p :name)))))))))
         ('charts
          (egaf-vstack :width 'fill :gap 14.0
            (egaf-ui-section-header "官方榜单" :subtitle "点击榜单查看完整排行" :style st)
            (egaf-grid
             :cols (if (>= cw 780.0) '((:fr 1) (:fr 1)) '((:fr 1))) :gap 14.0 :width 'fill
             (cl-loop for ch in charts for ci from 0 collect
                      (let ((chart ch))
                        (egaf-hstack
                         :key (format "ch-%s" (plist-get ch :id))
                         :width 'fill :padding 14.0 :gap 14.0 :radius 12.0 :align 'center
                         :bg (egaf-style-get st :surface-elevated)
                         :border (egaf-style-get st :border-subtle) :border-width 1.0
                         :cursor 'hand
                         :hover-style (list :border (egaf-ncm-ui--accent st))
                         :on-click (lambda (_e) (egaf-ncm-ui--open-playlist app chart))
                         (egaf-image (or (plist-get ch :cover) "")
                                     :width 92.0 :height 92.0 :radius 10.0
                                     :fallback-bg (aref egaf-ncm-ui--editorial-tints (mod ci 6))
                                     :fallback-icon 'flame)
                         (egaf-vstack :flex 1.0 :gap 6.0 :overflow 'hidden
                           (egaf-hstack :width 'fill :align 'center :justify 'between
                             (egaf-text (plist-get ch :name) :size 15.0 :weight 'bold
                                        :color (egaf-style-get st :text) :ellipsis t)
                             (egaf-text (plist-get ch :freq) :size 11.0
                                        :color (egaf-style-get st :text-muted) :ellipsis nil))
                           (if (consp (plist-get ch :tracks))
                               (cl-loop for tr in (cl-subseq (plist-get ch :tracks)
                                                             0 (min 3 (length (plist-get ch :tracks))))
                                        for ti from 1
                                        collect
                                        (egaf-text (format "%d. %s - %s" ti (car tr) (cdr tr))
                                                   :size 12.0 :color (egaf-style-get st :text-secondary)
                                                   :ellipsis t))
                             (list
                              (egaf-text (let ((pc (egaf-ncm-api-format-count
                                                    (plist-get ch :play-count))))
                                           (if (string-empty-p pc)
                                               "网易云官方精选榜单"
                                             (format "累计播放 %s" pc)))
                                         :size 12.0 :color (egaf-style-get st :text-secondary)
                                         :ellipsis t)
                              (egaf-text "点击查看完整榜单曲目 →"
                                         :size 11.5 :color (egaf-style-get st :text-muted)
                                         :ellipsis t))))))))))
         ('artists
          (egaf-vstack :width 'fill :gap 14.0
            (egaf-ui-section-header "热门歌手" :subtitle "点击查看歌手热门单曲" :style st)
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 6 135.0) :gap 16.0 :width 'fill
             (cl-loop for a in artists collect
                      (let ((art a))
                        (egaf-vstack
                         :key (format "art-%s" (plist-get a :id))
                         :width 'fill :align 'center :gap 8.0 :padding '(10 6)
                         :radius 10.0 :cursor 'hand
                         :hover-style (list :bg (egaf-style-get st :surface-hover))
                         :on-click (lambda (_e) (egaf-ncm-ui--open-artist app art))
                         (egaf-ui-avatar (plist-get a :cover) :size 96.0 :style st
                                      :fallback-text (egaf-ncm-ui--initial-char
                                                      (plist-get a :name) "歌"))
                         (egaf-text (plist-get a :name) :size 13.0 :weight 'medium
                                    :color (egaf-style-get st :text) :align 'center :ellipsis t)
                         (egaf-text (format "%d 首单曲" (or (plist-get a :music-size) 0))
                                    :size 11.0 :color (egaf-style-get st :text-muted)
                                    :align 'center :ellipsis nil)))))))
         ;; Default `'pick' — 1:1 `ncm-ref-02-featured.png'
         (_
          (let ((off-cols (egaf-ncm-ui--cols-for cw 5 170.0)))
            (egaf-vstack :width 'fill :gap 24.0
              (egaf-vstack :width 'fill :gap 12.0
                (egaf-ui-section-header
                 "官方歌单" :style st
                 :on-click (lambda (_e) (egaf-set app :featured-tab 'playlists)))
                (egaf-grid
                 :cols off-cols :gap 14.0 :width 'fill
                 (cl-loop for pl in (cl-subseq playlists 0 (min (length off-cols) (length playlists)))
                          for oi from 0
                          collect
                          (let ((p pl))
                            (egaf-ui-media-card
                             :key (format "off-%s" (plist-get p :id)) :style st
                             :caption-mode 'overlay
                             :caption-bg (aref egaf-ncm-ui--editorial-tints (mod oi 6))
                             :image (plist-get p :cover) :aspect-ratio 1.0 :caption-height 54.0
                             :top-right-badge (let ((pc (egaf-ncm-api-format-count (plist-get p :play-count))))
                                                (unless (string-empty-p pc) (format "▶ %s" pc)))
                             :title (plist-get p :name)
                             :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                             :on-click (lambda (_e) (egaf-ncm-ui--open-playlist app p))
                             :on-play (lambda (_e)
                                        (egaf-ncm-api-play-playlist-id
                                         cl app (plist-get p :id) (plist-get p :name))))))))
              ;; 最新音乐 > (2-column airy track list matching `ncm-ref-02-featured.png')
              (egaf-vstack :width 'fill :gap 12.0
                (egaf-ui-section-header
                 "最新音乐" :style st
                 :right (egaf-ui-button "播放全部" :icon 'play :variant 'accent-soft :size 'xs :style st
                                     :on-click (lambda (_e)
                                                 (egaf-ncm-api-play-songs cl app new-songs 0))))
                (egaf-grid
                 :cols (if (>= cw 680.0) '((:fr 1) (:fr 1)) '((:fr 1))) :gap 10.0 :width 'fill
                 (cl-loop for s in (cl-subseq new-songs 0 (min 10 (length new-songs)))
                          for si from 0
                          collect
                          (let* ((idx si)
                                 (is-cur (equal cur-id (plist-get s :id))))
                            (egaf-hstack
                             :key (format "ns-%s" (plist-get s :id))
                             :width 'fill :height 68.0 :padding '(6 10) :gap 12.0
                             :radius 10.0 :align 'center :cursor 'hand
                             :hover-style (list :bg (egaf-style-get st :surface-elevated))
                             :on-click (lambda (_e)
                                         (egaf-ncm-api-play-songs cl app new-songs idx))
                             (egaf-image (or (plist-get s :cover) "")
                                         :width 54.0 :height 54.0 :radius 8.0
                                         :fallback-bg (egaf-style-get st :surface-2)
                                         :fallback-icon 'music)
                             (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
                               (egaf-text (plist-get s :name) :size 13.5 :weight 'medium
                                          :color (if is-cur (egaf-ncm-ui--accent st)
                                                   (egaf-style-get st :text))
                                          :ellipsis t)
                               (egaf-hstack :gap 5.0 :align 'center :overflow 'hidden
                                 (egaf-ncm-ui--micro-tag
                                  (egaf-ncm-ui--quality-tag (plist-get s :level))
                                  (or (egaf-style-get st :warning) "#D49A2A"))
                                 (when (plist-get s :origin)
                                   (egaf-ncm-ui--micro-tag "原唱" (egaf-ncm-ui--accent st)))
                                 (egaf-text (plist-get s :artist) :size 11.5
                                            :color (egaf-style-get st :text-muted)
                                            :ellipsis t))))))))))))))))

;;;; Podcast View (`播客' — 1:1 with `ncm-ref-03-podcast.png')

(defconst egaf-ncm-ui--pod-dial-ticks
  (cl-loop for x from 10 to 290 by 8
           collect (list :line :x1 (float x) :y1 6.0 :x2 (float x) :y2 13.0
                         :stroke "#ffffff55" :line-width 1.0))
  "Pre-allocated static FM tuner dial tick marks.")

(defun egaf-ncm-ui--render-podcast (app st cw)
  "Render the Podcast (`播客') view with FM tuner, top picks, and categories."
  (let* ((podcasts (egaf-get app :podcasts))
         (real-cats (let ((seen nil))
                      (dolist (p podcasts)
                        (let ((c (plist-get p :category)))
                          (when (and (stringp c) (not (string-empty-p c))
                                     (not (member c seen)))
                            (push c seen))))
                      (let ((ordered (nreverse seen)))
                        (cons "全部" (cl-subseq ordered 0 (min 8 (length ordered)))))))
         (cats (if (> (length real-cats) 1) real-cats egaf-ncm-ui--podcast-cats))
         (raw-cat (or (egaf-get app :podcast-cat) "全部"))
         (cat (if (member raw-cat cats) raw-cat "全部"))
         (filtered (if (string= cat "全部")
                       podcasts
                     (cl-remove-if-not
                      (lambda (p) (string= cat (or (plist-get p :category) "")))
                      podcasts)))
         (fm-idx (mod (or (egaf-get app :pod-fm-idx) 1) (length egaf-ncm-ui--pod-fm-channels)))
         (hero-pod (or (nth fm-idx podcasts) (car podcasts)))
         (needle-x (pcase fm-idx (0 52.0) (2 248.0) (_ 150.0)))
         (pad-h (if (< cw 620.0) 12.0 28.0)))
    (egaf-scroll
     :key 'pod-scroll :scroll-id 'ncm-pod-scroll
     :width 'fill :flex 1.0 :show-scrollbar t
     :padding (list 6.0 pad-h 24.0 pad-h)
     (egaf-vstack :width 'fill :gap 18.0
       ;; Top 2-column hero: Deep slate-indigo 随心听FM + 高分必听 今日最热
       (egaf-grid
        :cols (if (>= cw 820.0) '((:fr 1.0) (:fr 1.38)) '((:fr 1))) :gap 14.0 :width 'fill
        (list
         (egaf-vstack
          :key 'pod-fm-hero :width 'fill :height 186.0 :radius 12.0 :padding '(14 16)
          :justify 'between :overflow 'hidden
          :bg '(:linear 135 "#263042" "#18202E")
          :cursor 'hand
          :on-click (lambda (_e)
                      (when hero-pod (egaf-ncm-ui--open-podcast app hero-pod)))
          (egaf-hstack :width 'fill :gap 10.0 :align 'center
            (egaf-divider :color "#ffffff44" :flex 1.0)
            (egaf-text "随心听 FM" :size 11.0 :weight 'medium :color "#ffffffdd" :ellipsis nil)
            (egaf-divider :color "#ffffff44" :flex 1.0))
          (egaf-hstack :width 'fill :gap 14.0 :align 'center
            (egaf-image (or (and hero-pod (plist-get hero-pod :cover)) "")
                        :width 78.0 :height 78.0 :radius 10.0
                        :fallback-bg "#334155" :fallback-icon 'radio)
            (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
              (egaf-text (or (and hero-pod (plist-get hero-pod :name)) "声音来信 · 深夜陪伴")
                         :size 14.5 :weight 'bold :color "#ffffff" :wrap t :max-lines 2)
              (egaf-text (if hero-pod
                             (format "播主：%s · %s次播放"
                                     (plist-get hero-pod :dj)
                                     (egaf-ncm-api-format-count (plist-get hero-pod :play-count)))
                           "精选情感与故事电台")
                         :size 11.5 :color "#ffffffcc" :ellipsis t)))
          ;; Interactive tuner dial strip
          (egaf-vstack :width 'fill :gap 4.0
            (egaf-hstack :width 'fill :justify 'around :align 'center
              (cl-loop for ch-name in egaf-ncm-ui--pod-fm-channels
                       for ci from 0
                       collect
                       (let ((idx ci)
                             (act (= ci fm-idx)))
                         (egaf-box :key (format "pfm-%d" ci)
                                   :id (intern (format "ncm-pod-fm-ch-%d" ci))
                                   :padding '(2 8) :radius 999.0 :cursor 'hand
                                   :bg (when act "#ffffff22")
                                   :hover-style '(:bg "#ffffff30")
                                   :on-click (lambda (ev)
                                               (egaf-stop-propagation ev)
                                               (egaf-set app :pod-fm-idx idx))
                           (egaf-text ch-name
                                      :size (if act 12.5 11.5)
                                      :weight (if act 'bold 'normal)
                                      :color (if act "#ffffff" "#ffffffaa")
                                      :ellipsis nil)))))
            (egaf-vector
             :width 'fill :height 14.0 :view-box '(0 0 300 14)
             :render
             (lambda (_w _h)
               (append
                egaf-ncm-ui--pod-dial-ticks
                (list (list :line :x1 needle-x :y1 0.0 :x2 needle-x :y2 14.0
                            :stroke "#ffffff" :line-width 2.5)))))))
         (let* ((side-by-side (>= cw 820.0))
                (n-hot (cond (side-by-side 5)
                             ((>= cw 480.0) 4)
                             (t 3))))
           (egaf-vstack
            :key 'pod-hot-hero :id 'ncm-pod-hot-hero :width 'fill
            :height (when side-by-side 186.0)
            :overflow (when side-by-side 'hidden)
            :radius 12.0 :padding '(14 16) :gap 10.0
            :bg (egaf-style-get st :surface-elevated)
            :border (egaf-style-get st :border-subtle) :border-width 1.0
            (egaf-hstack :width 'fill :align 'center :justify 'between
              (egaf-hstack :gap 8.0 :align 'center
                (egaf-text "高分必听" :size 14.0 :weight 'bold
                           :color (egaf-style-get st :text) :ellipsis nil)
                (egaf-text "今日最热" :size 12.5
                           :color (egaf-style-get st :text-secondary) :ellipsis nil))
              (egaf-text (format "%d 档节目" (length podcasts)) :size 11.0
                         :color (egaf-style-get st :text-muted) :ellipsis nil))
            (egaf-grid
             :cols (make-list n-hot '(:fr 1))
             :gap 9.0 :width 'fill :flex (when side-by-side 1.0)
             (cl-loop for pod in (cl-subseq podcasts 0 (min n-hot (length podcasts)))
                    for idx from 1
                    collect
                    (let ((p pod))
                      (egaf-vstack
                       :key (format "ph-%d" idx) :width 'fill :gap 5.0 :cursor 'hand
                       :on-click (lambda (_e) (egaf-ncm-ui--open-podcast app p))
                       (egaf-zstack :width 'fill :aspect-ratio 1.0 :radius 8.0 :overflow 'hidden
                                    :bg (egaf-style-get st :surface-2)
                         (egaf-image (or (plist-get p :cover) "")
                                     :width 'fill :height 'fill :radius 8.0 :fit 'cover
                                     :fallback-bg (egaf-style-get st :surface-2)
                                     :fallback-icon 'radio)
                         (egaf-box :position 'absolute :left 4.0 :top 4.0
                                   :width 18.0 :height 18.0 :radius 4.0
                                   :bg (if (<= idx 3) (or (egaf-style-get st :warning) "#D97706") "#00000077")
                                   :align 'center :justify 'center
                           (egaf-text (format "%d" idx) :size 10.0 :weight 'bold
                                      :color "#ffffff" :ellipsis nil)))
                       (egaf-text (plist-get p :name) :width 'fill :size 10.5
                                  :color (egaf-style-get st :text-secondary)
                                  :wrap t :max-lines 2 :line-height 1.25)))))))))
       ;; Dynamic category pills row (strictly backed by loaded categories)
       (egaf-hstack :width 'fill :gap 8.0 :wrap t
         (cl-loop for c in cats
                  collect
                  (let ((cname c)
                        (act (string= c cat)))
                    (egaf-box
                     :key (format "pcat-%s" c)
                     :padding '(7 16) :radius 8.0 :cursor 'hand :flex-shrink 0.0
                     :bg (if act (egaf-ncm-ui--accent st) (egaf-style-get st :surface-elevated))
                     :border (if act (egaf-ncm-ui--accent st) (egaf-style-get st :border-subtle))
                     :border-width 1.0
                     :hover-style (unless act (list :bg (egaf-style-get st :surface-hover)))
                     :active-style (list :bg (if act (egaf-style-get st :cta-active)
                                               (egaf-style-get st :surface-active)))
                     :on-click (lambda (_e) (egaf-set app :podcast-cat cname))
                     (egaf-text c :size 12.5 :weight (if act 'medium 'normal)
                                :color (if act (egaf-ncm-ui--accent-fg st) (egaf-style-get st :text))
                                :ellipsis nil)))))
       ;; 猜你喜欢 grid
       (egaf-vstack :width 'fill :gap 12.0
         (egaf-ui-section-header "猜你喜欢"
                              :subtitle (format "分类：%s · %d 档" cat (length filtered))
                              :style st)
         (let* ((pcols (egaf-ncm-ui--cols-for cw 5 170.0))
                (npcols (max 2 (length pcols))))
           (egaf-grid
            :cols pcols :gap 14.0 :width 'fill
            (cl-loop for pod in (cl-subseq filtered 0 (min 6 (* 2 npcols) (length filtered)))
                     for pi from 0
                     collect
                     (let ((p pod))
                       (egaf-ui-media-card
                        :key (format "pod-%s" (plist-get p :id)) :style st
                        :caption-mode 'overlay
                        :caption-bg (aref egaf-ncm-ui--editorial-tints (mod pi 6))
                        :image (plist-get p :cover) :aspect-ratio 1.0 :caption-height 54.0
                        :top-left-badge (plist-get p :category)
                        :top-right-badge (let ((pc (egaf-ncm-api-format-count (plist-get p :play-count))))
                                           (unless (string-empty-p pc) (format "▶ %s" pc)))
                        :title (plist-get p :name)
                        :subtitle (plist-get p :dj)
                        :fallback-icon 'radio
                        :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                        :on-click (lambda (_e) (egaf-ncm-ui--open-podcast app p))
                        :on-play (lambda (_e)
                                   (egaf-ncm-api-play-podcast-id
                                    (egaf-ncm-ui--client app) app
                                    (plist-get p :id) (plist-get p :name)))))))))))))

;;;; Private FM View (`漫游')

(defun egaf-ncm-ui--render-fm (app st cw)
  "Render Private FM (`漫游') showcase view."
  (let* ((fm-songs (or (egaf-get app :fm-songs) (egaf-get app :new-songs) (egaf-get app :queue)))
         (idx (mod (or (egaf-get app :fm-idx) 0) (max 1 (length fm-songs))))
         (song (nth idx fm-songs))
         (cur-song (egaf-get app :current-song))
         (pstate (egaf-get app :play-state))
         (is-this-song (and song cur-song
                            (egaf-ncm-ui--id-equal (plist-get song :id)
                                                   (plist-get cur-song :id))))
         (is-this-playing (and is-this-song (eq pstate 'playing)))
         (is-this-active (and is-this-song (memq pstate '(playing paused))))
         (liked (and song (egaf-ncm-ui--liked-p (plist-get song :id) (egaf-get app :liked-ids))))
         (cl (egaf-ncm-ui--client app))
         (tight (< cw 480.0))
         (narrow (< cw 660.0))
         (cov-sz (if tight 156.0 220.0)))
    (egaf-scroll :key 'fm-scroll :scroll-id 'ncm-fm-scroll
                 :width 'fill :flex 1.0 :show-scrollbar t
      (egaf-vstack :width 'fill :align 'center :justify 'center
                   :padding (if tight 12.0 24.0)
        (egaf-box :width (min 760.0 (max 260.0 (- cw (if tight 24.0 48.0))))
                  :padding (cond (tight 14.0) (narrow 18.0) (t 32.0)) :radius 16.0
                  :bg (egaf-style-get st :surface-elevated)
                  :border (egaf-style-get st :border-subtle) :border-width 1.0
          (if (null song)
              (egaf-ui-empty-state "正在准备私人漫游电台…" :icon 'infinity :style st)
            (egaf-grid
             :cols (if narrow '((:fr 1)) '(230.0 (:fr 1)))
             :gap (if tight 16.0 28.0) :width 'fill
             (list
              (egaf-vstack :align 'center :gap 14.0
                (egaf-image (or (plist-get song :cover-lg) (plist-get song :cover) "")
                            :width cov-sz :height cov-sz :radius 14.0
                            :fallback-bg (egaf-style-get st :surface-2)
                            :fallback-icon 'disc)
                (egaf-hstack :gap 12.0 :align 'center :justify 'center
                  (egaf-ui-icon-button
                   (if liked 'heart-filled 'heart)
                   :id 'ncm-fm-like-btn :size 40.0 :variant 'secondary :style st
                   :active liked :active-color "#FF5A65"
                   :tooltip "喜欢"
                   :on-click (lambda (_e)
                               (egaf-ncm-api-toggle-like cl app (plist-get song :id))))
                  (egaf-ui-icon-button
                   'trash :id 'ncm-fm-dislike-btn :size 40.0 :variant 'secondary :style st
                   :tooltip "不喜欢并跳过"
                   :on-click (lambda (_e)
                               (egaf-ncm-api-dislike cl app (plist-get song :id))
                               (egaf-ncm-api-fm-ensure-more cl app (1+ idx))))
                  (egaf-box :id 'ncm-fm-play-btn
                            :width 46.0 :height 46.0 :radius 999.0 :cursor 'hand
                            :flex-shrink 0.0
                            :bg (egaf-ncm-ui--pill-bg st)
                            :hover-style (list :bg (egaf-style-get st :cta-hover))
                            :active-style (list :bg (egaf-style-get st :cta-active))
                            :align 'center :justify 'center
                            :on-click (lambda (_e)
                                        (if is-this-active
                                            (egaf-ncm-api-toggle-play cl app)
                                          (egaf-ncm-api-play-songs cl app fm-songs idx t)))
                    (egaf-icon (if is-this-playing 'pause 'play)
                               :size 18.0 :color (egaf-ncm-ui--accent-fg st)))
                  (egaf-ui-icon-button
                   'skip-next :id 'ncm-fm-next-btn :size 40.0 :variant 'secondary :style st
                   :tooltip "下一首"
                   :on-click (lambda (_e)
                               (let ((next-i (mod (1+ idx) (length fm-songs))))
                                 (egaf-set app :fm-idx next-i)
                                 (egaf-ncm-api-play-songs cl app fm-songs next-i t)
                                 (egaf-ncm-api-fm-ensure-more cl app next-i))))))
              (egaf-vstack :flex 1.0 :gap 10.0 :justify 'center :align 'start :overflow 'hidden
                (egaf-box :no-stretch t :padding '(3 10) :radius 999.0
                          :bg (egaf-style-get st :accent-soft)
                  (egaf-text "∞ 私人漫游 · 无限电台" :size 11.0 :weight 'medium
                             :color (egaf-ncm-ui--accent st) :ellipsis nil))
                (egaf-text (plist-get song :name) :size (if tight 18.0 22.0) :weight 'bold
                           :color (egaf-style-get st :text) :wrap t :max-lines 2)
                (egaf-text (format "歌手：%s    专辑：%s"
                                   (or (plist-get song :artist) "未知")
                                   (or (plist-get song :album) "单曲"))
                           :size 13.0 :color (egaf-style-get st :text-secondary) :ellipsis t)
                (egaf-divider :color (egaf-style-get st :border-subtle))
                (egaf-text "点击播放键通过 mpv 无损播放，按 `l' 进入全屏黑胶歌词页。"
                           :size 12.0 :color (egaf-style-get st :text-muted) :wrap t))))))))))

;;;; Shared Rich Song Table (1:1 `ncm-ref-04-liked.png' & `ncm-ref-05-recent.png')

(defvar egaf-ncm-ui--eq-instances nil
  "Active playing EQ bar tuples `((APP B0 B1 B2 H) ...)' updated on GPU.")

(defvar egaf-ncm-ui--eq-phase 0.0
  "Current phase angle for compositor-driven 3-bar EQ animations.")

(defvar egaf-ncm-ui--eq-clock-timer nil
  "Single non-starving one-shot rescheduled timer for active EQ bars.")

(defun egaf-ncm-ui--eq-clock-step ()
  "Patch all active playing EQ bars directly on the GPU with zero layout."
  (setq egaf-ncm-ui--eq-clock-timer nil)
  (setq egaf-ncm-ui--eq-instances
        (cl-remove-if-not
         (lambda (e)
           (let ((app (nth 0 e)))
             (and (egaf-live-p app)
                  (eq (egaf-untracked (egaf-get app :play-state)) 'playing))))
         egaf-ncm-ui--eq-instances))
  (when (and egaf-ncm-ui--eq-instances egaf-motion-enabled)
    (setq egaf-ncm-ui--eq-phase (+ egaf-ncm-ui--eq-phase 0.15))
    (let ((ph egaf-ncm-ui--eq-phase)
          (kept nil))
      (dolist (entry egaf-ncm-ui--eq-instances)
        (let* ((app (nth 0 entry))
               (buf (egaf-app-buffer app)))
          (if (not (and (buffer-live-p buf) (get-buffer-window buf t)))
              (push entry kept)
            (let* ((b0 (nth 1 entry))
                   (b1 (nth 2 entry))
                   (b2 (nth 3 entry))
                   (h (nth 4 entry))
                   (bh (lambda (off)
                         (max 3.0 (* h (+ 0.25 (* 0.72 (* 0.5 (+ 1.0 (sin (+ (* ph 5.2) off)))))))))))
              (when (egaf-scene-patch-batch
                     app
                     (list (list b0 :h (funcall bh 0.0) :anchor-bottom t)
                           (list b1 :h (funcall bh 2.1) :anchor-bottom t)
                           (list b2 :h (funcall bh 4.2) :anchor-bottom t)))
                (push entry kept))))))
      (setq egaf-ncm-ui--eq-instances (nreverse kept)))
    (when egaf-ncm-ui--eq-instances
      (setq egaf-ncm-ui--eq-clock-timer
            (run-at-time 0.15 nil #'egaf-ncm-ui--eq-clock-step)))))

(defun egaf-ncm-ui--eq-register (entry)
  "Register or refresh playing EQ bar ENTRY for zero-layout compositor updates."
  (let ((app (nth 0 entry))
        (b0 (nth 1 entry)))
    (setq egaf-ncm-ui--eq-instances
          (cons entry
                (cl-remove-if (lambda (e)
                                (and (eq (nth 0 e) app)
                                     (eq (nth 1 e) b0)))
                              egaf-ncm-ui--eq-instances))))
  (when (and egaf-motion-enabled
             (not (timerp egaf-ncm-ui--eq-clock-timer)))
    (setq egaf-ncm-ui--eq-clock-timer
          (run-at-time 0.15 nil #'egaf-ncm-ui--eq-clock-step))))

(cl-defun egaf-ncm-ui--eq-bars (&key key playing color (height 13.0))
  "Zero-layout compositor-animated 3-bar audio equalizer (0% CPU when paused).
Works identically inside static headers and virtualized scroll rows."
  (let* ((k (or key "eq"))
         (b0 (intern (format "ncm-%s-0" k)))
         (b1 (intern (format "ncm-%s-1" k)))
         (b2 (intern (format "ncm-%s-2" k)))
         (app (egaf-use-app))
         (col (or color
                  (and app (egaf-live-p app)
                       (egaf-ncm-ui--accent (egaf-app-style app)))
                  egaf-ncm-ui--brand-red))
         (h (float (or height 13.0)))
         (init-h (if playing (* h 0.6) (* h 0.35))))
    (when (and playing egaf-motion-enabled app (egaf-live-p app))
      (egaf-ncm-ui--eq-register (list app b0 b1 b2 h)))
    (egaf-hstack :key k :width 14.0 :height h :gap 2.0 :align 'end :justify 'center
                 :flex-shrink 0.0 :dom-ignore t
      (egaf-box :id b0 :width 2.8 :height init-h :radius 1.4 :bg col)
      (egaf-box :id b1 :width 2.8 :height (if playing (* h 0.9) init-h) :radius 1.4 :bg col)
      (egaf-box :id b2 :width 2.8 :height (if playing (* h 0.45) init-h) :radius 1.4 :bg col))))

(defun egaf-ncm-ui--render-song-skeletons (st &optional count)
  "Render COUNT crisp shimmering song-table skeleton loading rows."
  (egaf-vstack :width 'fill :flex 1.0 :gap 10.0 :padding '(8 4)
    (cl-loop for i from 0 below (or count 6) collect
             (egaf-hstack :key (format "ssk-%d" i) :width 'fill :height 50.0 :gap 12.0 :align 'center
               (egaf-ui-skeleton :width 40.0 :height 40.0 :radius 6.0 :animate t :style st)
               (egaf-vstack :flex 1.0 :gap 6.0
                 (egaf-ui-skeleton :width '(:pct 42) :height 13.0 :radius 5.0 :animate t :style st)
                 (egaf-ui-skeleton :width '(:pct 24) :height 10.0 :radius 4.0 :animate t :style st))
               (egaf-ui-skeleton :width 48.0 :height 11.0 :radius 4.0 :animate t :style st)))))

(defun egaf-ncm-ui--render-song-table (app st songs
                                           &optional filter-key scroll-id
                                           owned-playlist-id dl-mode
                                           multi-select-p on-scroll-fn
                                           on-reach-end-fn rank-mode
                                           dom-kind dom-title)
  "Render a 1:1 NetEase 54px song list table via official `egaf-ui-data-table'.
Supports `:multi-select' batch actions, OWNED-PLAYLIST-ID removal, DL-MODE
local file deletion, ON-SCROLL-FN sticky hero, ON-REACH-END-FN pagination,
RANK-MODE play-count badges, and Text-DOM DOM-KIND / DOM-TITLE reconciliation."
  (let* ((cur-song (egaf-get app :current-song))
         (cur-id (and cur-song (plist-get cur-song :id)))
         (is-playing-now (eq (egaf-get app :play-state) 'playing))
         (liked-ids (egaf-get app :liked-ids))
         (sel-ids (when multi-select-p (egaf-get app :selected-song-ids)))
         (cl (egaf-ncm-ui--client app))
         (dom-props (egaf-ncm-dom-table-props
                     app owned-playlist-id dl-mode
                     (or dom-kind (and rank-mode 'rank))
                     dom-title)))
    (apply
     #'egaf-ui-data-table
     (append
      dom-props
      (list
       :key (or scroll-id 'ncm-song-dt) :id 'ncm-song-table
     :scroll-id (or scroll-id 'ncm-song-scroll)
     :style st :flex 1.0
     :row-height 54.0 :header-height 32.0
     :bg 'transparent :header-bg 'transparent :row-radius 8.0
     :zebra nil :resizable nil :auto-select nil
     :row-id :id :bind :selected-song-id
     :multi-select multi-select-p
     :selected-ids sel-ids
     :on-selection-change (when multi-select-p
                            (lambda (next-ids _rows)
                              (egaf-set app :selected-song-ids next-ids)))
     :batch-actions
     (when multi-select-p
       (lambda (sel-rows _ids clear-fn)
         (egaf-hstack :width 'fill :gap 8.0 :align 'center :justify 'between :wrap t
           (egaf-text (format "已选 %d 首歌曲" (length sel-rows))
                      :size 12.0 :weight 'bold
                      :color (egaf-ncm-ui--accent st) :ellipsis nil)
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (egaf-ui-button "加入队列" :id 'ncm-batch-queue-btn :icon 'plus
                          :variant 'secondary :size 'xs :style st
                          :on-click (lambda (_e)
                                      (egaf-ncm-api-queue-add-batch cl app sel-rows)
                                      (funcall clear-fn)
                                      (egaf-set app :multi-select-on nil)))
             (egaf-ui-button "收藏到歌单" :id 'ncm-batch-collect-btn :icon 'star
                          :variant 'secondary :size 'xs :style st
                          :on-click (lambda (_e)
                                      (egaf-set app :collect-batch-songs sel-rows)
                                      (egaf-set app :collect-song (car sel-rows))))
             (unless dl-mode
               (let ((dp (egaf-get app :download-progress)))
                 (egaf-ui-button "批量下载" :id 'ncm-batch-dl-btn :icon 'download
                              :variant 'secondary :size 'xs :style st
                              :disabled (not (null dp))
                              :on-click (lambda (_e)
                                          (egaf-ncm-api-download-batch cl app sel-rows)
                                          (funcall clear-fn)
                                          (egaf-set app :multi-select-on nil)))))
             (egaf-ui-button "退出多选" :id 'ncm-batch-clear-btn :variant 'ghost :size 'xs :style st
                          :on-click (lambda (_e)
                                      (funcall clear-fn)
                                      (egaf-set app :multi-select-on nil)))))))
     :filter filter-key :filter-keys '(:name :artist :album)
     :on-scroll on-scroll-fn
     :on-reach-end on-reach-end-fn
     :rows songs
     :empty-title "暂无歌曲"
     :empty-subtitle "试试切换歌单或搜索其他关键词"
     :on-activate (lambda (row _id idx)
                    (egaf-ncm-api-play-songs
                     cl app songs (egaf-ncm-ui--song-index-in songs row idx)))
     :on-context-menu
     (lambda (ev row _id idx)
       (let* ((is-liked (egaf-ncm-ui--liked-p (plist-get row :id) liked-ids))
              (real-idx (egaf-ncm-ui--song-index-in songs row idx))
              (alb-name (plist-get row :album))
              (alb-id (plist-get row :album-id))
              (art-name (plist-get row :artist))
              (art-id (plist-get row :artist-id)))
         (egaf-ui-popup-menu
          app ev
          (delq
           nil
           (list (list "立即播放" (lambda () (egaf-ncm-api-play-songs cl app songs real-idx))
                       :icon 'play)
                 (list "下一首播放 (插播)" (lambda () (egaf-ncm-api-queue-play-next cl app row))
                       :icon 'skip-next)
                 (list "加入播放列表" (lambda () (egaf-ncm-api-queue-add cl app row))
                       :icon 'plus)
                 (list "收藏到歌单…" (lambda ()
                                       (egaf-set app :collect-batch-songs nil)
                                       (egaf-set app :collect-song row))
                       :icon 'star)
                 (list (if is-liked "取消喜欢" "我喜欢")
                       (lambda () (egaf-ncm-api-toggle-like cl app (plist-get row :id)))
                       :icon (if is-liked 'heart-filled 'heart))
                 'separator
                 (list "查看歌曲评论" (lambda () (egaf-ncm-ui--open-comments app row))
                       :icon 'comment)
                 (when (and (stringp alb-name) (not (string-empty-p alb-name))
                            (not (string= alb-name "本地无损 FLAC")))
                   (list (format "查看专辑：%s" alb-name)
                         (lambda ()
                           (egaf-ncm-ui--open-album
                            app (list :id alb-id :name alb-name
                                      :artist art-name
                                      :cover (plist-get row :cover-lg))))
                         :icon 'disc))
                 (when (and (stringp art-name) (not (string-empty-p art-name)))
                   (list (format "查看歌手：%s" (car (split-string art-name " / ")))
                         (lambda ()
                           (egaf-ncm-ui--open-artist
                            app (list :id art-id
                                      :name (car (split-string art-name " / ")))))
                         :icon 'user))
                 (when owned-playlist-id
                   (list "从当前歌单移除"
                         (lambda ()
                           (egaf-ncm-api-playlist-remove-song cl app owned-playlist-id row))
                         :icon 'trash :danger t))
                 (when dl-mode
                   (list "删除本地文件"
                         (lambda ()
                           (egaf-ui-confirm
                            app
                            :title (format "删除本地文件「%s」？" (or (plist-get row :name) ""))
                            :subtitle "将从本机下载目录永久删除该音频文件。"
                            :confirm-label "确认删除"
                            :cancel-label "取消"
                            :danger t
                            :on-confirm (lambda ()
                                          (egaf-ncm-api-delete-download cl app row))))
                         :icon 'trash :danger t))
                 'separator
                 (unless dl-mode
                   (list "下载无损 FLAC" (lambda () (egaf-ncm-api-download cl app row))
                         :icon 'download))
                 (list "复制歌名与歌手"
                       (lambda ()
                         (kill-new (format "%s - %s" (plist-get row :name) (plist-get row :artist)))
                         (egaf-ncm-api-notify app "已复制到剪贴板" 'success 1.6))
                       :icon 'list))))))
     :columns
     (delq
      nil
      (list
       (list :key :idx :title "#" :width 44.0 :align 'center :sortable nil
             :hide-below 430 :clip nil
             :render
             (lambda (v row _sel s)
               (let ((playing-row (egaf-ncm-ui--id-equal cur-id (plist-get row :id)))
                     (acc (egaf-ncm-ui--accent s)))
                 (egaf-box :width 30.0 :height 30.0 :radius 999.0 :align 'center :justify 'center
                           :cursor 'hand :tooltip "单击播放此曲"
                           :hover-style (list :bg (egaf-style-get s :accent-soft))
                           :active-style (list :bg (egaf-color-alpha acc 0.18))
                           :on-click (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (egaf-ncm-api-play-songs
                                        cl app songs
                                        (egaf-ncm-ui--song-index-in songs row (or v 0))))
                   (if playing-row
                       (let* ((sid (plist-get row :id))
                              (first-i (cl-position sid songs
                                                    :key (lambda (x) (plist-get x :id))
                                                    :test #'egaf-ncm-ui--id-equal))
                              (eq-k (if (equal first-i v)
                                        (format "eq-%s" sid)
                                      (format "eq-%s-%d" sid (or v 0)))))
                         (egaf-ncm-ui--eq-bars :key eq-k
                                               :playing is-playing-now
                                               :color acc
                                               :height 13.0))
                     (egaf-text (format "%02d" (1+ (or v 0)))
                                :size 12.0 :font "tabular"
                                :color (egaf-style-get s :text-muted) :ellipsis nil))))))
       (list :key :name :title "标题" :width '(:minmax 140.0 (:fr 1.6))
             :render
             (lambda (_v row _sel s)
               (let* ((playing-row (egaf-ncm-ui--id-equal cur-id (plist-get row :id)))
                      (acc (egaf-ncm-ui--accent s))
                      (sub (plist-get row :subtitle))
                      (lv (plist-get row :level))
                      (vip (plist-get row :vip)))
                 (egaf-hstack :width 'fill :height 54.0 :gap 10.0 :align 'center
                   (egaf-box :width 40.0 :height 40.0 :radius 6.0 :flex-shrink 0.0
                             :cursor 'hand :tooltip "单击播放此曲"
                             :on-click (lambda (ev)
                                         (egaf-stop-propagation ev)
                                         (egaf-ncm-api-play-songs
                                          cl app songs
                                          (egaf-ncm-ui--song-index-in songs row 0)))
                     (egaf-image (or (plist-get row :cover) "")
                                 :width 40.0 :height 40.0 :radius 6.0
                                 :fallback-bg (egaf-style-get s :surface-2)
                                 :fallback-icon 'music))
                   (egaf-vstack :flex 1.0 :gap 3.0 :justify 'center
                     (egaf-hstack :width 'fill :gap 4.0 :align 'center
                       (egaf-text (or (plist-get row :name) "")
                                  :size 13.5 :weight 'medium
                                  :color (if playing-row acc
                                           (egaf-style-get s :text))
                                  :ellipsis t)
                       (when (and (stringp sub) (not (string-empty-p sub)))
                         (egaf-text (format "(%s)" sub) :size 12.0
                                    :color (egaf-style-get s :text-muted) :ellipsis t)))
                     (egaf-hstack :width 'fill :gap 5.0 :align 'center
                       (egaf-ncm-ui--micro-tag
                        (egaf-ncm-ui--quality-tag lv)
                        (or (egaf-style-get s :warning) "#D49A2A"))
                       (when vip
                         (egaf-ncm-ui--micro-tag "VIP" acc))
                       (egaf-text (or (plist-get row :artist) "")
                                  :size 11.5
                                  :color (if playing-row acc
                                           (egaf-style-get s :text-muted))
                                  :ellipsis t)))))))
       (list :key :album :title "专辑" :width '(:minmax 110.0 (:fr 1.0)) :hide-below 760
             :render
             (lambda (alb row _sel s)
               (let ((can-open (and (stringp alb) (not (string-empty-p alb))
                                    (not (string= alb "本地无损 FLAC")))))
                 (egaf-hstack :width 'fill :height 54.0 :padding '(0 6) :align 'center :overflow 'hidden
                   (egaf-text (or alb "")
                              :size 12.0 :color (egaf-style-get s :text-secondary)
                              :ellipsis t
                              :cursor (if can-open 'hand 'default)
                              :hover-style (when can-open (list :color (egaf-style-get s :text)))
                              :on-click (when can-open
                                          (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-ncm-ui--open-album
                                             app (list :id (plist-get row :album-id)
                                                       :name alb
                                                       :artist (plist-get row :artist)
                                                       :cover (plist-get row :cover-lg))))))))))
       (when rank-mode
         (list :key :play-count :title "次数" :width 88.0 :align 'right :hide-below 500
               :render
               (lambda (pc row _sel s)
                 (let ((score (max 12.0 (min 100.0 (float (or (plist-get row :score) 40))))))
                   (egaf-vstack :width 'fill :height 54.0 :justify 'center :align 'end :gap 4.0 :padding '(0 6)
                     (egaf-text (format "%d 次" (or pc 0)) :size 11.5 :font "tabular"
                                :color (egaf-style-get s :text-secondary) :ellipsis nil)
                     (egaf-box :width 64.0 :height 4.0 :radius 2.0 :bg (egaf-style-get s :surface-2)
                       (egaf-box :width (* 64.0 (/ score 100.0)) :height 4.0 :radius 2.0
                                 :bg (egaf-ncm-ui--accent s))))))))
       (list :key :id :title "喜欢" :width 56.0 :align 'center :sortable nil :hide-below 580 :clip nil
             :render
             (lambda (sid _row _sel s)
               (let ((is-liked (egaf-ncm-ui--liked-p sid liked-ids)))
                 (egaf-box :width 30.0 :height 30.0 :radius 999.0
                           :align 'center :justify 'center :cursor 'hand
                           :hover-style (list :bg (egaf-style-get s :surface-hover))
                           :on-click (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (egaf-ncm-api-toggle-like cl app sid))
                   (egaf-icon (if is-liked 'heart-filled 'heart)
                              :size 15.0
                              :color (if is-liked (egaf-ncm-ui--like-color s)
                                       (egaf-style-get s :text-muted)))))))
       (list :key :duration-str :sort-value :ms :title "时长" :width 58.0 :align 'right :tabular t))))))))

;;;; Collection Detail / Daily / Collections / Liked / Recent / Downloads / Search Views

(defun egaf-ncm-ui--render-album-grid (app st cw albums key-prefix &optional on-reach-end-fn)
  "Render responsive clickable album cards for ALBUMS."
  (if (null albums)
      (egaf-ui-empty-state "暂无专辑" :icon 'disc :style st)
    (let ((cl (egaf-ncm-ui--client app)))
      (egaf-scroll :key (intern (format "%s-sc" key-prefix))
                   :scroll-id (intern (format "ncm-%s-sc" key-prefix))
                   :width 'fill :flex 1.0 :show-scrollbar t :padding '(4 12 18 0)
                   :on-reach-end on-reach-end-fn
        (egaf-grid
         :cols (egaf-ncm-ui--cols-for cw 5 160.0) :gap 14.0 :width 'fill
         (cl-loop for alb in albums for ai from 0 collect
                  (let* ((a alb)
                         (yr (plist-get a :year))
                         (sz (plist-get a :size))
                         (art (plist-get a :artist))
                         (sub (string-join
                               (delq nil (list (when (and (stringp art) (not (string-empty-p art))) art)
                                               (when (and (numberp yr) (> yr 0)) (format "%d" yr))
                                               (when (and (numberp sz) (> sz 0)) (format "%d首" sz))))
                               " · ")))
                    (egaf-ui-media-card
                     :key (format "%s-%s-%d" key-prefix (or (plist-get a :id) ai) ai)
                     :id (intern (format "ncm-%s-card-%d" key-prefix ai))
                     :style st
                     :image (plist-get a :cover) :aspect-ratio 1.0
                     :title (plist-get a :name)
                     :subtitle sub
                     :fallback-icon 'disc
                     :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                     :on-click (lambda (_e) (egaf-ncm-ui--open-album app a))
                     :on-play (lambda (_e)
                                (if (plist-get a :id)
                                    (egaf-ncm-api-play-album-id
                                     cl app (plist-get a :id) (plist-get a :name))
                                  (egaf-ncm-ui--open-album app a)))))))))))

(defun egaf-ncm-ui--render-collections (app st cw)
  "Render `我的收藏' view with `收藏的专辑', `关注的歌手', and `收藏的播客' tabs."
  (let* ((tab (or (egaf-get app :collections-tab) 'albums))
         (albums (egaf-get app :my-albums))
         (artists (egaf-get app :my-artists))
         (podcasts (egaf-get app :my-podcasts))
         (loading (egaf-get app :collections-loading))
         (pad-h (if (< cw 620.0) 12.0 28.0)))
    (egaf-vstack :width 'fill :flex 1.0 :padding (list 6.0 pad-h 8.0 pad-h) :gap 12.0 :overflow 'hidden
      (egaf-hstack :width 'fill :align 'center :justify 'between :flex-shrink 0.0
        (egaf-text "我的收藏" :size 20.0 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil)
        (egaf-text (format "%d 专辑 · %d 歌手 · %d 播客"
                           (length albums) (length artists) (length podcasts))
                   :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis t))
      (egaf-ui-tabs (list (list 'albums "收藏的专辑" (length albums))
                       (list 'artists "关注的歌手" (length artists))
                       (list 'podcasts "收藏的播客" (length podcasts)))
                 :bind :collections-tab :id 'ncm-collections-tabs
                 :accent (egaf-ncm-ui--accent st) :style st)
      (cond
       (loading
        (egaf-grid :cols (egaf-ncm-ui--cols-for cw 5 160.0) :gap 14.0 :width 'fill
          (cl-loop for i from 0 below 5 collect
                   (egaf-vstack :key (format "csk-%d" i) :width 'fill :gap 8.0
                     (egaf-ui-skeleton :width 'fill :height 156.0 :radius 10.0 :animate t :style st)
                     (egaf-ui-skeleton :lines 2 :height 12.0 :gap 6.0 :animate t :style st)))))
       ((eq tab 'podcasts)
        (if (null podcasts)
            (egaf-ui-empty-state "暂无收藏的播客" :subtitle "登录后同步你订阅的播客电台" :icon 'radio :style st)
          (egaf-scroll :key 'my-pod-sc :scroll-id 'ncm-my-pod-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(4 12 18 0)
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 5 160.0) :gap 14.0 :width 'fill
             (cl-loop for pod in podcasts for pi from 0 collect
                      (let ((p pod))
                        (egaf-ui-media-card
                         :key (format "mpod-%s-%d" (or (plist-get p :id) pi) pi)
                         :id (intern (format "ncm-mypod-card-%d" pi))
                         :style st
                         :image (plist-get p :cover) :aspect-ratio 1.0
                         :top-right-badge (let ((ep (plist-get p :episodes)))
                                            (when (and ep (> ep 0)) (format "%d 期" ep)))
                         :title (plist-get p :name)
                         :subtitle (or (plist-get p :dj) (plist-get p :category) "播客")
                         :fallback-icon 'radio
                         :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (egaf-ncm-ui--open-podcast app p))
                         :on-play (lambda (_e)
                                    (egaf-ncm-api-play-podcast-id
                                     (egaf-ncm-ui--client app) app
                                     (plist-get p :id) (plist-get p :name))))))))))
       ((eq tab 'artists)
        (if (null artists)
            (egaf-ui-empty-state "暂无关注的歌手" :subtitle "登录后同步你关注的音乐人" :icon 'user :style st)
          (egaf-scroll :key 'my-art-sc :scroll-id 'ncm-my-art-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(4 12 18 0)
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 6 135.0) :gap 16.0 :width 'fill
             (cl-loop for a in artists for ai from 0 collect
                      (let ((art a))
                        (egaf-vstack
                         :key (format "mart-%s" (plist-get a :id))
                         :id (intern (format "ncm-myart-card-%d" ai))
                         :width 'fill :align 'center :gap 8.0 :padding '(10 6)
                         :radius 10.0 :cursor 'hand
                         :hover-style (list :bg (egaf-style-get st :surface-hover))
                         :on-click (lambda (_e) (egaf-ncm-ui--open-artist app art))
                         (egaf-ui-avatar (plist-get a :cover) :size 96.0 :style st
                                      :fallback-text (egaf-ncm-ui--initial-char
                                                      (plist-get a :name) "歌"))
                         (egaf-text (plist-get a :name) :size 13.0 :weight 'medium
                                    :color (egaf-style-get st :text) :align 'center :ellipsis t)
                         (egaf-text (format "%d 首单曲" (or (plist-get a :music-size) 0))
                                    :size 11.0 :color (egaf-style-get st :text-muted)
                                    :align 'center :ellipsis nil))))))))
       (t
        (egaf-ncm-ui--render-album-grid app st cw albums "myalb"))))))

(defun egaf-ncm-ui--render-rank (app st cw)
  "Render `听歌排行' view with weekly and all-time play-count leaderboards."
  (let* ((rtab (or (egaf-get app :rank-tab) 'week))
         (week (egaf-get app :rank-week))
         (all (egaf-get app :rank-all))
         (songs (if (eq rtab 'all) all week))
         (loading (egaf-get app :rank-loading))
         (pad-h (if (< cw 620.0) 12.0 28.0))
         (cl (egaf-ncm-ui--client app)))
    (egaf-vstack :width 'fill :flex 1.0 :padding (list 6.0 pad-h 8.0 pad-h) :gap 12.0 :overflow 'hidden
      (egaf-hstack :width 'fill :align 'center :justify 'between :gap 10.0 :flex-shrink 0.0
        (egaf-hstack :gap 10.0 :align 'center
          (egaf-text "听歌排行" :size 20.0 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-text (format "共 %d 首" (length songs))
                     :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis nil))
        (egaf-ui-button "播放全部" :id 'ncm-rank-play-all :icon 'play
                     :variant 'cta :size 'sm :radius 8.0 :style st
                     :on-click (lambda (_e)
                                 (if (consp songs)
                                     (egaf-ncm-api-play-songs cl app songs 0)
                                   (egaf-ncm-api-notify app "暂无听歌记录" 'info 1.8)))))
      (egaf-ui-tabs (list (list 'week "最近一周" (length week))
                       (list 'all "所有时间" (length all)))
                 :bind :rank-tab :id 'ncm-rank-tabs
                 :on-change (lambda (_v) (egaf-scroll-to app 'ncm-rank-scroll 0.0 nil))
                 :accent (egaf-ncm-ui--accent st) :style st)
      (cond
       (loading
        (egaf-ncm-ui--render-song-skeletons st 7))
       ((null songs)
        (egaf-ui-empty-state "暂无听歌排行数据"
                          :subtitle "登录账号并播放几首歌曲后即可查看听歌记录"
                          :icon 'flame :style st))
       (t
        (egaf-ncm-ui--render-song-table
         app st songs nil 'ncm-rank-scroll nil nil nil nil nil t))))))

(defun egaf-ncm-ui--render-collection (app st cw title cover subtitle songs
                                               &optional err-msg loading-p kind det-id)
  "Render a hero header + song/album/bio view with sticky compact collapse."
  (let* ((tight (< cw 460.0))
         (narrow (< cw 640.0))
         (can-collapse (> (length songs) 12))
         (scrolled (and can-collapse (egaf-get app :detail-scrolled)))
         (pad-h (cond (tight 10.0) (narrow 12.0) (t 28.0)))
         (cov-sz (cond (scrolled 44.0) (tight 76.0) (narrow 104.0) (t 152.0)))
         (cl (egaf-ncm-ui--client app))
         (dl-p (eq kind 'downloads))
         (det (unless dl-p (egaf-untracked (egaf-get app :detail))))
         (artist-p (eq kind 'artist))
         (pl-p (and (eq kind 'playlist) det-id))
         (my-pls (egaf-get app :my-playlists))
         (pl-entry (and pl-p (cl-find det-id my-pls
                                      :key (lambda (p) (plist-get p :id))
                                      :test #'egaf-ncm-ui--id-equal)))
         (owned-pl-p (and pl-entry (not (plist-get pl-entry :sub))))
         (deletable-pl-p (and owned-pl-p (not (equal (plist-get pl-entry :special-type) 5))))
         (sub-pl-p (and pl-entry (plist-get pl-entry :sub)))
         (pl-desc (and deletable-pl-p
                       (egaf-ncm-ui--playlist-description det pl-entry subtitle)))
         (dtab (if artist-p (or (egaf-get app :detail-tab) 'songs) 'songs))
         (artist-albs (and artist-p (egaf-get app :artist-albums)))
         (artist-desc (and artist-p (egaf-get app :artist-desc)))
         (artist-fol (and artist-p (egaf-get app :artist-followed)))
         (multi-on (egaf-get app :multi-select-on))
         (dp (egaf-get app :download-progress))
         (hero-cover (or cover
                         (and (car songs)
                              (or (plist-get (car songs) :cover-lg)
                                  (plist-get (car songs) :cover)))
                         ""))
         (disp-title (if deletable-pl-p
                         (egaf-dom-draft-field app :playlist-title (or title "歌单"))
                       (or title "歌单")))
         (draft-desc (when deletable-pl-p
                       (egaf-dom-draft-field app :playlist-desc (or pl-desc ""))))
         (disp-sub (if (and deletable-pl-p
                            (stringp draft-desc)
                            (not (string-empty-p draft-desc)))
                       draft-desc
                     subtitle)))
    (egaf-vstack :width 'fill :flex 1.0 :padding (list 6.0 pad-h 8.0 pad-h)
                 :gap (if (or tight scrolled) 8.0 14.0) :overflow 'hidden
      (egaf-box :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
        (egaf-ncm-dom-collection-header-nodes
         app kind det-id title (or pl-desc "") owned-pl-p deletable-pl-p
         sub-pl-p hero-cover songs))
      ;; Hero banner (collapses cleanly to 54px sticky bar when list is long)
      (if scrolled
          (egaf-hstack :id 'ncm-sticky-hero :width 'fill :height 54.0
                       :padding '(0 10) :gap 10.0 :radius 10.0 :align 'center :justify 'between
                       :flex-shrink 0.0
                       :bg (egaf-style-get st :surface)
                       :border (egaf-style-get st :border-subtle) :border-width 1.0
            (egaf-hstack :gap 10.0 :align 'center :flex 1.0 :overflow 'hidden
              (egaf-image hero-cover :width 38.0 :height 38.0
                          :radius (if artist-p 999.0 6.0)
                          :fallback-bg (egaf-style-get st :surface-2)
                          :fallback-icon (pcase kind ('artist 'user) ('album 'disc) (_ 'music)))
              (egaf-text disp-title :size 15.0 :weight 'bold
                         :color (egaf-style-get st :text) :ellipsis t))
            (egaf-ui-button "播放全部" :id 'ncm-play-all-btn :icon 'play
                         :variant 'cta :size 'xs :radius 8.0 :style st
                         :on-click (lambda (_e)
                                     (when (consp songs)
                                       (egaf-ncm-api-play-songs cl app songs 0)))))
        (egaf-hstack :width 'fill :gap (if tight 10.0 (if narrow 12.0 20.0))
                     :align 'center :flex-shrink 0.0
          (egaf-image hero-cover
                      :width cov-sz :height cov-sz
                      :radius (if artist-p 999.0 (if tight 10.0 12.0))
                      :fallback-bg (egaf-style-get st :surface-2)
                      :fallback-icon (pcase kind ('artist 'user) ('album 'disc) (_ 'music)))
          (egaf-vstack :flex 1.0 :gap (if tight 6.0 10.0) :overflow 'hidden
            (egaf-hstack :gap 8.0 :align 'center :overflow 'hidden
              (when (memq kind '(album artist daily))
                (egaf-ncm-ui--micro-tag
                 (pcase kind ('album "专辑") ('artist "歌手") (_ "日推"))
                 (egaf-ncm-ui--accent st)))
              (egaf-text disp-title
                         :id 'ncm-hero-title
                         :dom (when deletable-pl-p
                                (list :role 'field :field :playlist-title
                                      :label "Title" :value (or title "")
                                      :editable t
                                      :on-commit
                                      (lambda (new-title _rb)
                                        (let* ((d (egaf-untracked (egaf-get app :detail)))
                                               (cur-desc (egaf-ncm-ui--playlist-description
                                                          d pl-entry subtitle)))
                                          (egaf-ncm-api-update-playlist
                                           cl app det-id new-title cur-desc)))))
                         :size (cond (tight 16.5) (narrow 18.0) (t 22.0)) :weight 'bold
                         :color (egaf-style-get st :text) :wrap t :max-lines 2))
            (when (and (stringp disp-sub) (not (string-empty-p disp-sub)))
              (egaf-text disp-sub
                         :id 'ncm-hero-subtitle
                         :dom (when deletable-pl-p
                                (list :role 'field :field :playlist-desc
                                      :label "Description" :value (or pl-desc "")
                                      :editable t
                                      :on-commit
                                      (lambda (new-desc _rb)
                                        (let* ((d (egaf-untracked (egaf-get app :detail)))
                                               (cur-title (or (plist-get d :title) title "")))
                                          (egaf-ncm-api-update-playlist
                                           cl app det-id cur-title new-desc)))))
                         :size (if tight 11.5 12.5)
                         :color (egaf-style-get st :text-muted) :ellipsis t))
            (egaf-hstack :gap (if tight 6.0 10.0) :align 'center :wrap t
              (egaf-ui-button
               "播放全部" :id 'ncm-play-all-btn :icon 'play
               :variant 'cta :size (if tight 'xs 'md) :radius 8.0 :style st
               :on-click (lambda (_e)
                           (if (consp songs)
                               (egaf-ncm-api-play-songs cl app songs 0)
                             (egaf-ncm-api-notify app "暂无可播放歌曲" 'warning 1.8))))
              (if dl-p
                  (list
                   (egaf-ui-button
                    (if tight "目录" "打开下载目录") :id 'ncm-open-dl-dir-btn :icon 'folder
                    :variant 'secondary :size (if tight 'xs 'sm) :style st
                    :on-click (lambda (_e)
                                (let ((dir (egaf-ncm-api-download-dir)))
                                  (if (file-directory-p dir)
                                      (dired-other-window dir)
                                    (egaf-ncm-api-notify app (format "目录不存在：%s" dir) 'warning 2.2)))))
                   (egaf-ui-button
                    (if tight "刷新" "刷新本地库") :id 'ncm-refresh-dl-btn :icon 'refresh
                    :variant 'secondary :size (if tight 'xs 'sm) :style st
                    :on-click (lambda (_e)
                                (egaf-ncm-api-notify app "正在扫描本地曲库…" 'info 1.6)
                                (egaf-ncm-api-load-home cl app))))
                (delq
                 nil
                 (list
                  (when (and artist-p det-id)
                    (egaf-ui-button
                     (if artist-fol "已关注" "关注歌手")
                     :id 'ncm-follow-artist-btn :icon (if artist-fol 'check 'plus)
                     :variant (if artist-fol 'accent-soft 'secondary)
                     :size (if tight 'xs 'sm) :style st
                     :on-click (lambda (_e)
                                 (egaf-ncm-api-toggle-follow-artist
                                  cl app det-id title hero-cover artist-fol))))
                  (when (and pl-p (not owned-pl-p))
                    (egaf-ui-button
                     (if sub-pl-p "已收藏" "收藏歌单")
                     :id 'ncm-sub-pl-btn :icon (if sub-pl-p 'star-filled 'star)
                     :variant (if sub-pl-p 'accent-soft 'secondary)
                     :size (if tight 'xs 'sm) :style st
                     :on-click (lambda (_e)
                                 (egaf-ncm-api-toggle-subscribe-playlist
                                  cl app det-id sub-pl-p
                                  (list :title title :cover hero-cover :songs songs)))))
                  (when deletable-pl-p
                    (egaf-ui-button
                     "编辑歌单" :id 'ncm-edit-pl-btn :icon 'sliders
                     :variant 'secondary :size (if tight 'xs 'sm) :style st
                     :on-click (lambda (_e)
                                 (egaf-batch
                                   (egaf-set app :edit-pl-id det-id)
                                   (egaf-set app :edit-pl-name (or title ""))
                                   (egaf-set app :edit-pl-desc (or pl-desc ""))
                                   (egaf-set app :edit-pl-open t))
                                 (egaf-focus app 'ncm-edit-pl-name-in))))
                  (when deletable-pl-p
                    (egaf-ui-button
                     "删除歌单" :id 'ncm-del-pl-btn :icon 'trash
                     :variant 'ghost :size (if tight 'xs 'sm) :style st
                     :on-click (lambda (_e)
                                 (egaf-ui-confirm
                                  app
                                  :title (format "删除歌单「%s」？" (or title ""))
                                  :subtitle "删除后将无法恢复，歌单内的歌曲本身不受影响。"
                                  :confirm-label "确认删除"
                                  :cancel-label "取消"
                                  :danger t
                                  :on-confirm (lambda ()
                                                (egaf-ncm-api-delete-playlist
                                                 cl app det-id title))))))
                  (when (consp songs)
                    (egaf-ui-button
                     (cond
                      (dp (format "下载中 %d/%d"
                                  (1+ (or (plist-get dp :done) 0))
                                  (max 1 (or (plist-get dp :total) 1))))
                      (tight "下载")
                      (t "下载整单"))
                     :id 'ncm-dl-track-btn :icon 'download
                     :variant 'secondary :size (if tight 'xs 'sm) :style st
                     :disabled (not (null dp))
                     :on-click (lambda (_e)
                                 (egaf-ncm-api-download-batch cl app songs)))))))))))
      ;; Tabs + multi-select toggle + inline filter row
      (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0 :flex-shrink 0.0
        (if artist-p
            (egaf-ui-tabs (list (list 'songs "热门单曲" (length songs))
                             (list 'albums "专辑" (length artist-albs))
                             (list 'bio "简介"))
                       :bind :detail-tab :id 'ncm-detail-tabs
                       :accent (egaf-ncm-ui--accent st) :style st)
          (egaf-ui-tabs (list (list 'songs "歌曲" (length songs)))
                     'songs :accent (egaf-ncm-ui--accent st) :style st))
        (when (eq dtab 'songs)
          (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
            (when (consp songs)
              (egaf-ui-button
               (if multi-on "完成多选" "多选")
               :id 'ncm-multi-toggle-btn
               :variant (if multi-on 'accent-soft 'ghost)
               :size 'xs :style st
               :on-click (lambda (_e)
                           (if multi-on
                               (egaf-batch
                                 (egaf-set app :multi-select-on nil)
                                 (egaf-set app :selected-song-ids nil))
                             (egaf-set app :multi-select-on t)))))
            (egaf-ui-search-bar :key 'det-filter :bind :detail-filter
                             :placeholder "筛选歌曲…" :keycap nil :radius 15.0
                             :width (cond (tight 104.0) (narrow 128.0) (t 180.0)) :style st))))
      ;; Body
      (cond
       (loading-p
        (egaf-ncm-ui--render-song-skeletons st 7))
       (err-msg
        (let ((auth-p (and (stringp err-msg)
                           (string-match-p "登录\\|Cookie\\|未登录\\|301" err-msg))))
          (egaf-ui-empty-state
           err-msg :icon (if auth-p 'user 'refresh) :style st
           :action (if auth-p
                       (egaf-ui-button "立即登录网易云" :variant 'cta :size 'sm :style st
                                    :on-click (lambda (_e) (egaf-ncm-ui--open-login app 'sms)))
                     (egaf-ui-button "重新加载" :id 'ncm-det-retry-btn :icon 'refresh
                                  :variant 'secondary :size 'sm :style st
                                  :on-click (lambda (_e)
                                              (egaf-ncm-api-clear-cache cl)
                                              (egaf-ncm-api-load-collection
                                               cl app kind det-id title cover subtitle)))))))
       ((and artist-p (eq dtab 'albums))
        (egaf-ncm-ui--render-album-grid app st cw artist-albs "artalb"))
       ((and artist-p (eq dtab 'bio))
        (egaf-scroll :key 'art-bio-sc :scroll-id 'ncm-art-bio-sc
                     :width 'fill :flex 1.0 :show-scrollbar t :padding '(6 12 24 0)
          (if (null artist-desc)
              (egaf-ui-empty-state "暂无歌手简介" :icon 'user :style st)
            (egaf-vstack :width 'fill :gap 14.0
              (when (and (stringp (plist-get artist-desc :brief))
                         (not (string-empty-p (plist-get artist-desc :brief))))
                (egaf-vstack :width 'fill :padding 16.0 :gap 8.0 :radius 12.0
                             :bg (egaf-style-get st :surface)
                             :border (egaf-style-get st :border-subtle) :border-width 1.0
                  (egaf-text (format "%s 简介" (or title "歌手")) :size 15.0 :weight 'bold
                             :color (egaf-style-get st :text) :ellipsis nil)
                  (egaf-text (plist-get artist-desc :brief) :width 'fill :size 13.0
                             :color (egaf-style-get st :text-secondary)
                             :wrap t :line-height 1.65)))
              (cl-loop for sec in (plist-get artist-desc :sections) for si from 0 collect
                       (egaf-vstack :key (format "abio-%d" si)
                                    :width 'fill :padding 16.0 :gap 8.0 :radius 12.0
                                    :bg (egaf-style-get st :surface-elevated)
                                    :border (egaf-style-get st :border-subtle) :border-width 1.0
                         (egaf-text (car sec) :size 14.5 :weight 'bold
                                    :color (egaf-style-get st :text) :ellipsis nil)
                         (egaf-text (cdr sec) :width 'fill :size 12.5
                                    :color (egaf-style-get st :text-secondary)
                                    :wrap t :line-height 1.65)))))))
       (t
        (egaf-ncm-ui--render-song-table
         app st songs :detail-filter 'ncm-det-scroll
         (when owned-pl-p det-id)
         dl-p
         multi-on
         (lambda (_tx ty)
           (let ((cur-sc (egaf-untracked (egaf-get app :detail-scrolled))))
             (cond
              ((and can-collapse (not cur-sc) (> ty 120.0)) (egaf-set app :detail-scrolled t))
              ((and cur-sc (< ty 24.0))                    (egaf-set app :detail-scrolled nil)))))
         nil nil kind title))))))

(defun egaf-ncm-ui--render-search (app st cw)
  "Render Search results view (`单曲' / `专辑' / `歌单' / `歌手' / `播客' / `歌词')."
  (let* ((q (egaf-get app :search-query))
         (stab (or (egaf-get app :search-tab) 'songs))
         (songs (egaf-get app :search-songs))
         (albs (egaf-get app :search-albums))
         (pls (egaf-get app :search-playlists))
         (arts (egaf-get app :search-artists))
         (pods (egaf-get app :search-podcasts))
         (lyrs (egaf-get app :search-lyrics))
         (loading (egaf-get app :search-loading))
         (tight (< cw 520.0))
         (pad-h (if (< cw 620.0) 12.0 28.0))
         (cl (egaf-ncm-ui--client app)))
    (egaf-vstack :width 'fill :flex 1.0 :padding (list 6.0 pad-h 8.0 pad-h) :gap 10.0 :overflow 'hidden
      (if tight
          (egaf-vstack :width 'fill :gap 4.0 :flex-shrink 0.0
            (egaf-text (format "搜索「%s」" (or q "")) :size 17.0 :weight 'bold
                       :color (egaf-style-get st :text) :ellipsis t)
            (egaf-text (format "%d 单曲 · %d 专辑 · %d 歌单 · %d 播客"
                               (length songs) (length albs) (length pls) (length pods))
                       :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t))
        (egaf-hstack :width 'fill :align 'center :justify 'between :gap 12.0 :flex-shrink 0.0
          (egaf-text (format "搜索「%s」" (or q "")) :size 20.0 :weight 'bold
                     :color (egaf-style-get st :text) :ellipsis t)
          (egaf-text (format "%d 单曲 · %d 专辑 · %d 歌单 · %d 歌手 · %d 播客"
                             (length songs) (length albs) (length pls) (length arts) (length pods))
                     :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis t)))
      (egaf-ui-tabs (list (list 'songs "单曲" (length songs))
                       (list 'albums "专辑" (length albs))
                       (list 'playlists "歌单" (length pls))
                       (list 'artists "歌手" (length arts))
                       (list 'podcasts "播客" (length pods))
                       (list 'lyrics "歌词" (length lyrs)))
                 :bind :search-tab :id 'ncm-search-tabs
                 :accent (egaf-ncm-ui--accent st) :style st)
      (cond
       ((and loading
             (null (pcase stab
                     ('albums albs)
                     ('playlists pls)
                     ('artists arts)
                     ('podcasts pods)
                     ('lyrics lyrs)
                     (_ songs))))
        (egaf-ncm-ui--render-song-skeletons st 7))
       ((eq stab 'albums)
        (egaf-ncm-ui--render-album-grid
         app st cw albs "srchalb"
         (lambda (_e) (egaf-ncm-api-search-more cl app 'albums))))
       ((eq stab 'playlists)
        (if (null pls)
            (egaf-ui-empty-state "未找到匹配歌单" :icon 'music :style st)
          (egaf-scroll :key 'srch-pl-sc :scroll-id 'ncm-srch-pl-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(0 12 16 0)
                       :on-reach-end (lambda (_e) (egaf-ncm-api-search-more cl app 'playlists))
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 5 160.0) :gap 14.0 :width 'fill
             (cl-loop for pl in pls collect
                      (let ((p pl))
                        (egaf-ui-media-card
                         :key (format "spl-%s" (plist-get p :id)) :style st
                         :image (plist-get p :cover) :aspect-ratio 1.0
                         :top-right-badge (let ((pc (egaf-ncm-api-format-count
                                                     (plist-get p :play-count))))
                                            (unless (string-empty-p pc) (format "▶ %s" pc)))
                         :title (plist-get p :name)
                         :subtitle (format "%d 首" (or (plist-get p :track-count) 0))
                         :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (egaf-ncm-ui--open-playlist app p))
                         :on-play (lambda (_e)
                                    (egaf-ncm-api-play-playlist-id
                                     cl app (plist-get p :id) (plist-get p :name))))))))))
       ((eq stab 'artists)
        (if (null arts)
            (egaf-ui-empty-state "未找到匹配歌手" :icon 'user :style st)
          (egaf-scroll :key 'srch-art-sc :scroll-id 'ncm-srch-art-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(0 12 16 0)
                       :on-reach-end (lambda (_e) (egaf-ncm-api-search-more cl app 'artists))
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 6 135.0) :gap 16.0 :width 'fill
             (cl-loop for a in arts collect
                      (let ((art a))
                        (egaf-vstack
                         :key (format "sart-%s" (plist-get a :id))
                         :width 'fill :align 'center :gap 8.0 :padding '(10 6)
                         :radius 10.0 :cursor 'hand
                         :hover-style (list :bg (egaf-style-get st :surface-hover))
                         :on-click (lambda (_e) (egaf-ncm-ui--open-artist app art))
                         (egaf-ui-avatar (plist-get a :cover) :size 96.0 :style st
                                      :fallback-text (egaf-ncm-ui--initial-char
                                                      (plist-get a :name) "歌"))
                         (egaf-text (plist-get a :name) :size 13.0 :weight 'medium
                                    :color (egaf-style-get st :text) :align 'center :ellipsis t)
                         (egaf-text (format "%d 首单曲" (or (plist-get a :music-size) 0))
                                    :size 11.0 :color (egaf-style-get st :text-muted)
                                    :align 'center :ellipsis nil))))))))
       ((eq stab 'podcasts)
        (if (null pods)
            (egaf-ui-empty-state "未找到匹配播客" :icon 'radio :style st)
          (egaf-scroll :key 'srch-pod-sc :scroll-id 'ncm-srch-pod-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(0 12 16 0)
                       :on-reach-end (lambda (_e) (egaf-ncm-api-search-more cl app 'podcasts))
            (egaf-grid
             :cols (egaf-ncm-ui--cols-for cw 5 160.0) :gap 14.0 :width 'fill
             (cl-loop for pod in pods for pi from 0 collect
                      (let ((p pod))
                        (egaf-ui-media-card
                         :key (format "spod-%s-%d" (or (plist-get p :id) pi) pi)
                         :id (intern (format "ncm-spod-card-%d" pi))
                         :style st
                         :image (plist-get p :cover) :aspect-ratio 1.0
                         :top-right-badge (let ((ep (plist-get p :episodes)))
                                            (when (and ep (> ep 0)) (format "%d 期" ep)))
                         :title (plist-get p :name)
                         :subtitle (or (plist-get p :dj) (plist-get p :category) "播客")
                         :fallback-icon 'radio
                         :show-play-badge t :play-color (egaf-ncm-ui--accent st)
                         :on-click (lambda (_e) (egaf-ncm-ui--open-podcast app p))
                         :on-play (lambda (_e)
                                    (egaf-ncm-api-play-podcast-id
                                     (egaf-ncm-ui--client app) app
                                     (plist-get p :id) (plist-get p :name))))))))))
       ((eq stab 'lyrics)
        (if (null lyrs)
            (egaf-ui-empty-state "未找到匹配歌词" :icon 'music :style st)
          (egaf-scroll :key 'srch-lyr-sc :scroll-id 'ncm-srch-lyr-sc
                       :width 'fill :flex 1.0 :show-scrollbar t :padding '(4 12 18 0)
                       :on-reach-end (lambda (_e) (egaf-ncm-api-search-more cl app 'lyrics))
            (egaf-vstack :width 'fill :gap 10.0
              (cl-loop for s in lyrs for li from 0 collect
                       (let ((idx li) (song s))
                         (egaf-vstack
                          :key (format "slyr-%s-%d" (plist-get song :id) li)
                          :id (intern (format "ncm-slyr-card-%d" li))
                          :width 'fill :padding '(12 14) :gap 6.0 :radius 10.0 :cursor 'hand
                          :bg (egaf-style-get st :surface-elevated)
                          :border (egaf-style-get st :border-subtle) :border-width 1.0
                          :hover-style (list :bg (egaf-style-get st :surface-hover))
                          :on-click (lambda (_e) (egaf-ncm-api-play-songs cl app lyrs idx))
                          (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
                            (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
                              (egaf-text (or (plist-get song :name) "") :size 13.5 :weight 'bold
                                         :color (egaf-style-get st :text) :ellipsis t)
                              (egaf-text (or (plist-get song :artist) "") :size 12.0
                                         :color (egaf-style-get st :text-muted) :ellipsis t))
                            (egaf-text (or (plist-get song :duration-str) "") :size 11.5 :font "tabular"
                                       :color (egaf-style-get st :text-muted) :ellipsis nil))
                          (when-let* ((sn (plist-get song :lyric-snippet)))
                            (unless (string-empty-p sn)
                              (egaf-text sn :width 'fill :size 12.0
                                         :color (egaf-style-get st :text-secondary)
                                         :wrap t :max-lines 2 :line-height 1.45))))))))))
       (t
        (egaf-ncm-ui--render-song-table
         app st songs nil 'ncm-srch-scroll nil nil nil nil
         (lambda (_e) (egaf-ncm-api-search-more cl app 'songs))
         nil 'search (format "搜索单曲 · %s" (or (egaf-get app :search-query) ""))))))))

;;;; Bottom 76px Persistent Player Bar (1:1 `ncm-ref-01-home.png')

(defun egaf-ncm-ui--repeat-icon (rep shuf)
  "Return SDF icon symbol for REPEAT mode and SHUFFLE state."
  (cond (shuf 'shuffle)
        ((eq rep 'single) 'repeat-one)
        (t 'repeat)))

(egaf-defcomponent egaf-ncm-ui--mini-progress (&key vw st)
  "Isolated 2px progress line: ticking `:pos-sec' skips root app re-renders."
  (let* ((app (egaf-use-app))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (max 1.0 (float (or (egaf-get app :dur-sec) 240.0))))
         (frac (max 0.0 (min 1.0 (/ pos dur)))))
    (egaf-box :width 'fill :height 2.0 :dom-ignore t
              :bg (or (egaf-style-get st :track) (egaf-style-get st :border-subtle))
      (egaf-box :width (max 0.0 (* (float vw) frac)) :height 2.0
                :bg (egaf-ncm-ui--accent st)))))

(egaf-defcomponent egaf-ncm-ui--desktop-seek (&key st)
  "Isolated desktop seek slider + elapsed/total labels (0 root renders on tick)."
  (let* ((app (egaf-use-app))
         (cl (egaf-ncm-ui--client app))
         (acc (egaf-ncm-ui--accent st))
         (drag-sig (egaf-use-signal :drag nil))
         (drag-v (egaf-sig-get drag-sig))
         (pos (float (or drag-v (egaf-get app :pos-sec) 0.0)))
         (dur (max 1.0 (float (or (egaf-get app :dur-sec) 240.0)))))
    (egaf-hstack :width 'fill :gap 8.0 :align 'center :dom-ignore t
      (egaf-text (egaf-ncm-api-format-sec pos)
                 :size 10.5 :font "tabular"
                 :color (egaf-style-get st :text-muted) :ellipsis nil)
      (egaf-ui-slider
       :key 'ncm-seek :id 'ncm-seek-slider :style st :flex 1.0
       :value (min dur pos) :min 0.0 :max dur
       :height 14.0 :track-height 3.5 :thumb-size 10.0
       :fill-color acc
       :track-color (or (egaf-style-get st :track) (egaf-style-get st :border))
       :thumb-color acc
       :hover-format-fn #'egaf-ncm-api-format-sec
       :hover-bg (egaf-style-get st :surface-elevated)
       :hover-color (egaf-style-get st :text)
       :on-change (lambda (v) (egaf-sig-set drag-sig (float v)))
       :on-commit (lambda (v)
                    (egaf-sig-set drag-sig nil)
                    (egaf-ncm-api-seek cl app v)))
      (egaf-text (egaf-ncm-api-format-sec dur)
                 :size 10.5 :font "tabular"
                 :color (egaf-style-get st :text-muted) :ellipsis nil))))

(egaf-defcomponent egaf-ncm-ui--sidebar-seek (&key st)
  "Isolated sidebar mini-player seek slider."
  (let* ((app (egaf-use-app))
         (cl (egaf-ncm-ui--client app))
         (acc (egaf-ncm-ui--accent st))
         (drag-sig (egaf-use-signal :drag nil))
         (drag-v (egaf-sig-get drag-sig))
         (pos (float (or drag-v (egaf-get app :pos-sec) 0.0)))
         (dur (max 1.0 (float (or (egaf-get app :dur-sec) 240.0)))))
    (egaf-ui-slider :key 'sb-seek :style st :value (min dur pos) :min 0.0 :max dur
                 :dom-ignore t
                 :height 14.0 :track-height 3.5 :thumb-size 9.0
                 :fill-color acc
                 :track-color (or (egaf-style-get st :track) (egaf-style-get st :border))
                 :thumb-color acc
                 :hover-format-fn #'egaf-ncm-api-format-sec
                 :on-change (lambda (v) (egaf-sig-set drag-sig (float v)))
                 :on-commit (lambda (v)
                              (egaf-sig-set drag-sig nil)
                              (egaf-ncm-api-seek cl app v)))))

(egaf-defcomponent egaf-ncm-ui--lyrics-seek (&key st mode)
  "Isolated lyrics dock seek slider and timestamps for MODE."
  (let* ((app (egaf-use-app))
         (cl (egaf-ncm-ui--client app))
         (drag-sig (egaf-use-signal :drag nil))
         (drag-v (egaf-sig-get drag-sig))
         (pos (float (or drag-v (egaf-get app :pos-sec) 0.0)))
         (dur (max 1.0 (float (or (egaf-get app :dur-sec) 240.0)))))
    (pcase mode
      ('desktop-time
       (egaf-text (format "%s / %s"
                          (egaf-ncm-api-format-sec pos)
                          (egaf-ncm-api-format-sec dur))
                  :dom-ignore t
                  :size 12.0 :font "tabular" :color "#ffffff99" :ellipsis nil))
      ('desktop-bar
       (egaf-ui-slider
        :key 'ncm-lrc-seek :id 'ncm-lrc-seek-slider :style st :dom-ignore t
        :value (min dur pos) :min 0.0 :max dur
        :height 14.0 :track-height 3.0 :thumb-size 10.0
        :fill-color "#7DD3FC" :track-color "#ffffff22" :thumb-color "#ffffff"
        :hover-format-fn #'egaf-ncm-api-format-sec
        :hover-bg "#0b1220e8" :hover-color "#ffffff"
        :on-change (lambda (v) (egaf-sig-set drag-sig (float v)))
        :on-commit (lambda (v)
                     (egaf-sig-set drag-sig nil)
                     (egaf-ncm-api-seek cl app v))))
      (_
       (egaf-vstack :width 'fill :gap 4.0 :dom-ignore t
         (egaf-ui-slider
          :key 'ncm-lrc-seek :id 'ncm-lrc-seek-slider :style st
          :value (min dur pos) :min 0.0 :max dur
          :height 14.0 :track-height 3.0 :thumb-size 10.0
          :fill-color "#7DD3FC"
          :track-color (if (eq mode 'mobile) "#ffffff26" "#ffffff22")
          :thumb-color "#ffffff"
          :hover-format-fn #'egaf-ncm-api-format-sec
          :hover-bg "#0b1220e8" :hover-color "#ffffff"
          :on-change (lambda (v) (egaf-sig-set drag-sig (float v)))
          :on-commit (lambda (v)
                       (egaf-sig-set drag-sig nil)
                       (egaf-ncm-api-seek cl app v)))
         (egaf-hstack :width 'fill :justify 'between :align 'center
           (egaf-text (egaf-ncm-api-format-sec pos)
                      :size 10.5 :font "tabular" :color "#ffffff88" :ellipsis nil)
           (egaf-text (egaf-ncm-api-format-sec dur)
                      :size 10.5 :font "tabular" :color "#ffffff88" :ellipsis nil)))))))

(defun egaf-ncm-ui--render-player-bar (app st vw)
  "Render responsive bottom player bar: 56px mobile, 68px tablet, 76px desktop."
  (let* ((song (egaf-get app :current-song))
         (pstate (egaf-get app :play-state))
         (playing (eq pstate 'playing))
         (vol (float (or (egaf-get app :volume) 70.0)))
         (rep (egaf-get app :repeat-mode))
         (shuf (egaf-get app :shuffle))
         (q (egaf-get app :queue))
         (liked (and song (egaf-ncm-ui--liked-p (plist-get song :id) (egaf-get app :liked-ids))))
         (pref-q (or (egaf-get app :audio-quality) (and song (plist-get song :level)) "lossless"))
         (em-p (eq (egaf-style-get st :palette) 'emacs))
         (acc (egaf-ncm-ui--accent st))
         (acc-fg (egaf-ncm-ui--accent-fg st))
         (pill-bg (egaf-ncm-ui--pill-bg st))
         (like-col (egaf-ncm-ui--like-color st))
         (bar-bg (or (egaf-style-get st :surface-chrome) (egaf-style-get st :surface)))
         (bar-bd (or (egaf-style-get st :border-chrome) (egaf-style-get st :border-subtle)))
         (disc-bg (if em-p (egaf-style-get st :surface-2) "#191A1F"))
         (disc-bd (if em-p (egaf-style-get st :border) "#333640"))
         (disc-in (if em-p (egaf-style-get st :surface-hover) "#2D303A"))
         (mobile-p (< vw 540.0))
         (tablet-p (and (>= vw 540.0) (< vw 900.0)))
         (cl (egaf-ncm-ui--client app))
         (open-lyrics
          (lambda (_e)
            (egaf-set app :lyrics-open t)
            (when (and song (plist-get song :id))
              (egaf-ncm-api-load-lyric cl app (plist-get song :id)))))
         (song-dom-item
          (when song
            (list :collection 'current-song
                  :item-id (plist-get song :id)
                  :index 0
                  :object song))))
    (cond
     ;; Mobile (< 540px): Sleek 56px iOS Mini Player with top 2px progress line
     (mobile-p
      (egaf-vstack
       :key 'ncm-player-bar :id 'ncm-player-bar
       :width 'fill :height 56.0 :flex-shrink 0.0
       :bg bar-bg :border-top (list 1.0 bar-bd)
       (egaf-ncm-ui--mini-progress :key 'ncm-mprog :vw vw :st st)
       (egaf-hstack :width 'fill :height 54.0 :padding '(0 10) :gap 10.0
                    :align 'center :justify 'between
         (egaf-hstack :id 'ncm-vinyl-btn :flex 1.0 :height 54.0 :gap 10.0
                      :dom-item song-dom-item
                      :align 'center :overflow 'hidden :cursor 'hand
                      :tooltip "展开歌词页 (l)"
                      :on-click open-lyrics
           (egaf-zstack :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
                        :align 'center :justify 'center
                        :bg disc-bg :border disc-bd :border-width 1.2
             (egaf-ui-avatar (and song (plist-get song :cover))
                          :size 28.0 :style st :bg disc-in :fallback-icon 'disc))
           (egaf-vstack :flex 1.0 :gap 2.0 :justify 'center :overflow 'hidden
             (egaf-text (or (and song (plist-get song :name)) "未在播放")
                        :size 13.0 :weight 'medium
                        :color (egaf-style-get st :text) :ellipsis t)
             (when (and song (not (string-empty-p (or (plist-get song :artist) ""))))
               (egaf-text (plist-get song :artist)
                          :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t))))
         (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
           (egaf-box :id 'ncm-play-btn
                     :width 34.0 :height 34.0 :radius 999.0 :flex-shrink 0.0
                     :bg pill-bg
                     :hover-style (list :bg (egaf-style-get st :cta-hover))
                     :active-style (list :bg (egaf-style-get st :cta-active))
                     :align 'center :justify 'center :cursor 'hand
                     :tooltip "播放/暂停 (SPC)"
                     :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
             (egaf-icon (if playing 'pause 'play) :size 14.0 :color acc-fg))
           (egaf-ui-icon-button
            'skip-next :id 'ncm-next-btn :size 28.0 :variant 'ghost :style st
            :tooltip "下一首 (n)"
            :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))
           (egaf-ui-icon-button
            'menu :id 'ncm-queue-btn :size 28.0 :variant 'ghost :style st
            :active (egaf-get app :queue-open) :active-color acc
            :tooltip "播放列表 (u)"
            :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app)))))))
     ;; Tablet (540..899px): Clean 68px 2-zone bar with top progress line
     (tablet-p
      (egaf-vstack
       :key 'ncm-player-bar :id 'ncm-player-bar
       :width 'fill :height 68.0 :flex-shrink 0.0
       :bg bar-bg :border-top (list 1.0 bar-bd)
       (egaf-ncm-ui--mini-progress :key 'ncm-tprog :vw vw :st st)
       (egaf-hstack :width 'fill :height 66.0 :padding '(0 14) :gap 12.0
                    :align 'center :justify 'between
         (egaf-hstack :id 'ncm-vinyl-btn :flex 1.0 :height 66.0 :gap 10.0
                      :dom-item song-dom-item
                      :align 'center :overflow 'hidden :cursor 'hand
                      :tooltip "展开黑胶歌词页 (l)"
                      :on-click open-lyrics
           (egaf-zstack :width 44.0 :height 44.0 :radius 999.0 :flex-shrink 0.0
                        :align 'center :justify 'center
                        :bg disc-bg :border disc-bd :border-width 1.5
             (egaf-ui-avatar (and song (plist-get song :cover))
                          :size 30.0 :style st :bg disc-in :fallback-icon 'disc))
           (egaf-vstack :flex 1.0 :gap 3.0 :justify 'center :overflow 'hidden
             (egaf-hstack :width 'fill :gap 5.0 :align 'center :overflow 'hidden
               (when (and song (plist-get song :vip))
                 (egaf-ncm-ui--micro-tag "VIP" acc))
               (egaf-text (or (and song (plist-get song :name)) "未在播放")
                          :size 13.5 :weight 'medium
                          :color (egaf-style-get st :text) :ellipsis t))
             (when (and song (not (string-empty-p (or (plist-get song :artist) ""))))
               (egaf-text (plist-get song :artist)
                          :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t))))
         (egaf-hstack :gap 10.0 :align 'center :flex-shrink 0.0
           (egaf-ui-icon-button
            'skip-prev :id 'ncm-prev-btn :size 28.0 :variant 'ghost :style st
            :tooltip "上一首 (p)"
            :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
           (egaf-box :id 'ncm-play-btn
                     :width 36.0 :height 36.0 :radius 999.0 :flex-shrink 0.0
                     :bg pill-bg
                     :hover-style (list :bg (egaf-style-get st :cta-hover))
                     :active-style (list :bg (egaf-style-get st :cta-active))
                     :align 'center :justify 'center :cursor 'hand
                     :tooltip "播放/暂停 (SPC)"
                     :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
             (egaf-icon (if playing 'pause 'play) :size 15.0 :color acc-fg))
           (egaf-ui-icon-button
            'skip-next :id 'ncm-next-btn :size 28.0 :variant 'ghost :style st
            :tooltip "下一首 (n)"
            :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))
           (egaf-box :id 'ncm-lyric-btn
                     :width 26.0 :height 26.0 :radius 6.0 :flex-shrink 0.0
                     :align 'center :justify 'center :cursor 'hand
                     :tooltip "全屏黑胶歌词 (l)"
                     :hover-style (list :bg (egaf-style-get st :surface-hover))
                     :on-click (lambda (_e)
                                 (egaf-update app :lyrics-open #'not)
                                 (when (and song (plist-get song :id))
                                   (egaf-ncm-api-load-lyric cl app (plist-get song :id))))
             (egaf-text "词" :size 13.0 :weight 'medium
                        :color (if (egaf-get app :lyrics-open)
                                   acc
                                 (egaf-style-get st :text-secondary))
                        :ellipsis nil))
           (egaf-ui-icon-button
            'menu :id 'ncm-queue-btn :size 28.0 :variant 'ghost :style st
            :active (egaf-get app :queue-open) :active-color acc
            :tooltip "播放列表 (u)"
            :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app)))))))
     ;; Desktop (>= 900px): Full 76px 3-column NetEase 3.1 desktop player bar
     (t
      (let ((compact-desk (< vw 1140.0)))
        (egaf-grid
         :key 'ncm-player-bar :id 'ncm-player-bar
         :cols (if compact-desk
                   '((:fr 0.9) (:minmax 240.0 (:fr 1.1)) (:fr 1.0))
                 '((:fr 1) (:minmax 260.0 (:fr 1.25)) (:fr 1)))
         :width 'fill :height 76.0
         :padding (if compact-desk '(0 14) '(0 20))
         :gap (if compact-desk 10.0 12.0) :flex-shrink 0.0
         :bg bar-bg
         :border-top (list 1.0 bar-bd)
         (list
          ;; Left: 50x50 dark vinyl disc + Title/Artist
          (egaf-hstack :width 'fill :height 76.0 :gap 12.0 :align 'center :overflow 'hidden
            (egaf-zstack
             :id 'ncm-vinyl-btn :width 50.0 :height 50.0 :radius 999.0 :flex-shrink 0.0
             :align 'center :justify 'center
             :bg disc-bg :border disc-bd :border-width 1.5
             :cursor 'hand :tooltip "展开黑胶歌词页 (l)"
             :on-click open-lyrics
             (egaf-ui-avatar (and song (plist-get song :cover))
                          :size 34.0 :style st :bg disc-in :fallback-icon 'disc))
            (egaf-vstack :flex 1.0 :gap 3.0 :justify 'center :overflow 'hidden
                         :dom-item song-dom-item
              (egaf-hstack :width 'fill :gap 5.0 :align 'center :overflow 'hidden
                (when (and song (plist-get song :vip))
                  (egaf-ncm-ui--micro-tag "VIP" acc))
                (egaf-text (or (and song (plist-get song :name)) "未在播放")
                           :size 13.5 :weight 'medium
                           :color (egaf-style-get st :text) :ellipsis t))
              (when (and song (not (string-empty-p (or (plist-get song :artist) ""))))
                (egaf-text (plist-get song :artist)
                           :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t))))
          ;; Center: Transport controls + Seek slider
          (egaf-vstack :width 'fill :height 76.0 :align 'center :justify 'center :gap 8.0
            (egaf-hstack :gap (if compact-desk 14.0 18.0) :align 'center :justify 'center
              (egaf-ui-icon-button
               (if liked 'heart-filled 'heart)
               :id 'ncm-like-btn :size 26.0 :variant 'ghost :style st
               :active liked :active-color like-col
               :tooltip "红心喜欢 (f)"
               :on-click (lambda (_e)
                           (when song (egaf-ncm-api-toggle-like cl app (plist-get song :id)))))
              (egaf-ui-icon-button
               'skip-prev :id 'ncm-prev-btn :size 28.0 :variant 'ghost :style st
               :tooltip "上一首 (p)"
               :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
              (egaf-box :id 'ncm-play-btn
                        :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
                        :bg pill-bg
                        :hover-style (list :bg (egaf-style-get st :cta-hover))
                        :active-style (list :bg (egaf-style-get st :cta-active))
                        :shadow (list :blur 10.0 :dy 2.0 :color (egaf-color-alpha acc 0.26))
                        :align 'center :justify 'center :cursor 'hand
                        :tooltip "播放/暂停 (SPC)"
                        :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
                (egaf-icon (if playing 'pause 'play) :size 16.0 :color acc-fg))
              (egaf-ui-icon-button
               'skip-next :id 'ncm-next-btn :size 28.0 :variant 'ghost :style st
               :tooltip "下一首 (n)"
               :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))
              (egaf-ui-icon-button
               (egaf-ncm-ui--repeat-icon rep shuf)
               :id 'ncm-repeat-btn :size 26.0 :variant 'ghost :style st
               :active (or shuf (not (eq rep 'off)))
               :active-color acc
               :tooltip (cond (shuf "随机播放 (r)")
                              ((eq rep 'single) "单曲循环 (r)")
                              ((eq rep 'list) "列表循环 (r)")
                              (t "顺序播放 (r)"))
               :on-click (lambda (_e) (egaf-ncm-api-cycle-repeat cl app))))
            (egaf-ncm-ui--desktop-seek :key 'ncm-dseek :st st))
          ;; Right: [倍速/定时] + [无损] + 评 + 词 + Queue Drawer + Volume
          (egaf-hstack :width 'fill :height 76.0
                       :gap (if compact-desk 6.0 9.0) :align 'center :justify 'end
            (let* ((spd (or (egaf-get app :playback-speed) 1.0))
                   (slp (egaf-get app :sleep-mode))
                   (eqp (or (egaf-get app :eq-preset) 'flat))
                   (spd-act (or slp
                                (not (eq eqp 'flat))
                                (> (abs (- (float spd) 1.0)) 0.02))))
              (egaf-box :id 'ncm-speed-btn :padding '(2 6) :radius 4.0 :flex-shrink 0.0
                        :border (if spd-act acc (egaf-style-get st :border-strong))
                        :border-width 1.0
                        :cursor 'hand :tooltip "倍速、均衡器 (EQ) 与定时关闭"
                        :hover-style (list :bg (egaf-style-get st :surface-hover)
                                           :border acc)
                        :active-style (list :bg (egaf-style-get st :surface-active))
                        :on-click (lambda (ev) (egaf-ncm-ui--open-speed-sleep-menu app ev))
                (egaf-text (egaf-ncm-ui--speed-label spd slp eqp)
                           :size 10.5 :font "tabular"
                           :color (if spd-act acc (egaf-style-get st :text-secondary))
                           :ellipsis nil)))
            (egaf-box :id 'ncm-quality-btn :padding '(2 6) :radius 4.0 :flex-shrink 0.0
                      :border (egaf-style-get st :border-strong) :border-width 1.0
                      :cursor 'hand :tooltip "切换播放音质 (a)"
                      :hover-style (list :bg (egaf-style-get st :surface-hover)
                                         :border acc)
                      :active-style (list :bg (egaf-style-get st :surface-active))
                      :on-click (lambda (ev) (egaf-ncm-ui--open-quality-menu app ev))
              (egaf-text (egaf-ncm-ui--quality-tag pref-q)
                         :size 10.5 :color (egaf-style-get st :text-secondary) :ellipsis nil))
            (egaf-ui-icon-button
             'comment :id 'ncm-comment-btn :size 26.0 :variant 'ghost :style st
             :active (egaf-get app :comments-open) :active-color acc
             :tooltip "歌曲评论 (c)"
             :on-click (lambda (_e)
                         (if (egaf-untracked (egaf-get app :comments-open))
                             (egaf-batch
                               (egaf-set app :comments-open nil)
                               (egaf-set app :comment-reply-target nil))
                           (when song (egaf-ncm-ui--open-comments app song)))))
            (egaf-box :id 'ncm-lyric-btn
                      :width 26.0 :height 26.0 :radius 6.0 :flex-shrink 0.0
                      :align 'center :justify 'center
                      :cursor 'hand :tooltip "全屏黑胶歌词 (l)"
                      :hover-style (list :bg (egaf-style-get st :surface-hover))
                      :on-click (lambda (_e)
                                  (egaf-update app :lyrics-open #'not)
                                  (when (and song (plist-get song :id))
                                    (egaf-ncm-api-load-lyric cl app (plist-get song :id))))
              (egaf-text "词" :size 13.5 :weight 'medium
                         :color (if (egaf-get app :lyrics-open)
                                    acc
                                  (egaf-style-get st :text-secondary))
                         :ellipsis nil))
            (egaf-hstack :id 'ncm-queue-btn :gap 3.0 :align 'center :padding '(3 6)
                         :radius 6.0 :flex-shrink 0.0 :cursor 'hand :tooltip "播放列表 (u)"
                         :hover-style (list :bg (egaf-style-get st :surface-hover))
                         :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app))
              (egaf-icon 'menu :size 15.0
                         :color (if (egaf-get app :queue-open)
                                    acc
                                  (egaf-style-get st :text-secondary)))
              (when (consp q)
                (egaf-text (format "%d" (length q)) :size 10.5 :font "tabular"
                           :color (egaf-style-get st :text-muted) :ellipsis nil)))
            (if compact-desk
                (egaf-ui-icon-button
                 (if (<= vol 0.5) 'volume-mute 'volume)
                 :id 'ncm-mute-btn :size 24.0 :variant 'ghost :style st :tooltip "调节音量"
                 :on-click (lambda (ev) (egaf-ncm-ui--open-volume-menu app ev)))
              (list
               (egaf-ui-icon-button
                (if (<= vol 0.5) 'volume-mute 'volume)
                :id 'ncm-mute-btn :size 24.0 :variant 'ghost :style st :tooltip "静音/恢复"
                :on-click (lambda (_e) (egaf-ncm-ui--toggle-mute app)))
               (egaf-box :width 72.0 :flex-shrink 0.0
                 (egaf-ui-slider
                  :key 'ncm-vol :id 'ncm-vol-slider :style st
                  :value vol :min 0.0 :max 100.0
                  :height 16.0 :track-height 3.5 :thumb-size 9.0
                  :fill-color acc
                  :track-color (or (egaf-style-get st :track) (egaf-style-get st :border))
                  :thumb-color (if em-p acc "#ffffff")
                  :on-change (lambda (v) (egaf-set app :volume (float v)))
                  :on-commit (lambda (v) (egaf-ncm-api-set-volume cl app v))))))))))))))

(egaf-defcomponent egaf-ncm-ui--player-bar (&key st vw)
  "Isolated bottom player bar skipping re-render & layout across `:nav' switches."
  (egaf-ncm-ui--render-player-bar (egaf-use-app) st vw))

;;;; Right Slide-Over Queue Drawer (`egaf-ui-drawer' + `egaf-ui-reorder-list')

(defun egaf-ncm-ui--render-queue-drawer (app st)
  "Render the flush right slide-over Play Queue drawer with drag-to-reorder."
  (let* ((open (egaf-get app :queue-open))
         (q (and open (egaf-get app :queue)))
         (cur (and open (egaf-get app :current-song)))
         (cur-id (and cur (plist-get cur :id)))
         (playing-now (and open (eq (egaf-get app :play-state) 'playing)))
         (cl (egaf-ncm-ui--client app)))
    (egaf-ui-drawer
     open
     :key 'ncm-qdrawer :id 'ncm-queue-drawer
     :side 'right :width 364.0 :z 220 :style st
     :title "播放列表"
     :subtitle (format "共 %d 首 · 拖拽调序" (length q))
     :header-right
     (when (consp q)
       (egaf-ui-button "清空" :icon 'trash :variant 'ghost :size 'xs :style st
                    :on-click (lambda (_e) (egaf-ncm-api-queue-clear cl app))))
     :on-close (lambda () (egaf-set app :queue-open nil))
     :body
     (when open
       (if (null q)
           (egaf-ui-empty-state "播放列表为空" :subtitle "点击任意歌曲开始播放" :icon 'music :style st)
         (egaf-scroll
          :key 'ncm-q-scroll :scroll-id 'ncm-q-scroll
          :width 'fill :flex 1.0 :show-scrollbar t :padding '(6 14 10 8)
          (egaf-ui-reorder-list
           :key 'ncm-q-reorder :id 'ncm-q-reorder :style st
           :items q :item-height 50.0 :gap 2.0
           :dom-collection 'queue
           :dom-title "播放列表 (Play Queue)"
           :dom-id :id
           :dom-selected-id cur-id
           :dom-scroll-id 'ncm-q-scroll
           :dom-editable t
           :dom-format-item (lambda (s idx)
                              (egaf-ncm-dom-format-song s idx cur-id))
           :on-activate (lambda (_s _id idx)
                          (egaf-ncm-api-queue-jump cl app idx))
           :on-dom-commit (lambda (diff rb)
                            (egaf-ncm-dom-commit-queue cl app diff rb))
           :on-reorder (lambda (from to)
                         (egaf-ncm-api-queue-move cl app from to))
           :render-item
           (lambda (s qi _dragging)
             (let* ((idx qi)
                    (is-cur (egaf-ncm-ui--id-equal cur-id (plist-get s :id))))
               (egaf-hstack
                :key (format "qi-%d-%s" qi (plist-get s :id))
                :width 'fill :height 50.0 :padding '(0 8) :gap 8.0
                :radius 8.0 :align 'center
                :bg (when is-cur (egaf-style-get st :accent-soft))
                :hover-style (unless is-cur
                               (list :bg (egaf-style-get st :surface-hover)))
                :on-click (lambda (_e) (egaf-ncm-api-queue-jump cl app idx))
                (if is-cur
                    (egaf-ncm-ui--eq-bars :key (format "qeq-%d-%s" qi (plist-get s :id))
                                              :playing playing-now
                                              :color (egaf-ncm-ui--accent st)
                                              :height 12.0)
                  (egaf-icon 'menu :size 11.0 :color (egaf-style-get st :text-subtle)))
                (egaf-image (or (plist-get s :cover) "")
                            :width 36.0 :height 36.0 :radius 6.0
                            :fallback-bg (egaf-style-get st :surface-2)
                            :fallback-icon 'music)
                (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                  (egaf-text (plist-get s :name) :size 13.0
                             :weight (if is-cur 'bold 'normal)
                             :color (if is-cur (egaf-ncm-ui--accent st)
                                      (egaf-style-get st :text))
                             :ellipsis t)
                  (egaf-text (plist-get s :artist) :size 11.0
                             :color (egaf-style-get st :text-muted) :ellipsis t))
                (egaf-text (or (plist-get s :duration-str) "")
                           :size 11.0 :font "tabular"
                           :color (egaf-style-get st :text-muted) :ellipsis nil)
                (egaf-ui-icon-button
                 'close :size 22.0 :variant 'ghost :style st
                 :on-click (lambda (ev)
                             (egaf-stop-propagation ev)
                             (egaf-ncm-api-queue-remove cl app idx)))))))))))))

;;;; Full-Screen Black Vinyl & Synced Lyrics Overlay (1:1 `ncm-ref-07-player.png')

(egaf-defcomponent egaf-ncm-ui--vinyl-turntable (&key cover playing)
  "Zero-layout 60 FPS GPU-rotated black vinyl disc + damped-spring tonearm.
Spins continuously at 18 deg/s via O(1) `egaf-scene-patch-item' (0 layout /
0 reconcile / 0 GC), holds exact angle when paused, and stops when parked."
  (let* ((app (egaf-use-app))
         (angle-cell (egaf-use-memo :angle-cell nil (lambda () (list 0.0))))
         (arm-sig (egaf-use-signal :arm (if playing 1.0 0.0)))
         (vel-cell (egaf-use-memo :arm-vel nil (lambda () (list 0.0))))
         (angle (car angle-cell))
         (arm (max -0.08 (min 1.08 (float (or (egaf-sig-get arm-sig) 0.0)))))
         (arm-end-x (+ 238.0 (* (- 212.0 238.0) arm)))
         (arm-end-y (+ 74.0 (* (- 112.0 74.0) arm))))
    (egaf-use-effect
     :vinyl-spin
     (list playing egaf-motion-enabled)
     (lambda ()
       (if (or (not egaf-motion-enabled)
               (egaf-ncm-api--mock-p)
               (not (and app (egaf-live-p app))))
           nil
         (let* ((target-arm (if playing 1.0 0.0))
                (cur-arm (float (or (egaf-sig-peek arm-sig) 0.0)))
                (need-tick (or playing (> (abs (- target-arm cur-arm)) 0.005)))
                (tick-ref nil))
           (when need-tick
             (setq tick-ref
                   (egaf-animation-tick
                    (lambda (dt _elapsed)
                      (if (not (and app (egaf-live-p app)))
                          (when tick-ref (egaf-animation-stop tick-ref))
                        (let ((buf (egaf-app-buffer app)))
                          (when (and (buffer-live-p buf) (get-buffer-window buf t))
                            (let* ((step (min 0.12 (max 0.004 (float dt))))
                                   (a (float (or (egaf-sig-peek arm-sig) 0.0)))
                                   (v (car vel-cell))
                                   (arm-moving (or (> (abs (- target-arm a)) 0.004)
                                                   (> (abs v) 0.02)))
                                   (settled (not arm-moving)))
                              ;; 1. O(1) GPU compositor rotation: ZERO reconcile/layout!
                              (when playing
                                (let ((next-deg (mod (+ (float (or (car angle-cell) 0.0))
                                                        (* step 18.0))
                                                     360.0)))
                                  (setcar angle-cell next-deg)
                                  (egaf-scene-patch-item
                                   app 'ncm-vinyl-cover-img :rotation next-deg)))
                              ;; 2. Tonearm spring runs only for ~0.4s on play/pause toggle
                              (when arm-moving
                                (let ((h (* 0.5 step)))
                                  (dotimes (_ 2)
                                    (let ((acc (- (* 140.0 (- target-arm a)) (* 17.5 v))))
                                      (setq v (+ v (* acc h))
                                            a (+ a (* v h)))))
                                  (when (and (< (abs (- target-arm a)) 0.004)
                                             (< (abs v) 0.02))
                                    (setq a target-arm v 0.0 settled t))
                                  (setcar vel-cell v)
                                  (when (> (abs (- a (float (or (egaf-sig-peek arm-sig) 0.0)))) 0.0005)
                                    (egaf-sig-set arm-sig a))))
                              (when (and (not playing) settled tick-ref)
                                (egaf-animation-stop tick-ref)))))))
                    :interval 0.016
                    :name 'ncm-vinyl)))
           (lambda ()
             (when tick-ref
               (egaf-animation-stop tick-ref)))))))
    (egaf-zstack
     :key 'ncm-vinyl-turntable :id 'ncm-vinyl-turntable :dom-ignore t
     :width 320.0 :height 330.0 :align 'center :justify 'center
     ;; 1. Static concentric black vinyl grooves + outer glass halo
     (egaf-vector
      :key 'vinyl-platter :width 320.0 :height 330.0 :view-box '(0 0 320 330)
      :render
      (lambda (_w _h)
        (let ((cx 160.0) (cy 190.0))
          (list
           ;; Soft glass halo ring
           (list :circle :cx cx :cy cy :r 132.0 :fill "#ffffff12" :stroke "#ffffff20" :line-width 1.5)
           ;; Deep black vinyl body
           (list :circle :cx cx :cy cy :r 122.0 :fill "#111216" :stroke "#252830" :line-width 2.0)
           ;; Concentric micro-grooves
           (list :circle :cx cx :cy cy :r 114.0 :stroke "#ffffff10" :line-width 1.0)
           (list :circle :cx cx :cy cy :r 106.0 :stroke "#ffffff0d" :line-width 1.0)
           (list :circle :cx cx :cy cy :r 98.0  :stroke "#ffffff10" :line-width 1.0)
           (list :circle :cx cx :cy cy :r 90.0  :stroke "#ffffff0d" :line-width 1.0)
           (list :circle :cx cx :cy cy :r 82.0  :stroke "#ffffff14" :line-width 1.0)))))
     ;; 2. Hardware-rotated circular album cover on the vinyl platter
     (egaf-box :position 'absolute :left 82.0 :top 112.0
               :width 156.0 :height 156.0 :radius 999.0 :overflow 'hidden
       (egaf-ui-avatar cover :id 'ncm-vinyl-cover :size 156.0 :rotation angle
                    :bg "#1F2937" :fallback-icon 'music
                    :ring-color "#090A0D" :ring-width 3.0))
     ;; 3. Smooth spring-pivoting metallic tonearm layered ABOVE the vinyl platter
     (egaf-vector
      :key 'vinyl-tonearm :position 'absolute :left 0.0 :top 0.0
      :width 320.0 :height 330.0 :view-box '(0 0 320 330)
      :pointer-events 'none
      :render
      (lambda (_w _h)
        (list
         ;; Tonearm pivot base (metallic concentric counterweight)
         (list :circle :cx 160.0 :cy 26.0 :r 14.0 :fill "#ffffff26" :stroke "#ffffff44" :line-width 1.2)
         (list :circle :cx 160.0 :cy 26.0 :r 8.5  :fill "#e2e8f0")
         (list :circle :cx 160.0 :cy 26.0 :r 3.5  :fill "#64748b")
         ;; Smoothly curved metallic tonearm + angled cartridge head
         (list :polyline
               :points (list (list 160.0 26.0)
                             (list (+ 160.0 (* 0.25 (- arm-end-x 160.0)))
                                   (+ 26.0 (* 0.36 (- arm-end-y 26.0))))
                             (list (+ 160.0 (* 0.56 (- arm-end-x 160.0)))
                                   (+ 26.0 (* 0.72 (- arm-end-y 26.0))))
                             (list (+ 160.0 (* 0.82 (- arm-end-x 160.0)))
                                   (+ 26.0 (* 0.92 (- arm-end-y 26.0))))
                             (list arm-end-x arm-end-y))
               :stroke "#f1f5f9" :line-width 4.0)
         (list :rect :x (- arm-end-x 6.0) :y (- arm-end-y 4.5)
               :w 15.0 :h 9.0 :r 3.5 :fill "#cbd5e1" :stroke "#ffffff" :line-width 1.0)))))))

(egaf-defcomponent egaf-ncm-ui--yrc-line (&key words off mobile-p)
  "Isolated per-word karaoke YRC active line subscribing to `:pos-sec'."
  (let* ((app (egaf-use-app))
         (pos (+ (float (or (egaf-get app :pos-sec) 0.0)) (float (or off 0.0))))
         (runs nil))
    (dolist (w words)
      (let* ((ws (nth 0 w))
             (wd (nth 1 w))
             (wt (or (nth 2 w) ""))
             (sung (and (numberp ws) (numberp wd)
                        (>= pos (+ ws (* 0.35 wd))))))
        (if (and runs (eq (caar runs) sung))
            (setcdr (car runs) (concat (cdar runs) wt))
          (push (cons sung wt) runs))))
    (let ((spans
           (mapcar (lambda (r)
                     (list :text (cdr r)
                           :color (if (car r) "#7DD3FC" "#ffffffaa")
                           :weight 'bold))
                   (nreverse runs))))
      (apply #'egaf-rich-text
             :width 'fill
             :size (if mobile-p 17.5 19.0)
             :line-height 1.45
             spans))))

(egaf-defcomponent egaf-ncm-ui--lyrics-scroller (&key mobile-p)
  "Isolated synced lyrics scroll list (LRC + bilingual + romaji + YRC karaoke)."
  (let* ((app (egaf-use-app))
         (cl (egaf-ncm-ui--client app))
         (lines (egaf-get app :lyric-lines))
         (trans (egaf-get app :lyric-trans))
         (roma (egaf-get app :lyric-roma))
         (yrc (egaf-get app :lyric-yrc))
         (show-trans (egaf-get app :show-lyric-trans))
         (show-roma (egaf-get app :show-lyric-roma))
         (off (float (or (egaf-get app :lyric-offset) 0.0)))
         (act-comp (egaf-use-computed
                    :act-idx
                    (lambda ()
                      (let* ((ls (egaf-get app :lyric-lines))
                             (lo (float (or (egaf-get app :lyric-offset) 0.0)))
                             (ps (+ (float (or (egaf-get app :pos-sec) 0.0)) lo)))
                        (egaf-ncm-api-active-lyric-index ls ps)))))
         (act-i (egaf-sig-get act-comp)))
    (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
      (egaf-box :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
        (egaf-ncm-dom-lyrics-nodes app act-i))
      (egaf-scroll
       :key 'ncm-lrc-scroll :scroll-id 'ncm-lrc-scroll
       :width 'fill :flex 1.0 :show-scrollbar t
       :padding (if mobile-p '(8 4 28 0) '(12 14 40 0))
       (if (null lines)
           (egaf-text "纯音乐或暂无滚动歌词" :size 15.0 :color "#ffffff77")
         (egaf-vstack :width 'fill :gap (if mobile-p 14.0 16.0)
           (cl-loop for ln in lines for li from 0 collect
                    (let* ((sec (car ln))
                           (txt (cdr ln))
                           (t-txt (and show-trans
                                       (egaf-ncm-api-lyric-trans-at trans sec)))
                           (r-txt (and show-roma
                                       (egaf-ncm-api-lyric-trans-at roma sec)))
                           (is-act (and (>= act-i 0) (= li act-i)))
                           (dist (if (>= act-i 0) (abs (- li act-i)) (1+ li)))
                           (yrc-words (and is-act (consp yrc)
                                           (cl-find-if
                                            (lambda (yl)
                                              (<= (abs (- (car yl) sec)) 0.6))
                                            yrc))))
                      (egaf-vstack
                       :key (format "lrc-%d" li)
                       :id (intern (format "ncm-lrc-ln-%d" li))
                       :dom-item (list :collection 'lyrics
                                       :item-id li
                                       :index li
                                       :object (list :id li :index li :time sec
                                                     :text txt :trans t-txt))
                       :width 'fill :gap 4.0 :cursor 'hand
                       :on-click (lambda (_e)
                                   (egaf-ncm-api-seek cl app (max 0.0 (- sec off))))
                       (if (and is-act yrc-words (consp (nth 2 yrc-words)))
                           (egaf-ncm-ui--yrc-line
                            :key (format "yrc-%d" li)
                            :words (nth 2 yrc-words)
                            :off off
                            :mobile-p mobile-p)
                         (egaf-text
                          txt
                          :size (if is-act (if mobile-p 17.5 19.0) (if mobile-p 14.0 15.5))
                          :weight (if is-act 'bold 'normal)
                          :color (cond (is-act "#ffffff")
                                       ((<= dist 2) "#ffffff8c")
                                       (t "#ffffff44"))
                          :wrap t :line-height 1.45))
                       (when (and (stringp r-txt) (not (string-empty-p r-txt)))
                         (egaf-text
                          r-txt
                          :size (if is-act 12.5 11.0)
                          :color (if is-act "#7DD3FCcc" "#ffffff4c")
                          :wrap t :line-height 1.32))
                       (when (and (stringp t-txt) (not (string-empty-p t-txt)))
                         (egaf-text
                          t-txt
                          :size (if is-act 13.5 12.0)
                          :color (if is-act "#ffffffbb" "#ffffff55")
                          :wrap t :line-height 1.38)))))))))))

(egaf-defcomponent egaf-ncm-ui--ambient-backdrop (&key target-bg vw vh)
  "Smooth 0.45s ambient gradient crossfade backdrop on track change."
  (let* ((app (egaf-use-app))
         (c1 (or (nth 2 target-bg) "#1E4968"))
         (c2 (or (nth 3 target-bg) "#0F2638"))
         (prev-cell (egaf-use-memo :prev-cols nil (lambda () (list c1 c2 c1 c2))))
         (prog-sig (egaf-use-signal :fade 1.0)))
    (egaf-sig-get prog-sig)
    (egaf-use-effect
     :ambient-fade (list c1 c2)
     (lambda ()
       (let ((last-to1 (nth 2 prev-cell))
             (last-to2 (nth 3 prev-cell)))
         (unless (and (equal last-to1 c1) (equal last-to2 c2))
           (setcar prev-cell last-to1)
           (setcar (nthcdr 1 prev-cell) last-to2)
           (setcar (nthcdr 2 prev-cell) c1)
           (setcar (nthcdr 3 prev-cell) c2)
           (if (and egaf-motion-enabled app (egaf-live-p app))
               (progn
                 (egaf-sig-set prog-sig 0.0)
                 (egaf-animate-signal app prog-sig 1.0 :kind 'tween
                                      :duration 0.45 :ease 'ease-out))
             (egaf-sig-set prog-sig 1.0))))
       nil))
    (let* ((p (float (or (egaf-sig-peek prog-sig) 1.0)))
           (from1 (nth 0 prev-cell))
           (from2 (nth 1 prev-cell))
           (cur1 (if (>= p 0.999) c1 (egaf-color-lerp from1 c1 p)))
           (cur2 (if (>= p 0.999) c2 (egaf-color-lerp from2 c2 p))))
      (egaf-box :width vw :height vh :dom-ignore t
                :bg (list :linear 155 cur1 cur2)
                :pointer-events 'none))))

(defun egaf-ncm-ui--render-lyrics-overlay (app st vw vh)
  "Render responsive Full-Screen Vinyl & Synced Lyrics view (mobile to desktop)."
  (when (egaf-get app :lyrics-open)
    (let* ((song (egaf-get app :current-song))
           (playing (eq (egaf-get app :play-state) 'playing))
           (vol (float (or (egaf-get app :volume) 70.0)))
           (rep (egaf-get app :repeat-mode))
           (shuf (egaf-get app :shuffle))
           (pref-q (or (egaf-get app :audio-quality) (and song (plist-get song :level)) "lossless"))
           (liked (and song (egaf-ncm-ui--liked-p (plist-get song :id) (egaf-get app :liked-ids))))
           (trans (egaf-get app :lyric-trans))
           (roma (egaf-get app :lyric-roma))
           (show-trans (egaf-get app :show-lyric-trans))
           (show-roma (egaf-get app :show-lyric-roma))
           (l-off (float (or (egaf-get app :lyric-offset) 0.0)))
           (ml-on (bound-and-true-p egaf-ncm-mode-line-mode))
           (lmode (or (egaf-get app :lyrics-mode) 'vinyl))
           (pure-p (eq lmode 'pure))
           (mobile-p (< vw 560.0))
           (tablet-p (and (>= vw 560.0) (< vw 820.0)))
           (narrow (< vw 820.0))
           (top-h (if mobile-p 48.0 54.0))
           (dock-h (cond (mobile-p 138.0) (tablet-p 108.0) (t 96.0)))
           (body-h (max 160.0 (- vh top-h dock-h)))
           (cl (egaf-ncm-ui--client app))
           (_amb-tick (egaf-get app :cover-ambient-tick))
           (cover-url (and song (or (plist-get song :cover-lg) (plist-get song :cover))))
           (ambient-bg (or (egaf-ncm-api-ambient-gradient cl app cover-url)
                           '(:linear 155 "#1E4968" "#0F2638"))))
      (egaf-portal
       :key 'ncm-lyrics-portal :id 'ncm-lyrics-portal
       :placement 'fullscreen :z 180
       :focus-trap t
       :on-dismiss (lambda (_e) (egaf-set app :lyrics-open nil))
       (egaf-zstack
        :key 'ncm-lyrics-root :id 'ncm-lyrics-root
        :width vw :height vh :overflow 'hidden
        :bg ambient-bg
        :on-click #'ignore
        ;; Smooth 0.45s ambient gradient crossfade on track switch
        (egaf-ncm-ui--ambient-backdrop
         :key 'ncm-amb-fade :target-bg ambient-bg :vw vw :vh vh)
        ;; L0 GPU fluid blurred cover backdrop (120 FPS cached Gaussian mip)
        (when (and (stringp cover-url) (not (string-empty-p cover-url)))
          (egaf-image cover-url
                      :key 'ncm-lyrics-blur-bg :id 'ncm-lyrics-blur-bg
                      :width vw :height vh :fit 'cover
                      :blur 48.0 :opacity 0.45 :pointer-events 'none))
        ;; Contrast veil behind foreground lyrics guaranteeing WCAG >= 4.5 readability
        (egaf-box :width vw :height vh
                  :bg '(:linear 165 "#00000032" "#0000006a")
                  :pointer-events 'none)
        (egaf-vstack
         :width vw :height vh
         ;; Top minimize bar
        (egaf-hstack :width 'fill :height top-h :flex-shrink 0.0
                     :padding (if mobile-p '(0 14) '(0 24))
                     :align 'center :justify 'between
          (egaf-box :id 'ncm-lyrics-close
                    :width 32.0 :height 32.0 :radius 8.0 :flex-shrink 0.0 :cursor 'hand
                    :bg "#ffffff18" :align 'center :justify 'center
                    :hover-style '(:bg "#ffffff2c")
                    :active-style '(:bg "#ffffff42")
                    :tooltip "收起歌词页 (ESC / l)"
                    :on-click (lambda (_e) (egaf-set app :lyrics-open nil))
            (egaf-icon 'chevron-down :size 16.0 :color "#ffffff"))
          (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
            (egaf-box :id 'ncm-lrc-modeline-btn
                      :padding (if mobile-p '(4 9) '(5 11))
                      :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                      :bg (if ml-on "#ffffff32" "#ffffff16")
                      :border (if ml-on "#ffffff88" "#ffffff24") :border-width 1.0
                      :hover-style '(:bg "#ffffff2e")
                      :tooltip "开启/关闭 Emacs mode-line 状态与歌词 (M)"
                      :on-click (lambda (_e)
                                  (egaf-ncm-mode-line-mode (if ml-on -1 1))
                                  (egaf-update app :cover-ambient-tick #'1+))
              (egaf-text (if ml-on "底栏歌词 ✓" "底栏歌词")
                         :size 11.0 :weight 'medium :color "#ffffffdd" :ellipsis nil))
            (egaf-box :id 'ncm-lyrics-mode-btn
                      :padding (if mobile-p '(4 11) '(5 13))
                      :radius 999.0 :bg "#ffffff1a" :flex-shrink 0.0 :cursor 'hand
                      :hover-style '(:bg "#ffffff2e")
                      :active-style '(:bg "#ffffff42")
                      :tooltip "切换黑胶唱片模式 / 纯净歌词模式"
                      :on-click (lambda (_e)
                                  (egaf-set app :lyrics-mode (if pure-p 'vinyl 'pure)))
              (egaf-text (if mobile-p
                             (if pure-p "纯净模式" "黑胶模式")
                           (if pure-p "纯净歌词模式" "黑胶唱片模式"))
                         :size 11.5 :weight 'medium :color "#ffffffdd" :ellipsis nil))))
        ;; Center: Responsive Turntable + Synced Lyrics
        (let ((show-vinyl (and (not narrow) (not pure-p) (>= body-h 340.0))))
          (egaf-grid
           :cols (if show-vinyl '((:fr 1.0) (:fr 1.12)) '((:fr 1)))
           :gap (if mobile-p 10.0 24.0) :width 'fill :height body-h
           :padding (cond (mobile-p '(4 16 10 16))
                          (tablet-p '(8 28 14 28))
                          ((not show-vinyl)
                           (list 8.0 (max 56.0 (* 0.5 (- vw (min 680.0 (- vw 112.0))))) 18.0
                                 (max 56.0 (* 0.5 (- vw (min 680.0 (- vw 112.0)))))))
                          (t '(8 56 18 56)))
           (delq
            nil
            (list
             (when show-vinyl
               (egaf-vstack :width 'fill :height (- body-h 16.0)
                            :align 'center :justify 'center :overflow 'hidden
                 (egaf-ncm-ui--vinyl-turntable
                  :key 'ncm-vinyl-comp
                  :cover cover-url
                  :playing playing)))
             (egaf-vstack :width 'fill
                          :height (- body-h (if mobile-p 6.0 16.0))
                          :gap (if mobile-p 10.0 12.0) :overflow 'hidden
                          :padding (cond (mobile-p '(2 0 0 0))
                                         ((not show-vinyl) '(8 12 0 12))
                                         (t '(18 0 0 12)))
             ;; Track heading (compact vinyl cover + metadata on mobile vinyl mode)
             (if (and mobile-p (not pure-p))
                 (egaf-hstack :width 'fill :gap 12.0 :align 'center :flex-shrink 0.0
                   (egaf-zstack :width 56.0 :height 56.0 :radius 999.0 :flex-shrink 0.0
                                :align 'center :justify 'center
                                :bg "#111216" :border "#ffffff2a" :border-width 1.5
                     (egaf-ui-avatar (and song (or (plist-get song :cover-lg)
                                                (plist-get song :cover)))
                                  :size 42.0 :bg "#1F2937" :fallback-icon 'disc))
                   (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
                     (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
                       (egaf-text (or (and song (plist-get song :name)) "未在播放")
                                  :size 18.0 :weight 'bold :color "#ffffff" :ellipsis t)
                       (when (and song (plist-get song :vip))
                         (egaf-ncm-ui--micro-tag "VIP" "#ffffffaa")))
                     (egaf-text (format "%s · %s"
                                        (or (and song (plist-get song :artist)) "未知")
                                        (or (and song (plist-get song :album)) "单曲"))
                                :size 11.5 :color "#ffffff99" :ellipsis t)))
               (egaf-vstack :width 'fill :gap 6.0 :flex-shrink 0.0 :overflow 'hidden
                 (egaf-hstack :width 'fill :gap 8.0 :align 'center :overflow 'hidden
                   (when playing
                     (egaf-ncm-ui--eq-bars :key 'ncm-lrc-eq :playing playing
                                               :color "#7DD3FC" :height 15.0))
                   (egaf-text (or (and song (plist-get song :name)) "未在播放")
                              :size (if mobile-p 19.0 24.0) :weight 'bold
                              :color "#ffffff" :ellipsis t)
                   (when (and song (plist-get song :vip))
                     (egaf-ncm-ui--micro-tag "VIP" "#ffffffaa")))
                 (if mobile-p
                     (egaf-text (format "%s · %s"
                                        (or (and song (plist-get song :artist)) "未知")
                                        (or (and song (plist-get song :album)) "单曲"))
                                :size 12.0 :color "#ffffff99" :ellipsis t)
                   (egaf-hstack :width 'fill :gap 18.0 :align 'center :overflow 'hidden
                     (egaf-text (format "专辑：%s" (or (and song (plist-get song :album)) "未知"))
                                :size 12.5 :color "#ffffff99" :ellipsis t)
                     (egaf-text (format "歌手：%s" (or (and song (plist-get song :artist)) "未知"))
                                :size 12.5 :color "#ffffff99" :ellipsis t)))))
             ;; Dark-glass lyric pills (歌词 + 评论 + 译 + 音 + 偏移微调 + 复制)
             (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0 :wrap t
               (egaf-box :padding '(4 11) :radius 999.0 :bg "#ffffff24" :flex-shrink 0.0
                 (egaf-text "歌词" :size 11.5 :weight 'medium :color "#ffffff" :ellipsis nil))
               (when song
                 (egaf-box :id 'ncm-lrc-comment-btn
                           :padding '(4 10) :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                           :bg "#ffffff14" :border "#ffffff2e" :border-width 1.0
                           :hover-style '(:bg "#ffffff28")
                           :tooltip "查看歌曲热评 (c)"
                           :on-click (lambda (_e) (egaf-ncm-ui--open-comments app song))
                   (egaf-text "评论" :size 11.5 :weight 'medium :color "#ffffffdd" :ellipsis nil)))
               (when (consp trans)
                 (egaf-box :id 'ncm-lrc-trans-btn
                           :padding '(4 9) :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                           :bg (if show-trans "#ffffff30" "#ffffff12")
                           :border (if show-trans "#ffffff88" "#ffffff28") :border-width 1.0
                           :hover-style '(:bg "#ffffff3a")
                           :tooltip "切换中英双语翻译歌词"
                           :on-click (lambda (_e) (egaf-update app :show-lyric-trans #'not))
                   (egaf-text "译" :size 11.5 :weight 'bold
                              :color (if show-trans "#ffffff" "#ffffff88")
                              :ellipsis nil)))
               (when (consp roma)
                 (egaf-box :id 'ncm-lrc-roma-btn
                           :padding '(4 9) :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                           :bg (if show-roma "#ffffff30" "#ffffff12")
                           :border (if show-roma "#7DD3FCaa" "#ffffff28") :border-width 1.0
                           :hover-style '(:bg "#ffffff3a")
                           :tooltip "切换罗马音 / 音译歌词"
                           :on-click (lambda (_e) (egaf-update app :show-lyric-roma #'not))
                   (egaf-text "音" :size 11.5 :weight 'bold
                              :color (if show-roma "#7DD3FC" "#ffffff88")
                              :ellipsis nil)))
               (egaf-hstack :gap 2.0 :align 'center :radius 999.0 :padding '(2 6)
                            :bg "#ffffff12" :border "#ffffff24" :border-width 1.0 :flex-shrink 0.0
                 (egaf-box :id 'ncm-lrc-off-minus :padding '(1 5) :radius 999.0 :cursor 'hand
                           :hover-style '(:bg "#ffffff28") :tooltip "歌词延后 0.5 秒"
                           :on-click (lambda (_e)
                                       (egaf-batch
                                         (egaf-set app :lyric-offset (- l-off 0.5))
                                         (egaf-set app :last-lyric-scroll-idx -1))
                                       (egaf-ncm-api-sync-lyric-scroll app))
                   (egaf-text "-0.5s" :size 10.0 :font "tabular" :color "#ffffffbb" :ellipsis nil))
                 (egaf-box :id 'ncm-lrc-off-reset :padding '(1 4) :radius 999.0 :cursor 'hand
                           :hover-style '(:bg "#ffffff28") :tooltip "重置歌词时间偏移"
                           :on-click (lambda (_e)
                                       (egaf-batch
                                         (egaf-set app :lyric-offset 0.0)
                                         (egaf-set app :last-lyric-scroll-idx -1))
                                       (egaf-ncm-api-sync-lyric-scroll app))
                   (egaf-text (if (< (abs l-off) 0.05) "0s" (format "%+.1fs" l-off))
                              :size 10.0 :font "tabular" :weight 'medium
                              :color (if (< (abs l-off) 0.05) "#ffffff88" "#7DD3FC")
                              :ellipsis nil))
                 (egaf-box :id 'ncm-lrc-off-plus :padding '(1 5) :radius 999.0 :cursor 'hand
                           :hover-style '(:bg "#ffffff28") :tooltip "歌词提前 0.5 秒"
                           :on-click (lambda (_e)
                                       (egaf-batch
                                         (egaf-set app :lyric-offset (+ l-off 0.5))
                                         (egaf-set app :last-lyric-scroll-idx -1))
                                       (egaf-ncm-api-sync-lyric-scroll app))
                   (egaf-text "+0.5s" :size 10.0 :font "tabular" :color "#ffffffbb" :ellipsis nil)))
               (egaf-box :id 'ncm-lrc-copy-btn
                         :padding '(4 9) :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                         :bg "#ffffff14" :border "#ffffff28" :border-width 1.0
                         :hover-style '(:bg "#ffffff28")
                         :tooltip "复制全部歌词到剪贴板"
                         :on-click (lambda (_e)
                                     (let ((ls (egaf-untracked (egaf-get app :lyric-lines))))
                                       (if (consp ls)
                                           (progn
                                             (kill-new (mapconcat #'cdr ls "\n"))
                                             (egaf-ncm-api-notify app "已复制全部歌词到剪贴板" 'success 1.8))
                                         (egaf-ncm-api-notify app "当前曲目暂无可复制歌词" 'info 1.6))))
                 (egaf-text "复制" :size 11.0 :weight 'medium :color "#ffffffcc" :ellipsis nil)))
             ;; Scrollable LRC/YRC lyrics (isolated component: 0 root renders on tick)
             (egaf-ncm-ui--lyrics-scroller :key 'ncm-lrc-sc-comp :mobile-p mobile-p))))))
        ;; Responsive Bottom Transport Dock (Mobile 3-row / Tablet 2-row / Desktop 1-row)
        (cond
         ;; Mobile (< 560px): Native iOS / NetEase 3-row touch-friendly dock
         (mobile-p
          (egaf-vstack :width 'fill :height dock-h :flex-shrink 0.0
                       :padding '(10 16 14 16) :gap 8.0 :justify 'between
                       :bg "#0000002c"
            ;; Row 1: Full-width seek slider + left/right timestamps
            (egaf-ncm-ui--lyrics-seek :key 'ncm-lrc-mseek :st st :mode 'mobile)
            ;; Row 2: Evenly spaced core transport controls
            (egaf-hstack :width 'fill :height 48.0 :align 'center :justify 'around
              (egaf-ui-icon-button
               (egaf-ncm-ui--repeat-icon rep shuf)
               :id 'ncm-lrc-repeat-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :active (or shuf (not (eq rep 'off))) :active-color "#7DD3FC"
               :tooltip "切换循环/随机模式 (r)"
               :on-click (lambda (_e) (egaf-ncm-api-cycle-repeat cl app)))
              (egaf-ui-icon-button
               'skip-prev :id 'ncm-lrc-prev-btn :size 32.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffdd" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :tooltip "上一首 (p)"
               :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
              (egaf-box :id 'ncm-lrc-play-btn
                        :width 46.0 :height 46.0 :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                        :bg "#ffffff28" :hover-style '(:bg "#ffffff3c") :active-style '(:bg "#ffffff52")
                        :align 'center :justify 'center
                        :tooltip "播放/暂停 (SPC)"
                        :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
                (egaf-icon (if playing 'pause 'play) :size 18.0 :color "#ffffff"))
              (egaf-ui-icon-button
               'skip-next :id 'ncm-lrc-next-btn :size 32.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffdd" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :tooltip "下一首 (n)"
               :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))
              (egaf-ui-icon-button
               'menu :id 'ncm-lrc-queue-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :active (egaf-get app :queue-open) :active-color "#7DD3FC"
               :tooltip "播放列表 (u)"
               :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app))))
            ;; Row 3: Utility strip (Heart · Quality pill · Volume menu)
            (egaf-hstack :width 'fill :height 28.0 :padding '(0 8) :align 'center :justify 'between
              (egaf-ui-icon-button
               (if liked 'heart-filled 'heart)
               :id 'ncm-lrc-like-btn :size 28.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :active liked :active-color "#FF5A65"
               :tooltip "红心喜欢 (f)"
               :on-click (lambda (_e)
                           (when song (egaf-ncm-api-toggle-like cl app (plist-get song :id)))))
              (egaf-box :id 'ncm-lrc-quality-btn :padding '(3 10) :radius 999.0 :flex-shrink 0.0
                        :bg "#ffffff14" :border "#ffffff44" :border-width 1.0 :cursor 'hand
                        :hover-style '(:bg "#ffffff24" :border "#ffffffaa")
                        :active-style '(:bg "#ffffff34")
                        :tooltip "切换播放音质 (a)"
                        :on-click (lambda (ev) (egaf-ncm-ui--open-quality-menu app ev))
                (egaf-text (format "%s ▾" (egaf-ncm-ui--quality-tag pref-q))
                           :size 10.5 :weight 'medium :color "#ffffffdd" :ellipsis nil))
              (egaf-ui-icon-button
               (if (<= vol 0.5) 'volume-mute 'volume)
               :id 'ncm-lrc-mute-btn :size 28.0 :variant 'ghost :radius 999.0 :style st
               :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
               :tooltip "调节音量"
               :on-click (lambda (ev) (egaf-ncm-ui--open-volume-menu app ev))))))
         ;; Tablet (560..819px): Balanced 2-row dock without overflowing volume slider
         (tablet-p
          (egaf-vstack :width 'fill :height dock-h :flex-shrink 0.0
                       :padding '(8 20 12 20) :gap 10.0 :justify 'between
                       :bg "#00000028"
            (egaf-ncm-ui--lyrics-seek :key 'ncm-lrc-tseek :st st :mode 'tablet)
            (egaf-hstack :width 'fill :height 52.0 :align 'center :justify 'between
              (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                (egaf-ui-icon-button
                 (if liked 'heart-filled 'heart)
                 :id 'ncm-lrc-like-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active liked :active-color "#FF5A65"
                 :tooltip "喜欢"
                 :on-click (lambda (_e)
                             (when song (egaf-ncm-api-toggle-like cl app (plist-get song :id)))))
                (egaf-ui-icon-button
                 (egaf-ncm-ui--repeat-icon rep shuf)
                 :id 'ncm-lrc-repeat-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active (or shuf (not (eq rep 'off))) :active-color "#7DD3FC"
                 :tooltip "切换循环/随机模式"
                 :on-click (lambda (_e) (egaf-ncm-api-cycle-repeat cl app))))
              (egaf-hstack :gap 16.0 :align 'center :flex-shrink 0.0
                (egaf-ui-icon-button
                 'skip-prev :id 'ncm-lrc-prev-btn :size 32.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffdd" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :tooltip "上一首 (p)"
                 :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
                (egaf-box :id 'ncm-lrc-play-btn
                          :width 42.0 :height 42.0 :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                          :bg "#ffffff26" :hover-style '(:bg "#ffffff3a") :active-style '(:bg "#ffffff52")
                          :align 'center :justify 'center
                          :tooltip "播放/暂停 (SPC)"
                          :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
                  (egaf-icon (if playing 'pause 'play) :size 17.0 :color "#ffffff"))
                (egaf-ui-icon-button
                 'skip-next :id 'ncm-lrc-next-btn :size 32.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffdd" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :tooltip "下一首 (n)"
                 :on-click (lambda (_e) (egaf-ncm-api-step cl app 1))))
              (egaf-hstack :gap 10.0 :align 'center :flex-shrink 0.0
                (egaf-box :id 'ncm-lrc-quality-btn :padding '(3 8) :radius 4.0 :flex-shrink 0.0
                          :border "#ffffff55" :border-width 1.0 :cursor 'hand
                          :hover-style '(:bg "#ffffff1c" :border "#ffffffaa")
                          :active-style '(:bg "#ffffff30")
                          :tooltip "切换播放音质 (a)"
                          :on-click (lambda (ev) (egaf-ncm-ui--open-quality-menu app ev))
                  (egaf-text (egaf-ncm-ui--quality-tag pref-q)
                             :size 10.5 :color "#ffffffdd" :ellipsis nil))
                (egaf-ui-icon-button
                 'menu :id 'ncm-lrc-queue-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active (egaf-get app :queue-open) :active-color "#7DD3FC"
                 :tooltip "播放列表 (u)"
                 :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app)))
                (egaf-ui-icon-button
                 (if (<= vol 0.5) 'volume-mute 'volume)
                 :id 'ncm-lrc-mute-btn :size 28.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :tooltip "调节音量"
                 :on-click (lambda (ev) (egaf-ncm-ui--open-volume-menu app ev)))))))
         ;; Desktop (>= 820px): Full 3-column dock with generous breathing room
         (t
          (egaf-vstack :width 'fill :height dock-h :flex-shrink 0.0
                       :gap 10.0 :bg "#0000002c"
            (egaf-ncm-ui--lyrics-seek :key 'ncm-lrc-dbar :st st :mode 'desktop-bar)
            (egaf-grid
             :cols '((:fr 1) auto (:fr 1)) :width 'fill :height 72.0 :padding '(4 28 12 28)
             (list
              (egaf-hstack :height 56.0 :gap 14.0 :align 'center
                (egaf-ncm-ui--lyrics-seek :key 'ncm-lrc-dtime :st st :mode 'desktop-time))
              (egaf-hstack :height 56.0 :gap 18.0 :align 'center :justify 'center
                (egaf-ui-icon-button
                 (if liked 'heart-filled 'heart)
                 :id 'ncm-lrc-like-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active liked :active-color "#FF5A65"
                 :tooltip "喜欢"
                 :on-click (lambda (_e)
                             (when song (egaf-ncm-api-toggle-like cl app (plist-get song :id)))))
                (egaf-ui-icon-button
                 'skip-prev :id 'ncm-lrc-prev-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :tooltip "上一首 (p)"
                 :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
                (egaf-box :id 'ncm-lrc-play-btn
                          :width 42.0 :height 42.0 :radius 999.0 :flex-shrink 0.0 :cursor 'hand
                          :bg "#ffffff26" :hover-style '(:bg "#ffffff3a") :active-style '(:bg "#ffffff52")
                          :align 'center :justify 'center
                          :tooltip "播放/暂停 (SPC)"
                          :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
                  (egaf-icon (if playing 'pause 'play) :size 17.0 :color "#ffffff"))
                (egaf-ui-icon-button
                 'skip-next :id 'ncm-lrc-next-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :tooltip "下一首 (n)"
                 :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))
                (egaf-ui-icon-button
                 (egaf-ncm-ui--repeat-icon rep shuf)
                 :id 'ncm-lrc-repeat-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active (or shuf (not (eq rep 'off))) :active-color "#7DD3FC"
                 :tooltip "切换循环/随机模式"
                 :on-click (lambda (_e) (egaf-ncm-api-cycle-repeat cl app))))
              (egaf-hstack :width 'fill :height 56.0 :gap 10.0 :align 'center :justify 'end
                (let* ((spd (or (egaf-get app :playback-speed) 1.0))
                       (slp (egaf-get app :sleep-mode))
                       (eqp (or (egaf-get app :eq-preset) 'flat))
                       (spd-act (or slp
                                    (not (eq eqp 'flat))
                                    (> (abs (- (float spd) 1.0)) 0.02))))
                  (egaf-box :id 'ncm-lrc-speed-btn :padding '(2 7) :radius 4.0 :flex-shrink 0.0
                            :border (if spd-act "#7DD3FC" "#ffffff55") :border-width 1.0 :cursor 'hand
                            :hover-style '(:bg "#ffffff1c" :border "#ffffffaa")
                            :active-style '(:bg "#ffffff30")
                            :tooltip "倍速、均衡器 (EQ) 与定时关闭"
                            :on-click (lambda (ev) (egaf-ncm-ui--open-speed-sleep-menu app ev))
                    (egaf-text (egaf-ncm-ui--speed-label spd slp eqp)
                               :size 10.5 :font "tabular"
                               :color (if spd-act "#7DD3FC" "#ffffffdd") :ellipsis nil)))
                (egaf-box :id 'ncm-lrc-quality-btn :padding '(2 7) :radius 4.0 :flex-shrink 0.0
                          :border "#ffffff55" :border-width 1.0 :cursor 'hand
                          :hover-style '(:bg "#ffffff1c" :border "#ffffffaa")
                          :active-style '(:bg "#ffffff30")
                          :tooltip "切换播放音质 (a)"
                          :on-click (lambda (ev) (egaf-ncm-ui--open-quality-menu app ev))
                  (egaf-text (egaf-ncm-ui--quality-tag pref-q)
                             :size 10.5 :color "#ffffffdd" :ellipsis nil))
                (egaf-ui-icon-button
                 'menu :id 'ncm-lrc-queue-btn :size 30.0 :variant 'ghost :radius 999.0 :style st
                 :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                 :active (egaf-get app :queue-open) :active-color "#7DD3FC"
                 :tooltip "播放列表 (u)"
                 :on-click (lambda (_e) (egaf-ncm-ui--toggle-queue app)))
                (if (< vw 960.0)
                    (egaf-ui-icon-button
                     (if (<= vol 0.5) 'volume-mute 'volume)
                     :id 'ncm-lrc-mute-btn :size 26.0 :variant 'ghost :radius 999.0 :style st
                     :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                     :tooltip "调节音量"
                     :on-click (lambda (ev) (egaf-ncm-ui--open-volume-menu app ev)))
                  (list
                   (egaf-ui-icon-button
                    (if (<= vol 0.5) 'volume-mute 'volume)
                    :id 'ncm-lrc-mute-btn :size 26.0 :variant 'ghost :radius 999.0 :style st
                    :color "#ffffffcc" :hover-bg "#ffffff1c" :active-bg "#ffffff30"
                    :tooltip "静音/恢复"
                    :on-click (lambda (_e) (egaf-ncm-ui--toggle-mute app)))
                   (egaf-box :width 72.0 :flex-shrink 0.0
                     (egaf-ui-slider
                      :key 'ncm-lrc-vol :id 'ncm-lrc-vol-slider :style st
                      :value vol :min 0.0 :max 100.0
                      :height 14.0 :track-height 3.0 :thumb-size 9.0
                      :fill-color "#ffffffcc" :track-color "#ffffff28" :thumb-color "#ffffff"
                      :on-change (lambda (v) (egaf-set app :volume (float v)))
                      :on-commit (lambda (v) (egaf-ncm-api-set-volume cl app v))))))))))))))))))

;;;; Mobile Slide-Over Library & Navigation Drawer (`egaf-ui-drawer')

(defun egaf-ncm-ui--render-mobile-nav-drawer (app st)
  "Render left slide-over navigation & playlist drawer on mobile viewports."
  (let* ((open (egaf-get app :mobile-nav-open))
         (nav (and open (egaf-get app :nav)))
         (acct (and open (egaf-get app :account)))
         (my-pls (and open (egaf-get app :my-playlists)))
         (rec-pls (and open (egaf-get app :playlists)))
         (dls (and open (egaf-get app :downloads)))
         (liked-ids (and open (egaf-get app :liked-ids)))
         (det (and open (eq nav 'detail) (egaf-get app :detail)))
         (active-pl-id (and det (eq (plist-get det :kind) 'playlist) (plist-get det :id)))
         (created-pls (and open (cl-remove-if (lambda (p) (plist-get p :sub)) my-pls)))
         (sub-pls (and open (cl-remove-if-not (lambda (p) (plist-get p :sub)) my-pls)))
         (fallback-pls (and open (null my-pls) (cl-subseq rec-pls 0 (min 10 (length rec-pls)))))
         (hov-bg (egaf-color-alpha (egaf-style-get st :text) 0.055))
         (go (lambda (target)
               (egaf-set app :mobile-nav-open nil)
               (egaf-ncm-ui--select-nav app target))))
    (egaf-ui-drawer
     open
     :key 'ncm-mobile-drawer :id 'ncm-mobile-drawer
     :side 'left :width 264.0 :z 215 :style st
     :title (if acct (plist-get acct :nickname) "网易云音乐")
     :subtitle (when (and acct (plist-get acct :vip)) "SVIP")
     :on-close (lambda () (egaf-set app :mobile-nav-open nil))
     :body
     (when open
       (egaf-scroll
        :key 'ncm-mnav-sc :scroll-id 'ncm-mnav-sc
        :width 'fill :flex 1.0 :show-scrollbar t :padding '(8 10 16 10)
        (egaf-vstack :width 'fill :gap 12.0
          ;; Primary views
          (egaf-vstack :width 'fill :gap 2.0
            (cl-loop for item in '((home "推荐" home)
                                   (featured "精选" music)
                                   (podcast "播客" radio)
                                   (fm "漫游" infinity))
                     collect
                     (let* ((sym (nth 0 item))
                            (lbl (nth 1 item))
                            (ico (nth 2 item))
                            (act (eq nav sym)))
                       (egaf-hstack
                        :key (format "md-p-%s" sym)
                        :id (intern (format "ncm-mnav-%s" sym))
                        :width 'fill :height 38.0 :padding '(0 10) :gap 10.0
                        :align 'center :radius 8.0 :cursor 'hand
                        :bg (when act (egaf-ncm-ui--pill-bg st))
                        :hover-style (unless act (list :bg hov-bg))
                        :on-click (lambda (_e) (funcall go sym))
                        (egaf-icon ico :size 15.0
                                   :color (if act (egaf-ncm-ui--accent-fg st)
                                            (egaf-style-get st :text-secondary)))
                        (egaf-text lbl :size 13.0 :weight (if act 'medium 'normal)
                                   :color (if act (egaf-ncm-ui--accent-fg st)
                                            (egaf-style-get st :text))
                                   :ellipsis t)))))
          (egaf-divider :color (egaf-style-get st :border-subtle))
          ;; Personal library
          (egaf-vstack :width 'fill :gap 2.0
            (egaf-box :padding '(0 10 4 10)
              (egaf-text "我的音乐" :size 11.0 :weight 'medium
                         :color (egaf-style-get st :text-muted) :ellipsis nil))
            (cl-loop for item in (list (list 'daily "每日推荐" 'sparkles nil)
                                       (list 'liked "我喜欢的音乐" 'heart (and (consp liked-ids) (length liked-ids)))
                                       (list 'collections "我的收藏" 'star nil)
                                       (list 'rank "听歌排行" 'flame nil)
                                       (list 'recent "最近播放" 'clock nil)
                                       (list 'downloads "本地与下载" 'download (and (consp dls) (length dls))))
                     collect
                     (let* ((sym (nth 0 item))
                            (lbl (nth 1 item))
                            (ico (nth 2 item))
                            (cnt (nth 3 item))
                            (act (eq nav sym)))
                       (egaf-hstack
                        :key (format "md-l-%s" sym)
                        :id (intern (format "ncm-mnav-%s" sym))
                        :width 'fill :height 38.0 :padding '(0 10) :gap 10.0
                        :align 'center :radius 8.0 :cursor 'hand
                        :bg (when act (egaf-ncm-ui--pill-bg st))
                        :hover-style (unless act (list :bg hov-bg))
                        :on-click (lambda (_e) (funcall go sym))
                        (egaf-icon ico :size 15.0
                                   :color (if act (egaf-ncm-ui--accent-fg st)
                                            (egaf-style-get st :text-secondary)))
                        (egaf-text lbl :flex 1.0 :size 13.0 :weight (if act 'medium 'normal)
                                   :color (if act (egaf-ncm-ui--accent-fg st)
                                            (egaf-style-get st :text))
                                   :ellipsis t)
                        (when cnt
                          (egaf-text (format "%d" cnt) :size 10.5 :font "tabular"
                                     :color (if act (egaf-color-alpha (egaf-ncm-ui--accent-fg st) 0.85)
                                              (egaf-style-get st :text-muted))
                                     :ellipsis nil))))))
          (cl-loop for grp in (delq nil
                                    (list (when (consp created-pls)
                                            (cons (format "创建的歌单 %d" (length created-pls))
                                                  (cl-subseq created-pls 0 (min 12 (length created-pls)))))
                                          (when (consp sub-pls)
                                            (cons (format "收藏的歌单 %d" (length sub-pls))
                                                  (cl-subseq sub-pls 0 (min 12 (length sub-pls)))))
                                          (when (consp fallback-pls)
                                            (cons "推荐歌单" fallback-pls))))
                   collect
                   (egaf-vstack :key (format "md-grp-%s" (car grp)) :width 'fill :gap 2.0
                     (egaf-divider :color (egaf-style-get st :border-subtle))
                     (egaf-box :padding '(6 10 4 10)
                       (egaf-text (car grp)
                                  :size 11.0 :weight 'medium
                                  :color (egaf-style-get st :text-muted) :ellipsis nil))
                     (cl-loop for pl in (cdr grp) collect
                              (let* ((p pl)
                                     (act (and active-pl-id
                                               (egaf-ncm-ui--id-equal active-pl-id (plist-get p :id)))))
                                (egaf-hstack
                                 :key (format "md-pl-%s" (plist-get p :id))
                                 :width 'fill :height 40.0 :padding '(0 8) :gap 9.0
                                 :align 'center :radius 8.0 :cursor 'hand
                                 :bg (when act (egaf-ncm-ui--pill-bg st))
                                 :hover-style (unless act (list :bg hov-bg))
                                 :on-click (lambda (_e)
                                             (funcall go (cons 'pl (plist-get p :id))))
                                 (egaf-image (or (plist-get p :cover-sm) (plist-get p :cover) "")
                                             :width 26.0 :height 26.0 :radius 5.0
                                             :fallback-bg (egaf-style-get st :surface-2)
                                             :fallback-icon 'music)
                                 (egaf-text (or (plist-get p :name) "歌单")
                                            :flex 1.0 :size 12.5
                                            :weight (if act 'medium 'normal)
                                            :color (if act (egaf-ncm-ui--accent-fg st)
                                                     (egaf-style-get st :text))
                                            :ellipsis t))))))))))))

;;;; Multi-Tab Login Modal (SMS + Built-in QR Scan + Direct Cookie Paste)

(defun egaf-ncm-ui--render-login-modal (app st &optional vw)
  "Render SMS, QR code, and Cookie login dialog via `egaf-ui-modal'."
  (let* ((open (egaf-get app :login-open))
         (cl (egaf-ncm-ui--client app))
         (tab (if open (or (egaf-get app :login-tab) 'sms) 'sms))
         (status (and open (egaf-get app :login-status)))
         (cd (if open (or (egaf-get app :sms-cooldown) 0) 0))
         (qr-path (and open (egaf-get app :login-qr-path)))
         (tight (< (or vw 800.0) 420.0))
         (qr-sz (if tight 156.0 180.0)))
    (egaf-ui-modal
     open
     :key 'ncm-login-modal :width 432.0 :style st
     :title "登录网易云音乐"
     :subtitle "支持短信验证码、App 扫码与 Cookie 直连，解锁个人歌单、红心与日推"
     :on-close (lambda () (egaf-ncm-ui--close-login app))
     :body
     (when open
       (egaf-vstack :width 'fill :gap 14.0
         (egaf-ui-tabs '((sms "短信验证码") (qr "手机扫码") (cookie "Cookie 直连"))
                    tab :id 'ncm-login-tabs
                    :accent (egaf-ncm-ui--accent st) :style st
                    :on-change (lambda (next)
                                 (egaf-set app :login-tab next)
                                 (pcase next
                                   ('qr
                                    (egaf-ncm-api-qr-start cl app))
                                   ('cookie
                                    (egaf-ncm-api-qr-cancel cl)
                                    (egaf-set app :login-status nil)
                                    (egaf-focus app 'ncm-cookie-ed))
                                   (_
                                    (egaf-ncm-api-qr-cancel cl)
                                    (egaf-set app :login-status nil)
                                    (egaf-focus app 'ncm-phone-ed)))))
         (pcase tab
           ('qr
            (egaf-vstack :width 'fill :align 'center :gap 12.0 :padding '(6 0)
              (egaf-box :width (+ qr-sz 16.0) :height (+ qr-sz 16.0)
                        :radius 12.0 :padding 8.0 :bg "#FFFFFF"
                        :border (egaf-style-get st :border) :border-width 1.0
                        :align 'center :justify 'center
                (if (and (stringp qr-path) (file-readable-p qr-path))
                    (egaf-image qr-path :width qr-sz :height qr-sz :fit 'contain
                                :radius 6.0 :fallback-bg "#FFFFFF" :fallback-icon 'sparkles)
                  (egaf-text "正在生成二维码…" :size 12.5 :color "#64748B")))
              (egaf-ui-button "刷新二维码" :id 'ncm-qr-refresh-btn
                           :icon 'refresh :variant 'secondary :size 'sm :style st
                           :on-click (lambda (_e) (egaf-ncm-api-qr-start cl app)))))
           ('cookie
            (egaf-vstack :width 'fill :gap 10.0
              (egaf-ui-input :key 'ncm-cookie :id 'ncm-cookie-ed :bind :login-cookie
                          :placeholder "粘贴 MUSIC_U=...（按 C-y 粘贴）"
                          :width 'fill :style st
                          :on-submit (lambda (_v)
                                       (egaf-ncm-api-cookie-login
                                        cl app
                                        (egaf-untracked (egaf-get app :login-cookie)))))
              (egaf-text "浏览器登录 music.163.com 后，从开发者工具复制 MUSIC_U 值或整段 Cookie 粘贴即可（可绕过异地扫码风控）。"
                         :size 11.5 :color (egaf-style-get st :text-muted) :wrap t)))
           (_
            (egaf-vstack :width 'fill :gap 12.0
              (egaf-hstack :width 'fill :gap 8.0 :align 'center
                (egaf-ui-input :key 'ncm-phone :id 'ncm-phone-ed :bind :login-phone
                            :placeholder "手机号 (11 位)" :flex 1.0 :style st
                            :on-submit (lambda (_v) (egaf-focus app 'ncm-code-ed)))
                (egaf-ui-button (if (> cd 0)
                                 (format (if tight "%ds" "%ds 后重发") cd)
                               (if tight "发码" "发送验证码"))
                             :id 'ncm-sms-send-btn
                             :variant 'secondary :size 'sm :disabled (> cd 0) :style st
                             :on-click (lambda (_e)
                                         (egaf-ncm-api-sms-send
                                          cl app (egaf-untracked (egaf-get app :login-phone))))))
              (egaf-ui-input :key 'ncm-code :id 'ncm-code-ed :bind :login-code
                          :placeholder "4–6 位短信验证码" :width 'fill :style st
                          :on-submit (lambda (_v)
                                       (egaf-ncm-api-sms-login
                                        cl app
                                        (egaf-untracked (egaf-get app :login-phone))
                                        (egaf-untracked (egaf-get app :login-code))))))))
         (when (and (stringp status) (not (string-empty-p status)))
           (egaf-box :width 'fill :padding '(8 10) :radius 8.0
                     :bg (egaf-style-get st :accent-soft)
                     :border (egaf-style-get st :accent-border) :border-width 1.0
             (egaf-text status :size 11.5 :color (egaf-style-get st :text) :wrap t)))))
     :footer
     (when open
       (egaf-hstack :width 'fill :justify 'end :gap 8.0
         (egaf-ui-button "取消" :id 'ncm-login-cancel-btn
                      :variant 'ghost :size 'sm :style st
                      :on-click (lambda (_e) (egaf-ncm-ui--close-login app)))
         (when (memq tab '(sms cookie))
           (egaf-ui-button "登录" :id 'ncm-login-submit-btn
                        :variant 'cta :size 'sm :style st
                        :on-click (lambda (_e)
                                    (if (eq tab 'cookie)
                                        (egaf-ncm-api-cookie-login
                                         cl app
                                         (egaf-untracked (egaf-get app :login-cookie)))
                                      (egaf-ncm-api-sms-login
                                       cl app
                                       (egaf-untracked (egaf-get app :login-phone))
                                       (egaf-untracked (egaf-get app :login-code))))))))))))

;;;; Search Popover (History, Trending Hot Searches & Live Autocomplete)

(egaf-defcomponent egaf-ncm-ui--search-popover (&key st)
  "Isolated search history, hot trends, and live suggestions popover."
  (let ((app (egaf-use-app)))
    (when (egaf-get app :search-popover-open)
    (let* ((draft (string-trim (or (egaf-get app :search-draft) "")))
           (hist (egaf-get app :search-history))
           (hots (egaf-get app :hot-searches))
           (sugg (egaf-get app :search-suggest))
           (cl (egaf-ncm-ui--client app))
           (hov-bg (egaf-style-get st :surface-hover)))
      (egaf-ui-popover
       t
       :key 'ncm-search-pop :id 'ncm-search-popover
       :anchor 'ncm-search :placement 'bottom-start :offset 6.0
       :width 340.0 :z 155 :dismiss-on-outside nil :style st
       :body
       (if (string-empty-p draft)
           (egaf-vstack :width 'fill :gap 12.0
             (when (consp hist)
               (egaf-vstack :width 'fill :gap 7.0
                 (egaf-hstack :width 'fill :align 'center :justify 'between
                   (egaf-text "搜索历史" :size 11.5 :weight 'bold
                              :color (egaf-style-get st :text-muted) :ellipsis nil)
                   (egaf-text "清空" :id 'ncm-hist-clear-btn :size 11.0 :cursor 'hand
                              :color (egaf-style-get st :text-muted)
                              :hover-style (list :color (egaf-ncm-ui--accent st))
                              :on-click (lambda (_e)
                                          (when (timerp (egaf-ncm-client-blur-timer cl))
                                            (ignore-errors (cancel-timer (egaf-ncm-client-blur-timer cl)))
                                            (setf (egaf-ncm-client-blur-timer cl) nil))
                                          (egaf-ncm-api-search-history-clear app)
                                          (egaf-focus app 'ncm-search-input))))
                 (egaf-hstack :width 'fill :gap 6.0 :wrap t
                   (cl-loop for kw in hist for hi from 0 collect
                            (let ((term kw))
                              (egaf-hstack
                               :key (format "sh-%d" hi)
                               :id (intern (format "ncm-hist-chip-%d" hi))
                               :padding '(4 9) :gap 5.0 :radius 999.0 :align 'center
                               :bg (egaf-style-get st :surface-2) :cursor 'hand :flex-shrink 0.0
                               :hover-style (list :bg hov-bg)
                               :on-click (lambda (_e) (egaf-ncm-ui--run-search app term))
                               (egaf-text term :size 11.5 :color (egaf-style-get st :text) :ellipsis nil)
                               (egaf-box :width 14.0 :height 14.0 :radius 999.0
                                         :align 'center :justify 'center :cursor 'hand
                                         :on-click (lambda (ev)
                                                     (egaf-stop-propagation ev)
                                                     (when (timerp (egaf-ncm-client-blur-timer cl))
                                                       (ignore-errors (cancel-timer (egaf-ncm-client-blur-timer cl)))
                                                       (setf (egaf-ncm-client-blur-timer cl) nil))
                                                     (egaf-ncm-api-search-history-remove app term)
                                                     (egaf-focus app 'ncm-search-input))
                                 (egaf-icon 'close :size 8.5 :color (egaf-style-get st :text-muted)))))))))
             (egaf-vstack :width 'fill :gap 7.0
               (egaf-hstack :width 'fill :align 'center :gap 5.0
                 (egaf-icon 'flame :size 13.0 :color (egaf-ncm-ui--accent st))
                 (egaf-text "热搜榜" :size 11.5 :weight 'bold
                            :color (egaf-style-get st :text-muted) :ellipsis nil))
               (if (null hots)
                   (egaf-ui-skeleton :lines 3 :height 12.0 :gap 8.0 :style st)
                 (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 4.0 :width 'fill
                   (cl-loop for term in (cl-subseq hots 0 (min 10 (length hots)))
                            for ri from 1 collect
                            (let ((kw term))
                              (egaf-hstack
                               :key (format "hot-%d" ri)
                               :id (intern (format "ncm-hot-term-%d" ri))
                               :width 'fill :padding '(6 8) :gap 7.0 :radius 6.0 :align 'center
                               :cursor 'hand :overflow 'hidden
                               :hover-style (list :bg hov-bg)
                               :on-click (lambda (_e) (egaf-ncm-ui--run-search app kw))
                               (egaf-text (format "%d" ri) :size 11.5 :font "tabular"
                                          :weight (if (<= ri 3) 'bold 'normal)
                                          :color (if (<= ri 3) (egaf-ncm-ui--accent st)
                                                   (egaf-style-get st :text-muted))
                                          :ellipsis nil)
                               (egaf-text kw :flex 1.0 :size 12.0
                                          :weight (if (<= ri 3) 'medium 'normal)
                                          :color (egaf-style-get st :text) :ellipsis t))))))))
         ;; Live typing suggestions
         (let ((ss (plist-get sugg :songs))
               (sa (plist-get sugg :artists))
               (sb (plist-get sugg :albums))
               (sp (plist-get sugg :playlists)))
           (egaf-vstack :width 'fill :gap 8.0
             (egaf-hstack :id 'ncm-sugg-search-btn :width 'fill :padding '(6 8) :gap 7.0
                          :radius 6.0 :align 'center :cursor 'hand
                          :hover-style (list :bg hov-bg)
                          :on-click (lambda (_e) (egaf-ncm-ui--run-search app draft))
               (egaf-icon 'search :size 13.0 :color (egaf-ncm-ui--accent st))
               (egaf-text (format "搜索「%s」" draft) :size 12.5 :weight 'medium
                          :color (egaf-style-get st :text) :ellipsis t))
             (when (consp ss)
               (egaf-vstack :width 'fill :gap 2.0
                 (egaf-text "单曲" :size 10.5 :weight 'bold :padding '(2 8)
                            :color (egaf-style-get st :text-muted) :ellipsis nil)
                 (cl-loop for s in (cl-subseq ss 0 (min 4 (length ss))) for si from 0 collect
                          (let ((song s))
                            (egaf-hstack :key (format "sgs-%d" si) :width 'fill :padding '(5 8)
                                         :gap 6.0 :radius 6.0 :align 'center :cursor 'hand
                                         :hover-style (list :bg hov-bg)
                                         :on-click (lambda (_e)
                                                     (egaf-set app :search-popover-open nil)
                                                     (egaf-ncm-api-play-songs cl app (list song) 0))
                              (egaf-icon 'music :size 11.5 :color (egaf-style-get st :text-muted))
                              (egaf-text (format "%s - %s" (plist-get song :name) (plist-get song :artist))
                                         :flex 1.0 :size 12.0 :color (egaf-style-get st :text)
                                         :ellipsis t))))))
             (when (consp sa)
               (egaf-vstack :width 'fill :gap 2.0
                 (egaf-text "歌手" :size 10.5 :weight 'bold :padding '(2 8)
                            :color (egaf-style-get st :text-muted) :ellipsis nil)
                 (cl-loop for a in (cl-subseq sa 0 (min 3 (length sa))) for ai from 0 collect
                          (let ((art a))
                            (egaf-hstack :key (format "sga-%d" ai) :width 'fill :padding '(5 8)
                                         :gap 6.0 :radius 6.0 :align 'center :cursor 'hand
                                         :hover-style (list :bg hov-bg)
                                         :on-click (lambda (_e)
                                                     (egaf-set app :search-popover-open nil)
                                                     (egaf-ncm-ui--open-artist app art))
                              (egaf-icon 'user :size 11.5 :color (egaf-style-get st :text-muted))
                              (egaf-text (plist-get art :name) :flex 1.0 :size 12.0
                                         :color (egaf-style-get st :text) :ellipsis t))))))
             (when (consp sb)
               (egaf-vstack :width 'fill :gap 2.0
                 (egaf-text "专辑" :size 10.5 :weight 'bold :padding '(2 8)
                            :color (egaf-style-get st :text-muted) :ellipsis nil)
                 (cl-loop for b in (cl-subseq sb 0 (min 3 (length sb))) for bi from 0 collect
                          (let ((alb b))
                            (egaf-hstack :key (format "sgb-%d" bi) :width 'fill :padding '(5 8)
                                         :gap 6.0 :radius 6.0 :align 'center :cursor 'hand
                                         :hover-style (list :bg hov-bg)
                                         :on-click (lambda (_e)
                                                     (egaf-set app :search-popover-open nil)
                                                     (egaf-ncm-ui--open-album app alb))
                              (egaf-icon 'disc :size 11.5 :color (egaf-style-get st :text-muted))
                              (egaf-text (format "%s · %s" (plist-get alb :name) (plist-get alb :artist))
                                         :flex 1.0 :size 12.0 :color (egaf-style-get st :text)
                                         :ellipsis t))))))
             (when (consp sp)
               (egaf-vstack :width 'fill :gap 2.0
                 (egaf-text "歌单" :size 10.5 :weight 'bold :padding '(2 8)
                            :color (egaf-style-get st :text-muted) :ellipsis nil)
                 (cl-loop for p in (cl-subseq sp 0 (min 2 (length sp))) for pi from 0 collect
                          (let ((pl p))
                            (egaf-hstack :key (format "sgp-%d" pi) :width 'fill :padding '(5 8)
                                         :gap 6.0 :radius 6.0 :align 'center :cursor 'hand
                                         :hover-style (list :bg hov-bg)
                                         :on-click (lambda (_e)
                                                     (egaf-set app :search-popover-open nil)
                                                     (egaf-ncm-ui--open-playlist app pl))
                              (egaf-icon 'list :size 11.5 :color (egaf-style-get st :text-muted))
                              (egaf-text (plist-get pl :name) :flex 1.0 :size 12.0
                                         :color (egaf-style-get st :text) :ellipsis t))))))))))))))

;;;; Slide-Over Song Comments Drawer (`egaf-ui-drawer' + `:on-reach-end')

(defun egaf-ncm-ui--render-comment-card (app st song-id c key-prefix)
  "Render a single comment row with avatar, quoted reply, and like counter."
  (let* ((cl (egaf-ncm-ui--client app))
         (cid (plist-get c :id))
         (liked (plist-get c :liked))
         (cnt (or (plist-get c :liked-count) 0))
         (br (plist-get c :be-replied))
         (uname (or (plist-get c :user-name) "乐迷")))
    (egaf-hstack
     :key (format "%s-%s" key-prefix cid)
     :width 'fill :padding '(10 4) :gap 10.0 :align 'start
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     (egaf-ui-avatar (plist-get c :user-avatar) :size 34.0 :style st
                  :fallback-text (egaf-ncm-ui--initial-char uname "乐"))
     (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
       (egaf-hstack :width 'fill :align 'center :justify 'between :gap 8.0
         (egaf-text uname :size 12.0 :weight 'medium
                    :color (egaf-style-get st :text-secondary) :ellipsis t)
         (egaf-text (or (plist-get c :time-str) "") :size 10.5
                    :color (egaf-style-get st :text-subtle) :ellipsis nil))
       (egaf-text (or (plist-get c :content) "") :width 'fill :size 12.5
                  :color (egaf-style-get st :text) :wrap t :line-height 1.45)
       (when (and (listp br) (plist-get br :content))
         (egaf-box :width 'fill :padding '(6 9) :radius 6.0
                   :bg (egaf-style-get st :surface)
           (egaf-text (format "@%s：%s" (or (plist-get br :user) "用户") (plist-get br :content))
                      :width 'fill :size 11.5 :color (egaf-style-get st :text-muted)
                      :wrap t :line-height 1.38)))
       (let ((id-pfx (if (string= key-prefix "hc") "ncm-cmt" (format "ncm-cmt-%s" key-prefix))))
         (egaf-hstack :width 'fill :justify 'end :align 'center :gap 6.0
           (egaf-hstack :id (intern (format "%s-reply-%s" id-pfx cid))
                        :padding '(2 7) :gap 4.0 :radius 999.0 :align 'center :cursor 'hand
                        :hover-style (list :bg (egaf-style-get st :surface-hover))
                        :on-click (lambda (_e)
                                    (egaf-set app :comment-reply-target (list :id cid :user uname))
                                    (egaf-focus app 'ncm-comment-input))
             (egaf-icon 'comment :size 11.0 :color (egaf-style-get st :text-muted))
             (egaf-text "回复" :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis nil))
           (egaf-hstack :id (intern (format "%s-like-%s" id-pfx cid))
                        :padding '(2 7) :gap 4.0 :radius 999.0 :align 'center :cursor 'hand
                        :hover-style (list :bg (egaf-style-get st :surface-hover))
                        :on-click (lambda (_e)
                                    (egaf-ncm-api-like-comment cl app song-id cid liked))
             (egaf-icon (if liked 'heart-filled 'heart) :size 12.0
                        :color (if liked (egaf-ncm-ui--like-color st)
                                 (egaf-style-get st :text-muted)))
             (when (> cnt 0)
               (egaf-text (egaf-ncm-api-format-count cnt) :size 11.0 :font "tabular"
                          :color (if liked (egaf-ncm-ui--like-color st)
                                   (egaf-style-get st :text-muted))
                          :ellipsis nil)))))))))

(defun egaf-ncm-ui--render-comments-drawer (app st)
  "Render slide-over Song Comments drawer with infinite pagination and reply."
  (let* ((open (egaf-get app :comments-open))
         (song (and open (egaf-get app :comments-song)))
         (sid (and song (plist-get song :id)))
         (hots (and open (egaf-get app :comments-hot)))
         (latest (and open (egaf-get app :comments-list)))
         (total (if open (or (egaf-get app :comments-total) 0) 0))
         (more (and open (egaf-get app :comments-more)))
         (loading (and open (egaf-get app :comments-loading)))
         (cmt-err (and open (egaf-get app :comments-error)))
         (reply-tgt (and open (egaf-get app :comment-reply-target)))
         (cl (egaf-ncm-ui--client app)))
    (egaf-ui-drawer
     open
     :key 'ncm-comments-drawer :id 'ncm-comments-drawer
     :side 'right :width 420.0 :z 225 :style st
     :title "歌曲评论"
     :subtitle (if song (format "%s · %s 条"
                                (egaf-ncm-ui--truncate (or (plist-get song :name) "") 16)
                                (if (> total 0) (egaf-ncm-api-format-count total) "0"))
                 "")
     :on-close (lambda ()
                 (egaf-batch
                   (egaf-set app :comments-open nil)
                   (egaf-set app :comment-reply-target nil)))
     :body
     (when open
       (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
         (egaf-box :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
           (egaf-ncm-dom-comments-nodes app))
         (egaf-scroll
          :key 'ncm-cmt-scroll :scroll-id 'ncm-cmt-scroll
        :width 'fill :flex 1.0 :show-scrollbar t :padding '(8 16 18 16)
        :reach-end-threshold 120.0
        :on-reach-end (lambda (_e)
                        (when song (egaf-ncm-api-load-comments cl app song t)))
        (cond
         ((and loading (null hots) (null latest))
          (egaf-vstack :width 'fill :gap 14.0 :padding '(6 0)
            (cl-loop for i from 0 below 5 collect
                     (egaf-hstack :key (format "cmtsk-%d" i) :width 'fill :gap 10.0 :align 'start
                       (egaf-ui-skeleton :circle t :height 34.0 :animate t :style st)
                       (egaf-vstack :flex 1.0 :gap 6.0
                         (egaf-ui-skeleton :width 96.0 :height 11.0 :animate t :style st)
                         (egaf-ui-skeleton :lines 2 :height 12.0 :gap 5.0 :animate t :style st))))))
         ((and cmt-err (null hots) (null latest))
          (egaf-vstack :width 'fill :gap 12.0 :padding '(36 12) :align 'center :justify 'center
            (egaf-ui-empty-state "评论加载失败" :subtitle (format "%s" cmt-err) :icon 'comment :style st)
            (egaf-ui-button "重新加载" :id 'ncm-cmt-retry-btn :icon 'refresh
                         :variant 'secondary :size 'sm :style st
                         :on-click (lambda (_e)
                                     (when song
                                       (egaf-ncm-api-clear-cache cl)
                                       (egaf-ncm-api-load-comments cl app song nil))))))
         (t
          (egaf-vstack :width 'fill :gap 14.0
            (when (consp hots)
              (egaf-vstack :width 'fill :gap 2.0
                (egaf-hstack :gap 6.0 :align 'center :padding '(2 0 4 0)
                  (egaf-icon 'flame :size 13.0 :color (egaf-ncm-ui--accent st))
                  (egaf-text (format "精彩评论 (%d)" (length hots))
                             :size 12.5 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil))
                (mapcar (lambda (c) (egaf-ncm-ui--render-comment-card app st sid c "hc"))
                        hots)))
            (egaf-vstack :width 'fill :gap 2.0
              (egaf-text (format "最新评论 (%d)" (length latest))
                         :size 12.5 :weight 'bold :padding '(2 0 4 0)
                         :color (egaf-style-get st :text) :ellipsis nil)
              (if (null latest)
                  (egaf-ui-empty-state "暂无最新评论" :subtitle "写下第一条乐评吧" :icon 'comment :style st)
                (mapcar (lambda (c) (egaf-ncm-ui--render-comment-card app st sid c "lc"))
                        latest)))
            (egaf-box :width 'fill :padding '(8 0) :align 'center :justify 'center
              (egaf-text (cond (loading "正在加载更多评论…")
                               (more "继续下滑加载更多")
                               (t "已加载全部评论"))
                         :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis nil))))))))
     :footer
     (when open
       (egaf-vstack :width 'fill :gap 6.0 :dom-ignore t
         (when reply-tgt
           (egaf-hstack :id 'ncm-cmt-reply-chip :width 'fill :padding '(4 8) :radius 6.0
                        :align 'center :justify 'between
                        :bg (egaf-style-get st :accent-soft)
             (egaf-text (format "回复 @%s" (or (plist-get reply-tgt :user) "乐迷"))
                        :size 11.5 :weight 'medium :color (egaf-ncm-ui--accent st) :ellipsis t)
             (egaf-ui-icon-button 'close :id 'ncm-cmt-reply-cancel :size 20.0 :variant 'ghost :style st
                               :on-click (lambda (_e) (egaf-set app :comment-reply-target nil)))))
         (egaf-hstack :width 'fill :gap 8.0 :align 'center
           (egaf-ui-input :key 'ncm-cmt-in :id 'ncm-comment-input :bind :comment-draft
                       :placeholder (if reply-tgt
                                        (format "回复 @%s…" (or (plist-get reply-tgt :user) "乐迷"))
                                      "写下你听这首歌时的感受…")
                       :flex 1.0 :style st
                       :on-submit (lambda (txt)
                                    (when sid
                                      (egaf-ncm-api-post-comment
                                       cl app sid txt
                                       (egaf-untracked (egaf-get app :comment-reply-target))))))
           (egaf-ui-button "发送" :id 'ncm-comment-send-btn :variant 'cta :size 'sm :style st
                        :on-click (lambda (_e)
                                    (when sid
                                      (egaf-ncm-api-post-comment
                                       cl app sid
                                       (egaf-untracked (egaf-get app :comment-draft))
                                       (egaf-untracked (egaf-get app :comment-reply-target))))))))))))

;;;; Create / Edit Playlist & Collect-to-Playlist Modals (`egaf-ui-modal')

(defun egaf-ncm-ui--render-create-playlist-modal (app st)
  "Render New Playlist creation modal via `egaf-ui-modal'."
  (let ((open (egaf-get app :create-pl-open))
        (cl (egaf-ncm-ui--client app)))
    (egaf-ui-modal
     open
     :key 'ncm-create-pl-modal
     :width 380.0 :style st
     :title "新建歌单"
     :subtitle "创建后的歌单会自动同步到你的网易云账号"
     :on-close (lambda () (egaf-set app :create-pl-open nil))
     :body
     (when open
       (egaf-ui-input :key 'ncm-cpl-in :id 'ncm-create-pl-input :bind :create-pl-name
                   :placeholder "输入新歌单标题…" :width 'fill :style st
                   :on-submit (lambda (name)
                                (egaf-ncm-api-create-playlist cl app name))))
     :footer
     (when open
       (egaf-hstack :width 'fill :justify 'end :gap 8.0
         (egaf-ui-button "取消" :id 'ncm-create-pl-cancel :variant 'ghost :size 'sm :style st
                      :on-click (lambda (_e) (egaf-set app :create-pl-open nil)))
         (egaf-ui-button "创建" :id 'ncm-create-pl-submit :variant 'cta :size 'sm :style st
                      :on-click (lambda (_e)
                                  (egaf-ncm-api-create-playlist
                                   cl app (egaf-untracked (egaf-get app :create-pl-name))))))))))

(defun egaf-ncm-ui--render-edit-playlist-modal (app st)
  "Render Edit Playlist (rename + description) modal via `egaf-ui-modal'."
  (let ((open (egaf-get app :edit-pl-open))
        (cl (egaf-ncm-ui--client app)))
    (egaf-ui-modal
     open
     :key 'ncm-edit-pl-modal
     :width 420.0 :style st
     :title "编辑歌单信息"
     :subtitle "修改自建歌单标题与简介，保存后同步至网易云账号"
     :on-close (lambda () (egaf-set app :edit-pl-open nil))
     :body
     (when open
       (egaf-vstack :width 'fill :gap 10.0
         (egaf-text "歌单标题" :size 11.5 :weight 'medium :color (egaf-style-get st :text-secondary))
         (egaf-ui-input :key 'ncm-epl-name :id 'ncm-edit-pl-name-in :bind :edit-pl-name
                     :placeholder "歌单名称…" :width 'fill :style st
                     :on-submit (lambda (_v) (egaf-focus app 'ncm-edit-pl-desc-in)))
         (egaf-text "歌单简介" :size 11.5 :weight 'medium :color (egaf-style-get st :text-secondary))
         (egaf-ui-input :key 'ncm-epl-desc :id 'ncm-edit-pl-desc-in :bind :edit-pl-desc
                     :placeholder "可选：介绍这张歌单的主题与氛围…" :width 'fill :style st
                     :on-submit (lambda (_v)
                                  (egaf-ncm-api-update-playlist
                                   cl app
                                   (egaf-untracked (egaf-get app :edit-pl-id))
                                   (egaf-untracked (egaf-get app :edit-pl-name))
                                   (egaf-untracked (egaf-get app :edit-pl-desc)))))))
     :footer
     (when open
       (egaf-hstack :width 'fill :justify 'end :gap 8.0
         (egaf-ui-button "取消" :id 'ncm-edit-pl-cancel :variant 'ghost :size 'sm :style st
                      :on-click (lambda (_e) (egaf-set app :edit-pl-open nil)))
         (egaf-ui-button "保存修改" :id 'ncm-edit-pl-submit :variant 'cta :size 'sm :style st
                      :on-click (lambda (_e)
                                  (egaf-ncm-api-update-playlist
                                   cl app
                                   (egaf-untracked (egaf-get app :edit-pl-id))
                                   (egaf-untracked (egaf-get app :edit-pl-name))
                                   (egaf-untracked (egaf-get app :edit-pl-desc))))))))))

(defun egaf-ncm-ui--render-collect-modal (app st)
  "Render \"收藏到歌单\" picker modal for single or batch songs."
  (let* ((song (egaf-get app :collect-song))
         (batch (egaf-get app :collect-batch-songs))
         (open (or song (consp batch)))
         (cl (egaf-ncm-ui--client app))
         (owned (when open
                  (cl-remove-if (lambda (p) (plist-get p :sub))
                                (egaf-get app :my-playlists))))
         (close-fn (lambda ()
                     (egaf-batch
                       (egaf-set app :collect-song nil)
                       (egaf-set app :collect-batch-songs nil)))))
    (egaf-ui-modal
     open
     :key 'ncm-collect-modal
     :width 390.0 :style st
     :title (if (consp batch) "批量收藏到歌单" "收藏到歌单")
     :subtitle (cond
                ((consp batch) (format "已选中 %d 首歌曲" (length batch)))
                (song (format "%s - %s" (or (plist-get song :name) "") (or (plist-get song :artist) "")))
                (t ""))
     :on-close close-fn
     :body
     (when open
       (if (null owned)
           (egaf-ui-empty-state "暂无自建歌单" :subtitle "请先登录或创建一个新歌单" :icon 'music :style st)
         (egaf-scroll :key 'ncm-col-sc :scroll-id 'ncm-col-sc
                      :width 'fill :height 260.0 :show-scrollbar t :padding '(2 8 2 0)
           (egaf-vstack :width 'fill :gap 4.0
             (cl-loop for pl in owned for pi from 0 collect
                      (let ((p pl))
                        (egaf-hstack
                         :key (format "colpl-%s" (plist-get p :id))
                         :id (intern (format "ncm-collect-pl-%d" pi))
                         :width 'fill :height 46.0 :padding '(0 8) :gap 10.0
                         :radius 8.0 :align 'center :cursor 'hand
                         :hover-style (list :bg (egaf-style-get st :surface-hover))
                         :on-click (lambda (_e)
                                     (if (consp batch)
                                         (progn
                                           (egaf-ncm-api-playlist-add-songs
                                            cl app (plist-get p :id) (plist-get p :name) batch)
                                           (egaf-batch
                                             (egaf-set app :multi-select-on nil)
                                             (egaf-set app :selected-song-ids nil)))
                                       (egaf-ncm-api-playlist-add-song
                                        cl app (plist-get p :id) (plist-get p :name) song)))
                         (egaf-image (or (plist-get p :cover-sm) (plist-get p :cover) "")
                                     :width 34.0 :height 34.0 :radius 6.0
                                     :fallback-bg (egaf-style-get st :surface-2)
                                     :fallback-icon 'music)
                         (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                           (egaf-text (or (plist-get p :name) "歌单") :size 13.0 :weight 'medium
                                      :color (egaf-style-get st :text) :ellipsis t)
                           (egaf-text (format "%d 首" (or (plist-get p :track-count) 0))
                                      :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis nil)))))))))
     :footer
     (when open
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-ui-button "新建歌单" :icon 'plus :variant 'ghost :size 'sm :style st
                      :on-click (lambda (_e)
                                  (funcall close-fn)
                                  (egaf-set app :create-pl-open t)
                                  (egaf-focus app 'ncm-create-pl-input)))
         (egaf-ui-button "关闭" :variant 'secondary :size 'sm :style st
                      :on-click (lambda (_e) (funcall close-fn))))))))

;;;; Unified Desktop Preferences View (`settings')

(defun egaf-ncm-ui--render-settings (app st cw)
  "Render structured NetEase Preferences page (`外观 · 音质 · 歌词 · Emacs')."
  (let* ((cl (egaf-ncm-ui--client app))
         (pad-x (if (< cw 600.0) 14.0 28.0))
         (theme (egaf-get app :theme 'emacs))
         (font-preset (egaf-get app :font-preset 'wenkai))
         (qual (or (egaf-get app :audio-quality) "lossless"))
         (cur-eq (or (egaf-get app :eq-preset) 'flat))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (lmode (or (egaf-get app :lyrics-mode) 'vinyl))
         (show-trans (egaf-get app :show-lyric-trans t))
         (show-roma (not (null (egaf-get app :show-lyric-roma))))
         (ml-on (bound-and-true-p egaf-ncm-mode-line-mode))
         (dl-dir (abbreviate-file-name (egaf-ncm-api-download-dir))))
    (egaf-scroll :key 'ncm-settings-scroll :scroll-id 'ncm-settings-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :id 'ncm-settings-view
                   :width 'fill :max-width 760.0 :margin '(0 auto)
                   :padding (list 14 pad-x 64 pad-x) :gap 18.0
        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0 :wrap t
          (egaf-vstack :gap 3.0 :flex 1.0
            (egaf-text "偏好设置" :size 18.0 :weight 'bold
                       :color (egaf-style-get st :text))
            (egaf-text "定制主题、精选排版字体、无损音质、均衡器与黑胶歌词显示，按 ESC 返回上一视图。"
                       :size 11.5 :color (egaf-style-get st :text-muted) :wrap t))
          (egaf-ui-button "完成返回"
                          :id 'ncm-settings-done-btn
                          :variant 'secondary :size 'xs :radius 8.0 :style st
                          :on-click (lambda (_e)
                                      (egaf-ncm-ui-toggle-settings app))))

        ;; Section 1: Framework-Standard Appearance & CJK x Latin Typography
        (egaf-ui-appearance-settings-section
         :app app :id 'ncm-sec-appearance :style st
         :themes egaf-ncm-ui--themes
         :current-theme theme
         :apply-theme (lambda (th) (egaf-ncm-ui-apply-style app th nil))
         :presets (or (and (boundp 'egaf-ncm-font-presets) egaf-ncm-font-presets)
                      egaf-typography-presets)
         :current-typography font-preset
         :apply-typography (lambda (fp) (egaf-ncm-ui-apply-style app nil fp)))

        ;; Section 2: Audio Quality, Equalizer & Speed
        (egaf-ui-settings-section
         "音质与声学均衡器"
         :id 'ncm-sec-audio :style st
         :subtitle "配置在线串流与本地下载的无损音质档位、mpv 均衡器与播放倍速"
         (egaf-ui-settings-row
          "在线串流与下载音质"
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (cl-loop for pair in '(("standard" "标准 128k")
                                   ("exhigh"   "极高 320k")
                                   ("lossless" "无损 FLAC")
                                   ("hires"    "Hi-Res 母带"))
                     for lv = (car pair)
                     for lbl = (cadr pair)
                     for act = (equal qual lv)
                     collect
                     (let ((target-lv lv))
                       (egaf-ui-button
                        lbl
                        :key (format "ncm-set-q-%s" lv)
                        :id (intern (format "ncm-set-qual-%s" lv))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (egaf-ncm-api-set-quality cl app target-lv))))))
          :description "会员曲目优先请求无损 FLAC / Hi-Res 母带音源"
          :style st)
         (egaf-ui-settings-row
          "声学均衡器 (EQ)"
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (cl-loop for pair in '((flat "平直")
                                   (pop "流行")
                                   (rock "摇滚")
                                   (vocal "人声增强")
                                   (bass "重低音")
                                   (classic "古典"))
                     for eq-id = (car pair)
                     for lbl = (cadr pair)
                     for act = (eq cur-eq eq-id)
                     collect
                     (let ((target-eq eq-id))
                       (egaf-ui-button
                        lbl
                        :key (format "ncm-set-eq-%s" eq-id)
                        :id (intern (format "ncm-set-eq-%s" eq-id))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (egaf-ncm-api-set-eq cl app target-eq))))))
          :description "由底层 mpv 音频滤镜实时渲染，无需中断当前曲目"
          :style st)
         (egaf-ui-settings-row
          "播放倍速"
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (cl-loop for s in '(0.75 1.0 1.25 1.5 2.0)
                     for act = (< (abs (- s spd)) 0.03)
                     collect
                     (let ((target-s s))
                       (egaf-ui-button
                        (format "%.3gx" s)
                        :key (format "ncm-set-spd-%s" s)
                        :id (intern (format "ncm-set-spd-%d" (round (* s 100))))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (egaf-ncm-api-set-speed cl app target-s))))))
          :description "适用于播客电台与有声书收听，保持人声音高不变"
          :style st))

        ;; Section 3: Vinyl Turntable & Bilingual Lyrics
        (egaf-ui-settings-section
         "黑胶唱盘与歌词显示"
         :id 'ncm-sec-lyrics :style st
         :subtitle "定制全屏歌词页默认版式与外语歌词对照层"
         (egaf-ui-settings-row
          "全屏歌词默认版式"
          (egaf-hstack :gap 6.0 :align 'center
            (egaf-ui-button "黑胶唱盘"
                            :id 'ncm-set-lrc-vinyl
                            :variant (if (eq lmode 'vinyl) 'secondary 'ghost)
                            :active (eq lmode 'vinyl)
                            :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e) (egaf-set app :lyrics-mode 'vinyl)))
            (egaf-ui-button "纯净大字"
                            :id 'ncm-set-lrc-pure
                            :variant (if (eq lmode 'pure) 'secondary 'ghost)
                            :active (eq lmode 'pure)
                            :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e) (egaf-set app :lyrics-mode 'pure))))
          :description "按 l 键或点击底栏黑胶唱片展开全屏同步歌词"
          :style st)
         (egaf-ui-settings-row
          "显示中文双语翻译"
          (egaf-ui-toggle
           show-trans :id 'ncm-set-trans-toggle :style st
           :on-change (lambda (v) (egaf-set app :show-lyric-trans v)))
          :description "外语曲目存在官方或社区翻译时自动在原词下方并排显示"
          :style st)
         (egaf-ui-settings-row
          "显示日语 / 韩语罗马音注音"
          (egaf-ui-toggle
           show-roma :id 'ncm-set-roma-toggle :style st
           :on-change (lambda (v) (egaf-set app :show-lyric-roma v)))
          :description "曲目包含逐行罗马音轨时同步显示发音辅助"
          :style st))

        ;; Section 4: Offline Downloads & Emacs Integration
        (egaf-ui-settings-section
         "本地下载与 Emacs 协同"
         :id 'ncm-sec-emacs :style st
         :subtitle "原生 mode-line 状态栏歌词同步与无损音频存储目录"
         (egaf-ui-settings-row
          "状态栏实时播放与同步歌词"
          (egaf-ui-toggle
           ml-on :id 'ncm-set-modeline-toggle :style st
           :on-change (lambda (v)
                        (egaf-ncm-mode-line-mode (if v 1 -1))
                        (egaf-refresh app)))
          :description "在全局 Emacs `mode-line' 实时显示当前播放曲目与动态歌词"
          :style st)
         (egaf-ui-settings-row
          "无损离线音乐目录"
          (egaf-hstack :gap 8.0 :align 'center :wrap t
            (egaf-text dl-dir :size 11.5
                       :font (egaf-style-get st :font-mono)
                       :color (egaf-style-get st :text-secondary)
                       :ellipsis t)
            (egaf-ui-button "打开目录" :id 'ncm-set-open-dl
                            :variant 'ghost :size 'xs :icon 'folder :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (let ((d (egaf-ncm-api-download-dir)))
                                          (make-directory d t)
                                          (dired-other-window d)))))
          :description "通过 `egaf-ncm-download-dir' 自定义本地 FLAC 下载路径"
          :style st))))))

;;;; Root & Compact Sidebar Renderers

(defun egaf-ncm-ui-render (app st vw vh)
  "Render responsive NetEase Cloud Music shell across mobile, tablet, desktop.
When the opaque fullscreen lyrics overlay is open, skips building and laying
out the occluded main workspace underneath to cut DOM & GPU scene work by >50%."
  (let ((lyrics-open (egaf-get app :lyrics-open)))
    (egaf-zstack
     :width 'fill :height 'fill :bg (egaf-style-get st :bg)
     ;; Main workspace shell (omitted while opaque fullscreen lyrics covers 100% viewport)
     (unless lyrics-open
       (let* ((nav (egaf-get app :nav))
              (mobile-p (< vw 540.0))
              (sidebar-w (cond (mobile-p 0.0) ((< vw 900.0) 60.0) (t 204.0)))
              (cw (max 240.0 (- vw sidebar-w)))
              (det (egaf-get app :detail))
              (dls (egaf-get app :downloads)))
         (egaf-vstack :width 'fill :height 'fill
           (egaf-hstack :width 'fill :flex 1.0 :overflow 'hidden
             (unless mobile-p
               (egaf-ncm-ui--sidebar :key 'ncm-sidebar-comp :st st :compact (< vw 900.0)))
             (egaf-vstack :flex 1.0 :height 'fill :bg (egaf-style-get st :bg) :overflow 'hidden
               (egaf-ncm-ui--header
                :key 'ncm-header-comp :st st :mobile-p mobile-p
                :cw (cond ((< cw 400.0) 360.0)
                          ((< cw 480.0) 440.0)
                          ((< cw 700.0) 600.0)
                          (t 1000.0)))
               (egaf-ui-nodejs-banner
                :key 'ncm-node-banner :id 'ncm-node-missing-banner
                :program-var 'egaf-ncm-node-program
                :on-ready (lambda (_info)
                            (when (egaf-live-p app)
                              (egaf-ncm-api-load-home
                               (egaf-untracked (egaf-get app :client)) app))))
               (pcase nav
                 ('home        (egaf-ncm-ui--render-home app st cw))
                 ('featured    (egaf-ncm-ui--render-featured app st cw))
                 ('podcast     (egaf-ncm-ui--render-podcast app st cw))
                 ('fm          (egaf-ncm-ui--render-fm app st cw))
                 ('collections (egaf-ncm-ui--render-collections app st cw))
                 ('rank        (egaf-ncm-ui--render-rank app st cw))
                 ('search      (egaf-ncm-ui--render-search app st cw))
                 ('settings    (egaf-ncm-ui--render-settings app st cw))
                 ('downloads   (egaf-ncm-ui--render-collection
                                app st cw "本地与下载" nil
                                (format "本地已下载 %d 首无损 FLAC · %s"
                                        (length dls) (egaf-ncm-api-download-dir))
                                dls nil nil 'downloads))
                 ((or 'detail 'daily 'liked 'recent)
                  (egaf-ncm-ui--render-collection
                   app st cw
                   (or (plist-get det :title)
                       (pcase nav ('daily "每日推荐") ('liked "我喜欢的音乐") (_ "最近播放")))
                   (plist-get det :cover)
                   (plist-get det :subtitle)
                   (plist-get det :songs)
                   (plist-get det :error)
                   (plist-get det :loading)
                   (or (plist-get det :kind) nav)
                   (plist-get det :id)))
                 (_ (egaf-ncm-ui--render-home app st cw)))))
           (egaf-ncm-ui--player-bar
            :key 'ncm-player-bar-comp :st st
            :vw (cond ((< vw 900.0) vw)
                      ((< vw 1140.0) 1000.0)
                      (t 1300.0)))
           (when mobile-p
             (egaf-ui-bottom-nav
              (list '(home "推荐" :icon home)
                    '(featured "精选" :icon music)
                    '(podcast "播客" :icon radio)
                    '(liked "红心" :icon heart)
                    (list 'more "我的" :icon 'menu
                          :on-click (lambda (_e) (egaf-update app :mobile-nav-open #'not))))
              :id 'ncm-bottom-nav :style st
              :value (if (memq nav '(home featured podcast liked)) nav 'more)
              :active-color (egaf-ncm-ui--accent st)
              :on-change (lambda (target) (egaf-ncm-ui--select-nav app target)))))))
     ;; Anchored Search History / Trending / Autocomplete Popover (:z 155)
     (unless lyrics-open
       (egaf-ncm-ui--search-popover :key 'ncm-search-pop-comp :st st))
     ;; Full-Screen Fluid-Blur Vinyl & Synced Lyrics Overlay (:z 180)
     (egaf-ncm-ui--render-lyrics-overlay app st vw vh)
     ;; Left Slide-Over Mobile Library & Playlist Drawer (:z 215)
     (egaf-ncm-ui--render-mobile-nav-drawer app st)
     ;; Flush right slide-over Play Queue Drawer (:z 220, stacks above Lyrics)
     (egaf-ncm-ui--render-queue-drawer app st)
     ;; Flush right slide-over Song Comments Drawer (:z 225, stacks above Lyrics)
     (egaf-ncm-ui--render-comments-drawer app st)
     ;; Dual-tab SMS / QR Login Dialog (:z 240)
     (egaf-ncm-ui--render-login-modal app st vw)
     ;; Create / Edit Playlist & Collect-to-Playlist Modals (:z 245)
     (egaf-ncm-ui--render-create-playlist-modal app st)
     (egaf-ncm-ui--render-edit-playlist-modal app st)
     (egaf-ncm-ui--render-collect-modal app st)
     ;; Always-available background Text-DOM collections (`queue' & `my-playlists')
     (egaf-ncm-ui--dom-bg :key 'ncm-dom-bg-comp))))

(defun egaf-ncm-ui-render-sidebar (app st _vw _vh)
  "Render a compact docked Emacs side-window mini player & queue strip."
  (let* ((song (egaf-get app :current-song))
         (playing (eq (egaf-get app :play-state) 'playing))
         (q (egaf-get app :queue))
         (cur-id (and song (plist-get song :id)))
         (cl (egaf-ncm-ui--client app)))
    (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 12.0
                 :bg (egaf-style-get st :bg)
      (egaf-hstack :width 'fill :align 'center :justify 'between
        (egaf-hstack :id 'ncm-sb-open-main :gap 7.0 :align 'center :cursor 'hand
                     :tooltip "打开网易云主界面"
                     :on-click (lambda (_e) (egaf-ncm))
          (egaf-box :width 22.0 :height 22.0 :radius 999.0 :bg (egaf-ncm-ui--pill-bg st)
                    :align 'center :justify 'center
            (egaf-icon 'music :size 12.0 :color (egaf-ncm-ui--accent-fg st)))
          (egaf-text "网易云迷你栏" :size 13.5 :weight 'bold
                     :color (egaf-style-get st :text) :ellipsis nil))
        (egaf-text (format "%d 首" (length q)) :size 11.0 :font "tabular"
                   :color (egaf-style-get st :text-muted) :ellipsis nil))
      (egaf-vstack :width 'fill :padding 12.0 :gap 10.0 :radius 12.0
                   :bg (egaf-style-get st :surface-elevated)
                   :border (egaf-style-get st :border-subtle) :border-width 1.0
        (egaf-hstack :width 'fill :gap 10.0 :align 'center
          (egaf-ui-avatar (and song (plist-get song :cover)) :size 48.0 :radius 8.0 :style st
                       :fallback-icon 'disc)
          (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
            (egaf-text (or (and song (plist-get song :name)) "未在播放")
                       :size 13.5 :weight 'bold :color (egaf-style-get st :text) :ellipsis t)
            (egaf-text (or (and song (plist-get song :artist)) "点击下方曲目播放")
                       :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t)))
        (egaf-ncm-ui--sidebar-seek :key 'sb-seek-comp :st st)
        (egaf-hstack :width 'fill :justify 'around :align 'center
          (egaf-ui-icon-button 'skip-prev :size 28.0 :variant 'ghost :style st
                            :on-click (lambda (_e) (egaf-ncm-api-step cl app -1)))
          (egaf-box :width 36.0 :height 36.0 :radius 999.0 :bg (egaf-ncm-ui--pill-bg st)
                    :hover-style (list :bg (egaf-style-get st :cta-hover))
                    :active-style (list :bg (egaf-style-get st :cta-active))
                    :align 'center :justify 'center :cursor 'hand
                    :on-click (lambda (_e) (egaf-ncm-api-toggle-play cl app))
            (egaf-icon (if playing 'pause 'play) :size 15.0 :color (egaf-ncm-ui--accent-fg st)))
          (egaf-ui-icon-button 'skip-next :size 28.0 :variant 'ghost :style st
                            :on-click (lambda (_e) (egaf-ncm-api-step cl app 1)))))
      (egaf-scroll :key 'sb-q-sc :scroll-id 'ncm-sb-q-sc
                   :width 'fill :flex 1.0 :show-scrollbar t :padding '(0 10 0 0)
        (egaf-vstack :width 'fill :gap 0.0
          (cl-loop for s in q for qi from 0 collect
                   (let ((idx qi)
                         (is-cur (egaf-ncm-ui--id-equal cur-id (plist-get s :id))))
                     (egaf-hstack
                      :key (format "sbq-%d" qi)
                      :id (intern (format "ncm-sb-row-%d" qi))
                      :width 'fill :height 28.0
                      :padding '(0 8) :gap 8.0 :radius 5.0 :align 'center
                      :overflow 'hidden :cursor 'hand
                      :bg (when is-cur (egaf-style-get st :accent-soft))
                      :hover-style (unless is-cur (list :bg (egaf-style-get st :surface-hover)))
                      :on-click (lambda (_e) (egaf-ncm-api-queue-jump cl app idx))
                      (egaf-text (or (plist-get s :name) "") :flex 1.0 :size 12.0
                                 :weight (if is-cur 'bold 'normal)
                                 :color (if is-cur (egaf-ncm-ui--accent st)
                                          (egaf-style-get st :text))
                                 :ellipsis t)
                      (egaf-text (or (plist-get s :artist) "") :size 11.0
                                 :max-width 88.0 :flex-shrink 0.0 :align 'right
                                 :color (egaf-style-get st :text-muted) :ellipsis t)))))))))

(provide 'egaf-ncm-ui)
;;; egaf-ncm-ui.el ends here
