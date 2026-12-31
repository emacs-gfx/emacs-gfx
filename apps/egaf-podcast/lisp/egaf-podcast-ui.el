;;; egaf-podcast-ui.el --- Open-protocol podcast declarative GPU UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Account-free open-protocol podcast desktop client UI on `egaf':
;; - Broadcast radio wave vector emblem (`egaf-vector'), pure host-theme
;;   (`'emacs' OKLCH default) + `'daylight' and `'cosmos' palettes, and 6
;;   built-in CJK/Latin typography presets.
;; - Sticky zero-jitter 4-channel Discover tabbar (`精选' · `榜单' · `分类' ·
;;   `播客库') with `中文 / Global' bilingual directory switcher, `继续收听'
;;   in-progress strip, and dedicated genre directory view.
;; - Rounded search bar with live search-as-you-type podcast suggestions,
;;   hot topic presets, search history, and direct RSS / Apple Podcasts /
;;   Xiaoyuzhou public share URL resolution, plus `+ 订阅源' OPML 2.0 modal.
;; - `订阅' cover shelf with inline search filter, responsive sort controls,
;;   `全部已听' inbox triage, progressive feed windowing (`24' initial rows +
;;   O(1) `:on-reach-end'), and `我的' 4-tab library (`收听历史' · `我的收藏' ·
;;   `书签笔记' · `离线下载') with `收听统计' and download manager.
;; - Floating mini-player capsule (`egaf-ui-progress-ring'), Audio & Podcast
;;   DSP modal (`A'), and calm host-theme Episode Player studio (responsive
;;   2-column desktop split & compact full-bleed split-pane studio) with a
;;   frameless symmetric `egaf-vector' soundwave scrubber, clickable `[MM:SS]'
;;   & URL Shownotes, and searchable auto-follow transcript (`逐字稿').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-podcast-api)
(require 'egaf-podcast-dom)

(declare-function egaf-podcast "egaf-podcast" ())
(declare-function egaf-podcast-shownotes-buffer "egaf-podcast-emacs" ())
(declare-function egaf-podcast-transcript-buffer "egaf-podcast-emacs" ())
(declare-function egaf-podcast-export-notes "egaf-podcast-emacs" (&optional file))
(declare-function egaf-podcast-copy-org-link "egaf-podcast-emacs"
                  (&optional sec quote-text ep-override))
(declare-function egaf-podcast-org-insert-link "egaf-podcast-emacs"
                  (&optional no-quote))
(declare-function egaf-podcast-capture-clip "egaf-podcast-emacs"
                  (&optional sec quote-text))
(declare-function egaf-podcast-import-opml "egaf-podcast-emacs" (&optional file))
(declare-function egaf-podcast-export-opml "egaf-podcast-emacs" (&optional file))
(declare-function egaf-podcast-mode-line-mode "egaf-podcast-emacs" (&optional arg))

(defvar egaf-podcast-seek-backward-seconds)
(defvar egaf-podcast-seek-forward-seconds)
(defvar egaf-podcast-font-presets)
(defvar egaf-podcast-default-font)
(defvar egaf-podcast-subscription-icon-size)
(defvar egaf-podcast-notes-file)
(defvar egaf-podcast-mode-line-mode)

;;;; Palettes & Color Helpers

(defconst egaf-podcast-ui--daylight-palette
  (list :dark nil
        :bg "#FFFFFF" :bg-subtle "#F5F7FA"
        :surface "#F5F7FA" :surface-2 "#EDF1F6"
        :surface-hover "#F1F5F9" :surface-active "#E6EEF7"
        :surface-elevated "#FFFFFF" :input-bg "#F3F5F8"
        :surface-chrome "#FFFFFF" :border-chrome "#EDF1F5" :track "#DFE6EE"
        :border "#E8EDF3" :border-subtle "#F1F4F8" :border-strong "#D3DCE6"
        :border-focus "#2563EB"
        :text "#16181D" :text-secondary "#525C68"
        :text-muted "#8A94A2" :text-subtle "#B4BDC8"
        :accent "#2563EB" :accent-hover "#1D4ED8" :accent-text "#FFFFFF"
        :accent-soft "#EFF6FF" :accent-border "#BFDBFE"
        :cta-bg "#2563EB" :cta-hover "#1D4ED8" :cta-active "#1E40AF"
        :cta-text "#FFFFFF")
  "Clean editorial daylight palette for `egaf-podcast'.")

(defconst egaf-podcast-ui--cosmos-palette
  (list :dark t
        :bg "#101319" :bg-subtle "#161B23"
        :surface "#171C25" :surface-2 "#1F2632"
        :surface-hover "#1C232F" :surface-active "#252F3E"
        :surface-elevated "#181E28" :input-bg "#1A202A"
        :surface-chrome "#11151C" :border-chrome "#1E2531" :track "#2A3443"
        :border "#212937" :border-subtle "#1A212D" :border-strong "#313D50"
        :border-focus "#60A5FA"
        :text "#F2F5F9" :text-secondary "#A5B1C0"
        :text-muted "#758293" :text-subtle "#4D5867"
        :accent "#60A5FA" :accent-hover "#93C5FD" :accent-text "#0A1018"
        :accent-soft "#172554" :accent-border "#1E3A8A"
        :cta-bg "#3B82F6" :cta-hover "#60A5FA" :cta-active "#2563EB"
        :cta-text "#FFFFFF")
  "Deep cosmos dark palette for `egaf-podcast'.")

(defconst egaf-podcast-ui--themes
  '((emacs    "原生" :long "原生（跟随 Emacs）" :desc "自动同步 Emacs 主题色相与明暗")
    (daylight "浅色" :long "浅色"               :desc "明亮纸感编辑室配色")
    (cosmos   "深空" :long "深空"               :desc "沉静深空夜间配色"))
  "Three-state appearance metadata for `egaf-podcast'.")

(defun egaf-podcast-ui-palette (theme)
  "Resolve THEME (`emacs', `daylight', `cosmos') to an EGAF palette."
  (pcase theme
    ('daylight egaf-podcast-ui--daylight-palette)
    ('cosmos   egaf-podcast-ui--cosmos-palette)
    (_         'emacs)))

(defun egaf-podcast-ui-font-overrides (preset)
  "Return non-nil EGAF style `:overrides' plist for font PRESET."
  (if (and (consp preset) (keywordp (car preset)))
      (let ((resolved (egaf-typography-preset preset)))
        (list :font-sans (plist-get resolved :font-sans)
              :font-num (or (plist-get resolved :font-num) "tabular")
              :font-mono (plist-get resolved :font-mono)))
    (let* ((norm (egaf-normalize-typography-id preset))
           (entry (or (and (boundp 'egaf-podcast-font-presets)
                           (alist-get norm egaf-podcast-font-presets))
                      (egaf-typography-preset norm)))
           (sans (or (plist-get entry :font-sans) (plist-get entry :sans)))
           (num (or (plist-get entry :font-num) (plist-get entry :num) sans "tabular"))
           (mono (or (plist-get entry :font-mono) (plist-get entry :mono))))
      (list :font-sans sans
            :font-num num
            :font-mono mono))))

(defun egaf-podcast-ui-apply-style (app &optional theme font-preset)
  "Apply THEME and FONT-PRESET onto APP via EGAF `:palette' and `:typography'."
  (let* ((eff-theme (or theme (egaf-untracked (egaf-get app :theme)) 'emacs))
         (raw-font (or font-preset
                       (egaf-untracked (egaf-get app :font-preset))
                       (and (boundp 'egaf-podcast-default-font)
                            egaf-podcast-default-font)
                       'wenkai))
         (eff-font (if (symbolp raw-font)
                       (egaf-normalize-typography-id raw-font)
                     raw-font))
         (typo-spec (cond
                     ((and (consp eff-font) (keywordp (car eff-font)))
                      (egaf-typography-preset eff-font))
                     ((assq eff-font egaf-typography-presets)
                      eff-font)
                     (t
                      (append (list :typography eff-font)
                              (egaf-podcast-ui-font-overrides eff-font))))))
    (egaf-batch
      (egaf-set app :theme eff-theme)
      (egaf-set app :font-preset eff-font))
    (egaf-set-style app
                    :palette (egaf-podcast-ui-palette eff-theme)
                    :typography typo-spec
                    :overrides nil)))

(defun egaf-podcast-ui--num-font (st)
  "Return tabular/numeric font stack from ST matching active font preset."
  (or (egaf-style-get st :font-num) "tabular"))

(defun egaf-podcast-ui--client (app)
  "Return `egaf-podcast-client' attached to APP."
  (egaf-untracked (egaf-get app :client)))

(defun egaf-podcast-ui--sheet-bg (st)
  "Return elevated card surface token from style ST."
  (or (egaf-style-get st :surface-elevated)
      (egaf-style-get st :surface)))

(defun egaf-podcast-ui--accent (st)
  "Return primary accent color from ST."
  (or (egaf-style-get st :accent) "#2563EB"))

(defun egaf-podcast-ui--accent-wash (st &optional alpha)
  "Return subtle accent wash background derived from ST."
  (egaf-color-alpha (egaf-podcast-ui--accent st) (or alpha 0.14)))

(defun egaf-podcast-ui--danger (st)
  "Return semantic danger color from ST."
  (or (egaf-style-get st :danger) "#EF4444"))

(defun egaf-podcast-ui--hex-color-p (s)
  "Return non-nil when S is a `#RRGGBB' hex color string."
  (and (stringp s)
       (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" s)))

(defun egaf-podcast-ui--cols-for (cw &optional max-cols min-card-w)
  "Compute responsive grid column tracks for content width CW."
  (let* ((mc (or max-cols 3))
         (minw (float (or min-card-w 240.0)))
         (avail (max 160.0 (- cw (if (< cw 600.0) 24.0 48.0))))
         (raw (floor (/ avail minw)))
         (n (cond ((< cw 430.0) 1)
                  ((< cw 680.0) (min mc (max 1 raw)))
                  (t (max 2 (min mc raw))))))
    (make-list n '(:fr 1))))

(defun egaf-podcast-ui--monogram (title)
  "Extract 1-character monogram from podcast or episode TITLE."
  (let ((s (string-trim (or title ""))))
    (if (string-empty-p s) "播" (substring s 0 1))))

(defun egaf-podcast-ui--short-minutes (dur-sec)
  "Format episode duration DUR-SEC as `57 分钟'."
  (format "%d 分钟" (max 1 (round (/ (float (or dur-sec 60)) 60.0)))))

(defun egaf-podcast-ui--short-date (date-str)
  "Shorten `YYYY-MM-DD' DATE-STR to `MM-DD' when in current year."
  (let ((s (string-trim (or date-str "")))
        (yr-prefix (format-time-string "%Y-")))
    (if (and (>= (length s) 10) (string-prefix-p yr-prefix s))
        (substring s 5 10)
      s)))

(defun egaf-podcast-ui--open-external-url (url)
  "Open URL inside `egfx-browser-open' when available, otherwise `browse-url'."
  (when (and (stringp url) (not (string-empty-p url)))
    (if (fboundp 'egfx-browser-open)
        (funcall 'egfx-browser-open url)
      (browse-url url))))

(defun egaf-podcast-ui--clamp-str (str max-chars)
  "Clamp single/2-line preview STR to MAX-CHARS before CoreText layout."
  (let ((s (if (and (stringp str) (string-search "\n" str))
               (replace-regexp-in-string "[ \t\r\n]+" " " (string-trim str))
             (string-trim (or str "")))))
    (if (> (length s) max-chars)
        (concat (substring s 0 max-chars) "…")
      s)))

(defun egaf-podcast-ui--bump-limit (app slot total &optional step)
  "Increase progressive row window SLOT on APP by STEP (default 24) up to TOTAL."
  (let* ((cur (or (egaf-untracked (egaf-get app slot)) 16))
         (inc (or step 24)))
    (when (< cur total)
      (egaf-set app slot (min total (+ cur inc))))))

;;;; Rich Prose (`[MM:SS]' & `https://' Clickable Spans)

(cl-defun egaf-podcast-ui--rich-prose (app st text &key (size 13.5)
                                           (line-height 1.66) color key max-dur)
  "Render TEXT with clickable `[MM:SS]' seek timestamps and `https://' URLs."
  (let* ((cl (egaf-podcast-ui--client app))
         (str (or text ""))
         (acc (egaf-podcast-ui--accent st))
         (fg (or color (egaf-style-get st :text)))
         (spans nil)
         (pos 0)
         (len (length str))
         (match-idx 0))
    (while (and (< pos len)
                (string-match
                 "\\(https?://[^ \t\n<>\"'）)】，。；、！？]+\\)\\|\\(\\<[0-9]\\{1,2\\}:[0-5][0-9]\\(?::[0-5][0-9]\\)?\\>\\)"
                 str pos))
      (let* ((mb (match-beginning 0))
             (me (match-end 0))
             (url (match-string 1 str))
             (ts (match-string 2 str))
             (sec (and ts (egaf-podcast-api-parse-timestamp-str ts)))
             (valid-ts (and sec
                            (or (null max-dur)
                                (<= max-dur 0)
                                (<= sec (+ max-dur 30))))))
        (when (> mb pos)
          (push (substring str pos mb) spans))
        (cond
         (url
          (let ((target-url url)
                (uid (and key (intern (format "%s-url-%d" key match-idx)))))
            (setq match-idx (1+ match-idx))
            (push (list :id uid :text target-url
                        :color acc :underline t
                        :on-click (lambda (ev)
                                    (egaf-stop-propagation ev)
                                    (egaf-podcast-ui--open-external-url
                                     target-url)))
                  spans)))
         (valid-ts
          (let ((target-sec sec)
                (tid (and key (intern (format "%s-ts-%d" key match-idx)))))
            (setq match-idx (1+ match-idx))
            (push (list :id tid :text ts
                        :color acc :underline t
                        :font (egaf-podcast-ui--num-font st)
                        :on-click (lambda (ev)
                                    (egaf-stop-propagation ev)
                                    (egaf-podcast-api-seek cl app target-sec)))
                  spans)))
         (t
          (push (substring str mb me) spans)))
        (setq pos me)))
    (when (< pos len)
      (push (substring str pos) spans))
    (if (<= match-idx 0)
        (egaf-text str :key key :width 'fill :size size :line-height line-height
                   :color fg :wrap t)
      (egaf-rich-text (nreverse spans)
                      :key key :width 'fill :size size :line-height line-height
                      :color fg :wrap t))))

;;;; Open Podcast Radio Wave Vector Mark & Cover Artwork

(cl-defun egaf-podcast-ui--podcast-mark (st &optional (size 26.0) color-override)
  "Render open-podcast concentric broadcast signal emblem via `egaf-vector'."
  (let* ((sz (float size))
         (acc (or color-override (egaf-podcast-ui--accent st)))
         (wave (or color-override
                   (if (egaf-style-get st :dark) "#E2E8F0" "#334155")))
         (lw (max 1.5 (* 0.075 sz))))
    (egaf-vector
     :width sz :height sz :flex-shrink 0.0
     :view-box '(0 0 48 48)
     :commands
     (list
      (list :curve :p0 '(11.5 11.0) :p1 '(3.5 18.5)
            :p2 '(3.5 29.5) :p3 '(11.5 37.0)
            :stroke wave :line-width lw)
      (list :curve :p0 '(36.5 11.0) :p1 '(44.5 18.5)
            :p2 '(44.5 29.5) :p3 '(36.5 37.0)
            :stroke wave :line-width lw)
      (list :curve :p0 '(16.5 16.5) :p1 '(11.8 21.0)
            :p2 '(11.8 27.0) :p3 '(16.5 31.5)
            :stroke acc :line-width lw)
      (list :curve :p0 '(31.5 16.5) :p1 '(36.2 21.0)
            :p2 '(36.2 27.0) :p3 '(31.5 31.5)
            :stroke acc :line-width lw)
      (list :rect :x 19.2 :y 18.8 :w 9.6 :h 9.6 :radius 999.0 :fill acc)
      (list :rect :x 22.4 :y 30.0 :w 3.2 :h 11.0 :radius 99.0 :fill acc)))))

(cl-defun egaf-podcast-ui--cover-box (st cover-url &key (size 64.0) (radius 10.0)
                                         title color badge-dot star-badge shadow)
  "Render crisp rounded-square podcast/episode cover artwork from COVER-URL."
  (let* ((has-img (and (stringp cover-url) (not (string-empty-p cover-url))))
         (accent (if (egaf-podcast-ui--hex-color-p color)
                     color
                   (egaf-podcast-ui--accent st)))
         (fill (egaf-color-mix (egaf-podcast-ui--sheet-bg st) accent 0.22))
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
          (egaf-text (egaf-podcast-ui--monogram title)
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
                       :color (egaf-podcast-ui--accent st)))))
      (when badge-dot
        (let ((dsz (if (<= size 56.0) 7.5 9.5)))
          (egaf-box :position 'absolute :right -1.5 :top -1.5
                    :width dsz :height dsz :radius 999.0
                    :bg (egaf-style-get st :cta-bg)
                    :border (egaf-podcast-ui--sheet-bg st) :border-width 1.8))))))

(cl-defun egaf-podcast-ui--circle-play-btn (st playing-p &key id size on-click solid)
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

(defun egaf-podcast-ui--push-nav (app next-nav)
  "Navigate APP to NEXT-NAV while recording `:nav-history'."
  (let ((cur (egaf-untracked (egaf-get app :nav))))
    (egaf-batch
      (when (egaf-untracked (egaf-get app :player-open))
        (egaf-set app :player-open nil))
      (unless (eq cur next-nav)
        (let ((nh (egaf-untracked (egaf-get app :nav-history))))
          (when cur
            (egaf-set app :nav-history
                      (cons cur (cl-subseq nh 0 (min 20 (length nh)))))))
        (egaf-set app :nav next-nav)))))

(defun egaf-podcast-ui--select-nav (app target)
  "Navigate APP to view TARGET (supporting sub-tab aliases)."
  (let* ((cl (egaf-podcast-ui--client app))
         (cur (egaf-untracked (egaf-get app :nav)))
         (mapped (pcase target
                   ((or 'discover 'charts 'categories 'podcasts) 'discover)
                   ((or 'subscriptions 'inbox)                   'subscriptions)
                   ((or 'favorites 'history 'bookmarks 'downloads) 'profile)
                   (_                                            target)))
         (dsub (when (memq target '(charts categories podcasts)) target))
         (ptab (pcase target
                 ('favorites 'favorites)
                 ('history   'history)
                 ('bookmarks 'bookmarks)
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
        (egaf-set app :profile-tab ptab)
        (egaf-set app :history-limit 16)))
    (when (and (eq dsub 'categories)
               (null (egaf-untracked (egaf-get app :discover-cat-id))))
      (when-let* ((first-cat (car (egaf-untracked (egaf-get app :categories)))))
        (egaf-podcast-api-load-category
         cl app (plist-get first-cat :id) (plist-get first-cat :name))))))

(defun egaf-podcast-ui--go-back (app)
  "Return to previous view on APP."
  (if (egaf-untracked (egaf-get app :player-open))
      (egaf-set app :player-open nil)
    (let ((nh (egaf-untracked (egaf-get app :nav-history))))
      (if nh
          (egaf-batch
            (egaf-set app :nav (car nh))
            (egaf-set app :nav-history (cdr nh)))
        (egaf-set app :nav 'discover)))))

(defun egaf-podcast-ui-toggle-settings (app)
  "Toggle `settings' preferences view on APP."
  (if (eq (egaf-untracked (egaf-get app :nav)) 'settings)
      (egaf-podcast-ui--go-back app)
    (egaf-podcast-ui--push-nav app 'settings)))

(defun egaf-podcast-ui--open-podcast (app podcast)
  "Open `podcast-detail' page for PODCAST plist on APP."
  (when (and podcast (plist-get podcast :pid))
    (egaf-podcast-ui--push-nav app 'podcast-detail)
    (egaf-podcast-api-open-podcast (egaf-podcast-ui--client app) app podcast)))

(defun egaf-podcast-ui--open-episode-player (app ep &optional source-list tab auto-play)
  "Open Episode Player studio for EP (optionally AUTO-PLAY)."
  (let* ((cl (egaf-podcast-ui--client app))
         (cur (egaf-untracked (egaf-get app :current-episode)))
         (same-p (and cur ep (equal (plist-get cur :eid) (plist-get ep :eid))))
         (eff-ep (or ep cur))
         (eff-tab (if (memq tab '(shownotes transcript)) tab 'shownotes)))
    (when eff-ep
      (cond
       (auto-play
        (if (and same-p
                 (not (eq (egaf-untracked (egaf-get app :play-state)) 'idle)))
            (egaf-podcast-api-toggle-play cl app)
          (egaf-podcast-api-play-episode cl app eff-ep source-list)))
       ((not same-p)
        (egaf-podcast-api-play-episode cl app eff-ep source-list))
       (t
        (egaf-podcast-api-load-episode-extras cl app eff-ep)))
      (egaf-batch
        (egaf-set app :queue-open nil)
        (egaf-set app :player-tab eff-tab)
        (egaf-set app :player-open t)))))

(defun egaf-podcast-ui--open-add-feed (app)
  "Open the RSS / Public Share URL / OPML subscription dialog on APP."
  (egaf-set app :add-feed-open t)
  (egaf-focus app 'pod-feed-input))

(defun egaf-podcast-ui--podcast-pref-menu (app ev pid)
  "Open per-podcast playback preferences popup menu (`倍速 / 跳片头 / 跳片尾')."
  (let* ((pref (egaf-podcast-api-podcast-pref app pid))
         (cur-spd (plist-get pref :speed))
         (cur-in (or (plist-get pref :skip-intro) 0))
         (cur-out (or (plist-get pref :skip-outro) 0)))
    (egaf-ui-popup-menu
     app ev
     (append
      (list (list (if cur-spd
                      (format "专属倍速：当前 %s（点此跟随全局）"
                              (egaf-podcast-api-format-speed cur-spd))
                    "专属倍速：跟随全局默认")
                  (lambda () (egaf-podcast-api-set-podcast-pref app pid :speed nil))
                  :icon (if cur-spd 'refresh 'check)))
      (cl-loop for s in '(1.0 1.25 1.5 1.75 2.0)
               for act = (and cur-spd (< (abs (- cur-spd s)) 0.04))
               collect
               (let ((ts s))
                 (list (format "  设为 %s" (egaf-podcast-api-format-speed ts))
                       (lambda ()
                         (egaf-podcast-api-set-podcast-pref app pid :speed ts))
                       :icon (when act 'check))))
      (list 'separator)
      (cl-loop for sec in '(0 15 30 45 60)
               for act = (= cur-in sec)
               collect
               (let ((tsec sec))
                 (list (if (= tsec 0)
                           "跳过片头：关闭"
                         (format "跳过片头：%d 秒" tsec))
                       (lambda ()
                         (egaf-podcast-api-set-podcast-pref
                          app pid :skip-intro (and (> tsec 0) tsec)))
                       :icon (when act 'check))))
      (list 'separator)
      (cl-loop for sec in '(0 15 30 60)
               for act = (= cur-out sec)
               collect
               (let ((tsec sec))
                 (list (if (= tsec 0)
                           "跳过片尾：关闭"
                         (format "跳过片尾：%d 秒" tsec))
                       (lambda ()
                         (egaf-podcast-api-set-podcast-pref
                          app pid :skip-outro (and (> tsec 0) tsec)))
                       :icon (when act 'check))))))))

(defun egaf-podcast-ui--episode-context-menu (app ev ep &optional source-list)
  "Open right-click context menu for episode EP at pointer event EV."
  (let* ((cl (egaf-podcast-ui--client app))
         (fav-p (plist-get ep :favorited))
         (done-p (plist-get ep :is-finished))
         (local-p (not (string-empty-p (or (plist-get ep :local-file) ""))))
         (share (or (and (not (string-empty-p (or (plist-get ep :share-url) "")))
                         (plist-get ep :share-url))
                    (plist-get ep :audio-url) ""))
         (pid (plist-get ep :pid)))
    (egaf-ui-popup-menu
     app ev
     (delq nil
           (list
            (list "立即播放"
                  (lambda () (egaf-podcast-api-play-episode cl app ep source-list))
                  :icon 'play :shortcut "RET")
            (list "展开单集播放页（简介 / 章节 / 逐字稿）"
                  (lambda ()
                    (egaf-podcast-ui--open-episode-player
                     app ep source-list 'shownotes))
                  :icon 'sparkles :shortcut "e")
            (list "下一集播放"
                  (lambda () (egaf-podcast-api-enqueue cl app ep t))
                  :icon 'skip-next)
            (list "加入待播列表"
                  (lambda () (egaf-podcast-api-enqueue cl app ep nil))
                  :icon 'plus)
            'separator
            (when (and (stringp pid) (not (string-empty-p pid)))
              (list (format "进入播客「%s」"
                            (or (plist-get ep :podcast-title) "主页"))
                    (lambda ()
                      (egaf-podcast-ui--open-podcast
                       app (list :pid pid
                                 :feed-url (plist-get ep :feed-url)
                                 :title (plist-get ep :podcast-title)
                                 :cover (plist-get ep :cover)
                                 :color (plist-get ep :podcast-color))))
                    :icon 'radio))
            (list (if fav-p "取消单集收藏" "收藏该单集")
                  (lambda () (egaf-podcast-api-toggle-favorite cl app ep))
                  :icon (if fav-p 'heart-filled 'heart) :shortcut "f")
            (list (if done-p "重置为未听" "标记为已听完")
                  (lambda ()
                    (egaf-podcast-api-mark-finished cl app ep (not done-p)))
                  :icon 'check)
            (if local-p
                (list "删除本地离线缓存"
                      (lambda () (egaf-podcast-api-delete-download cl app ep))
                      :icon 'trash :danger t)
              (list "离线缓存到本地"
                    (lambda () (egaf-podcast-api-download-episode cl app ep))
                    :icon 'download))
            (when (not (string-empty-p share))
              (list "复制单集链接"
                    (lambda ()
                      (kill-new share)
                      (egaf-podcast-api-notify app "已复制单集链接" 'info 1.6))
                    :icon 'copy)))))))

;;;; Top Clean Search & Open-RSS Chrome

(defun egaf-podcast-ui--top-search-header (app st vw)
  "Render airy top search bar + open RSS/OPML & appearance/settings actions."
  (let* ((cl (egaf-podcast-ui--client app))
         (nav (egaf-get app :nav 'discover))
         (subpage-p (memq nav '(podcast-detail search settings)))
         (in-settings-p (eq nav 'settings))
         (theme (egaf-get app :theme 'emacs))
         (font-preset (egaf-get app :font-preset 'wenkai))
         (compact-p (< vw 680.0)))
    (egaf-hstack
     :id 'pod-topbar :width 'fill :height 50.0 :flex-shrink 0.0
     :padding (if compact-p '(8 14 4 14) '(10 24 4 24))
     :gap (if compact-p 8.0 12.0) :align 'center :justify 'between
     :bg (egaf-style-get st :bg)
     (if subpage-p
         (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
           (egaf-ui-button "返回"
                           :id 'pod-back-btn :variant 'ghost :size 'xs
                           :icon 'chevron-left :radius 10.0
                           :on-click (lambda (_e) (egaf-podcast-ui--go-back app))))
       (egaf-hstack :id 'pod-brand :gap 8.0 :align 'center :flex-shrink 0.0
                    :cursor 'hand
                    :on-click (lambda (_e)
                                (egaf-podcast-ui--select-nav app 'discover))
         (egaf-podcast-ui--podcast-mark st 26.0)
         (unless (< vw 560.0)
           (egaf-text "播客" :size 16.0 :weight 'bold
                      :color (egaf-style-get st :text) :ellipsis nil))))

     (egaf-ui-search-bar
      :id 'pod-search-bar :input-id 'pod-search-input
      :bind :search-draft
      :submit-label "搜索" :submit-id 'pod-search-submit-btn
      :flex 1.0 :height 30.0 :radius 10.0
      :placeholder (if compact-p
                       "搜索播客或粘贴 RSS / 链接"
                     "搜索播客、单集，或粘贴 RSS / Apple / 小宇宙公开链接")
      :on-change (lambda (val)
                   (when (eq (egaf-untracked (egaf-get app :nav)) 'search)
                     (egaf-podcast-api-search-suggest cl app val)))
      :on-submit (lambda (val)
                   (egaf-podcast-api-search cl app val)))

     (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
       (egaf-ui-button (if compact-p "" "订阅源")
                       :id 'pod-add-feed-btn :variant 'secondary :size 'xs
                       :icon 'plus :radius 10.0
                       :tooltip "添加 RSS 订阅源 / 粘贴公开链接 / 导入导出 OPML (a)"
                       :on-click (lambda (_e) (egaf-podcast-ui--open-add-feed app)))
       (unless compact-p
         (egaf-ui-icon-button 'refresh :id 'pod-refresh-btn :size 28.0
                              :variant 'ghost :radius 10.0
                              :tooltip "刷新 RSS 订阅与热门目录 (g)"
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-clear-cache cl)
                                          (egaf-podcast-api-load-home cl app t))))
       (egaf-ui-appearance-button
        :app app :id 'pod-appearance-btn
        :compact compact-p :radius 10.0
        :themes egaf-podcast-ui--themes
        :current-theme theme
        :apply-theme (lambda (th)
                       (egaf-podcast-ui-apply-style app th nil)
                       (egaf-podcast-api-save-local-queue-async app))
        :presets (or egaf-podcast-font-presets egaf-typography-presets)
        :current-typography font-preset
        :apply-typography (lambda (fp)
                            (egaf-podcast-ui-apply-style app nil fp)
                            (egaf-podcast-api-save-local-queue-async app))
        :on-font-select (lambda (_pid lbl)
                          (egaf-podcast-api-notify
                           app (format "已切换字体：%s" lbl) 'info 1.8))
        :on-open-settings (lambda () (egaf-podcast-ui-toggle-settings app)))
       (egaf-ui-icon-button
        'settings :id 'pod-settings-btn :size 28.0
        :variant (if in-settings-p 'secondary 'ghost)
        :active in-settings-p :radius 10.0
        :tooltip "偏好设置 (,)"
        :on-click (lambda (_e) (egaf-podcast-ui-toggle-settings app)))))))

;;;; Memoized Episode Rows & Windowed Editorial Feed Sheet

(defun egaf-podcast-ui--section-title (st title &optional right-node)
  "Render clean bold section heading TITLE with optional RIGHT-NODE."
  (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0 :wrap t
    (egaf-text title :size 17.5 :weight 'bold
               :color (egaf-style-get st :text) :ellipsis t)
    right-node))

(egaf-defcomponent egaf-podcast-ui--episode-row-item
    (&key ep idx prefix source-list ranked hide-podcast cw dom-collection
          tag-text allow-delete-dl is-cur playing-p dl-percent)
  "Memoized `EpisodeRow' isolated from playback clock ticks via explicit `:deps'."
  :deps (list ep idx is-cur playing-p dl-percent cw ranked hide-podcast
              allow-delete-dl tag-text)
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (cl (egaf-podcast-ui--client app))
         (eid (plist-get ep :eid))
         (pid (plist-get ep :pid))
         (pfx (or prefix "feed"))
         (prog (or (plist-get ep :progress-sec) 0))
         (dur (max 1 (or (plist-get ep :duration) 1)))
         (pct (min 100 (round (* 100.0 (/ (float prog) (float dur))))))
         (done-p (or (plist-get ep :is-finished) (>= pct 96)))
         (resumable-p (and (> prog 10) (not done-p)))
         (summary (egaf-podcast-ui--clamp-str (plist-get ep :summary) 92))
         (pod-title (or (plist-get ep :podcast-title) ""))
         (pod-color (or (plist-get ep :podcast-color) ""))
         (local-p (not (string-empty-p (or (plist-get ep :local-file) ""))))
         (bytes (or (plist-get ep :bytes) 0))
         (tx-p (plist-get ep :has-transcript))
         (compact-p (and cw (< cw 480.0)))
         (show-quick-add (and cw (>= cw 560.0) (not allow-delete-dl)))
         (base-meta (string-join
                     (delq nil
                           (list tag-text
                                 (egaf-podcast-ui--short-minutes dur)
                                 (and tx-p "逐字稿")
                                 (and done-p "已听完")))
                     " · "))
         (accent-meta
          (string-join
           (delq nil
                 (list (when (numberp dl-percent)
                         (format "缓存中 %d%%" dl-percent))
                       (when (and local-p (not (numberp dl-percent)))
                         (if (> bytes 0)
                             (format "已离线 (%s)"
                                     (egaf-podcast-api-format-bytes bytes))
                           "已离线"))
                       (when resumable-p
                         (format "已听 %s"
                                 (egaf-podcast-api-format-sec prog)))))
           " · ")))
    (egaf-hstack
     :id (intern (format "pod-ep-row-%s-%d" pfx idx))
     :width 'fill :padding (if compact-p '(11 6) '(13 10))
     :gap (if compact-p 11.0 14.0) :align 'center :radius 12.0 :cursor 'hand
     :bg (when is-cur (egaf-podcast-ui--accent-wash st 0.08))
     :hover-style (unless is-cur
                    (list :bg (egaf-style-get st :surface-hover)))
     :dom-item (when dom-collection
                 (list :collection dom-collection
                       :item-id eid
                       :index idx
                       :object ep
                       :on-activate
                       (lambda ()
                         (egaf-podcast-api-play-episode cl app ep source-list))))
     :on-click (lambda (_e)
                 (egaf-podcast-ui--open-episode-player
                  app ep source-list 'shownotes))
     :on-context-menu (lambda (ev)
                        (egaf-podcast-ui--episode-context-menu
                         app ev ep source-list))
     (when ranked
       (egaf-box :width 24.0 :align 'center :flex-shrink 0.0
         (egaf-text (format "%d" (1+ idx))
                    :size 16.5 :weight 'bold :font (egaf-podcast-ui--num-font st)
                    :color (if (< idx 3)
                               (egaf-podcast-ui--accent st)
                             (egaf-style-get st :text-subtle))
                    :ellipsis nil)))
     (egaf-podcast-ui--cover-box st (plist-get ep :cover)
                                 :size (if compact-p 48.0 56.0)
                                 :radius 9.0
                                 :title (if (string-empty-p pod-title)
                                            (plist-get ep :title)
                                          pod-title)
                                 :color pod-color)
     (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
       (if (or hide-podcast (string-empty-p pod-title))
           (egaf-text (egaf-podcast-ui--short-date (plist-get ep :pub-date))
                      :size 12.0 :color (egaf-style-get st :text-muted)
                      :ellipsis nil)
         (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
           (egaf-box :id (intern (format "pod-ep-pod-%s-%d" pfx idx))
                     :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (when (and (stringp pid)
                                            (not (string-empty-p pid)))
                                   (egaf-podcast-ui--open-podcast
                                    app (list :pid pid
                                              :feed-url (plist-get ep :feed-url)
                                              :title pod-title
                                              :cover (plist-get ep :cover)
                                              :color pod-color))))
             (egaf-text pod-title :size 12.5 :weight 'medium
                        :color (egaf-style-get st :text-muted) :ellipsis t))
           (unless (string-empty-p (or (plist-get ep :pub-date) ""))
             (egaf-text (concat "· " (egaf-podcast-ui--short-date
                                      (plist-get ep :pub-date)))
                        :size 11.5 :color (egaf-style-get st :text-subtle)
                        :flex-shrink 0.0 :ellipsis nil))))
       (egaf-text (egaf-podcast-ui--clamp-str
                   (or (plist-get ep :title) "未命名单集") 88)
                  :width 'fill :size (if compact-p 14.0 15.5) :weight 'bold
                  :line-height 1.34
                  :color (if is-cur
                             (egaf-podcast-ui--accent st)
                           (egaf-style-get st :text))
                  :wrap t :max-lines 2)
       (when (and (not compact-p) (not (string-empty-p summary)))
         (egaf-text summary
                    :width 'fill :size 12.5 :line-height 1.4
                    :color (egaf-style-get st :text-secondary)
                    :ellipsis t))
       (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
         (egaf-text base-meta :size 11.5
                    :color (egaf-style-get st :text-muted) :ellipsis nil)
         (unless (string-empty-p accent-meta)
           (egaf-text (concat "· " accent-meta)
                      :size 11.5 :font (egaf-podcast-ui--num-font st)
                      :weight 'medium
                      :color (egaf-podcast-ui--accent st) :ellipsis t))))
     (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
       (when allow-delete-dl
         (egaf-ui-icon-button
          'trash :id (intern (format "pod-dl-del-%d" idx))
          :size 30.0 :variant 'ghost :radius 999.0
          :tooltip "删除本地离线缓存文件"
          :on-click (lambda (ev)
                      (egaf-stop-propagation ev)
                      (egaf-podcast-api-delete-download cl app ep))))
       (when show-quick-add
         (egaf-ui-icon-button
          'plus :id (intern (format "pod-ep-add-%s-%d" pfx idx))
          :size 30.0 :variant 'ghost :radius 999.0
          :tooltip "加入待播列表（右键查看更多操作）"
          :on-click (lambda (ev)
                      (egaf-stop-propagation ev)
                      (egaf-podcast-api-enqueue cl app ep nil))))
       (egaf-podcast-ui--circle-play-btn
        st playing-p
        :id (intern (format "pod-ep-play-%s-%d" pfx idx))
        :size 36.0
        :on-click (lambda (ev)
                    (egaf-stop-propagation ev)
                    (if is-cur
                        (egaf-podcast-api-toggle-play cl app)
                      (egaf-podcast-api-play-episode cl app ep source-list))))))))

(cl-defun egaf-podcast-ui--episode-sheet (app st episodes &key id prefix ranked
                                              hide-podcast cw empty-title empty-sub
                                              dom-collection dom-editable
                                              on-dom-commit allow-delete-dl
                                              max-items on-show-more)
  "Render progressive episode list subscribing only to primitive `:current-eid'."
  (let* ((cl (egaf-podcast-ui--client app))
         (cur-eid (egaf-get app :current-eid))
         (play-st (egaf-get app :play-state))
         (dl-eid (egaf-get app :downloading-eid))
         (dl-pct (when dl-eid
                   (plist-get (egaf-get app :download-progress) :percent)))
         (all-eps (if (and dom-collection (fboundp 'egaf-dom-draft-items))
                      (egaf-dom-draft-items app dom-collection episodes)
                    episodes))
         (total (length all-eps))
         (truncated-p (and (integerp max-items) (> max-items 0) (> total max-items)))
         (vis-eps (if truncated-p
                      (cl-subseq all-eps 0 max-items)
                    all-eps))
         (pfx (or prefix "sheet"))
         (dom-desc
          (when dom-collection
            (list :role 'collection
                  :collection dom-collection
                  :title (format "%s" dom-collection)
                  :items episodes
                  :get-id (lambda (e i) (or (plist-get e :eid) i))
                  :format-item (lambda (e i)
                                 (egaf-podcast-dom-format-episode e i cur-eid))
                  :editable dom-editable
                  :on-activate (lambda (e _i)
                                 (egaf-podcast-api-play-episode cl app e episodes))
                  :on-commit on-dom-commit))))
    (if (null vis-eps)
        (egaf-box :id id :width 'fill :padding '(28 20) :radius 16.0
                  :bg (egaf-style-get st :bg-subtle)
          (egaf-ui-empty-state (or empty-title "暂无单集")
                               :subtitle (or empty-sub
                                             "稍后刷新或添加新的 RSS 订阅源")
                               :icon 'radio))
      (egaf-vstack
       :id id :width 'fill
       :dom dom-desc
       (append
        (cl-loop for ep in vis-eps
                 for idx from 0
                 for eid = (plist-get ep :eid)
                 for is-cur = (and cur-eid eid (equal eid cur-eid))
                 for row-playing = (and is-cur (eq play-st 'playing))
                 for row-dl = (and dl-eid eid (equal eid dl-eid) (or dl-pct 0))
                 append
                 (delq nil
                       (list
                        (when (> idx 0)
                          (egaf-box :key (format "%s-div-%d" pfx idx)
                                    :width 'fill :padding '(0 10 0 84)
                            (egaf-divider
                             :color (egaf-style-get st :border-subtle))))
                        (egaf-podcast-ui--episode-row-item
                         :key (format "%s-ep-%s" pfx (or eid idx))
                         :ep ep :idx idx
                         :prefix pfx
                         :source-list all-eps
                         :ranked ranked
                         :hide-podcast hide-podcast
                         :cw cw
                         :allow-delete-dl allow-delete-dl
                         :dom-collection dom-collection
                         :is-cur is-cur
                         :playing-p row-playing
                         :dl-percent row-dl))))
        (when (and truncated-p (functionp on-show-more))
          (list
           (egaf-hstack :key (format "%s-more" pfx)
                        :width 'fill :justify 'center :padding '(12 0 4 0)
             (egaf-ui-button
              (format "加载更多单集（余 %d 集）" (- total (length vis-eps)))
              :id (intern (format "pod-more-%s-btn" pfx))
              :variant 'secondary :size 'xs :radius 999.0
              :on-click (lambda (_e) (funcall on-show-more)))))))))))

;;;; Tab 1: `发现` (Sticky Zero-Jitter 4-Channel Peer Bar: `精选 · 榜单 · 分类 · 播客库`)

(defun egaf-podcast-ui--discover-peer-tab (app st sym label width)
  "Render zero-jitter sticky peer channel tab with fixed WIDTH, size, and weight."
  (let* ((cl (egaf-podcast-ui--client app))
         (active (eq (egaf-get app :discover-sub 'picks) sym))
         (acc (egaf-podcast-ui--accent st)))
    (egaf-vstack
     :key (format "dsub-%s" sym)
     :id (intern (format "pod-disc-sub-%s" sym))
     :width width :height 36.0 :flex-shrink 0.0
     :justify 'between :align 'center :padding '(6 0 0 0)
     :cursor 'hand :focusable t
     :on-click (lambda (_e)
                 (egaf-set app :discover-sub sym)
                 (when (and (eq sym 'categories)
                            (null (egaf-untracked
                                   (egaf-get app :discover-cat-id))))
                   (when-let* ((fc (car (egaf-untracked
                                         (egaf-get app :categories)))))
                     (egaf-podcast-api-load-category
                      cl app (plist-get fc :id) (plist-get fc :name)))))
     (egaf-text label
                :size 15.0 :weight 'medium :align 'center
                :color (if active
                           (egaf-style-get st :text)
                         (egaf-style-get st :text-muted))
                :ellipsis nil)
     (egaf-box :width 20.0 :height 2.5 :radius 99.0
               :bg acc :opacity (if active 1.0 0.0)))))

(defun egaf-podcast-ui--continue-card (app st ep idx source-list)
  "Render compact `继续收听' resume card for in-progress episodes."
  (let* ((cl (egaf-podcast-ui--client app))
         (prog (max 0 (or (plist-get ep :progress-sec) 0)))
         (dur (max 1 (or (plist-get ep :duration) 1)))
         (frac (min 1.0 (max 0.02 (/ (float prog) (float dur)))))
         (cur-eid (egaf-get app :current-eid))
         (is-cur (and cur-eid (equal (plist-get ep :eid) cur-eid)))
         (playing-p (and is-cur (eq (egaf-get app :play-state) 'playing)))
         (pod-title (or (plist-get ep :podcast-title) "播客"))
         (pod-color (or (plist-get ep :podcast-color) "")))
    (egaf-vstack
     :key (format "cont-%s" (plist-get ep :eid))
     :id (intern (format "pod-continue-card-%d" idx))
     :width 'fill :padding '(12 14) :gap 10.0 :radius 14.0 :cursor 'hand
     :bg (egaf-style-get st :bg-subtle)
     :hover-style (list :bg (egaf-style-get st :surface-hover))
     :on-click (lambda (_e)
                 (egaf-podcast-ui--open-episode-player
                  app ep source-list 'shownotes))
     (egaf-hstack :width 'fill :gap 11.0 :align 'center
       (egaf-podcast-ui--cover-box st (plist-get ep :cover)
                                   :size 46.0 :radius 8.0
                                   :title pod-title :color pod-color)
       (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
         (egaf-text pod-title :size 11.5 :weight 'medium
                    :color (egaf-style-get st :text-muted) :ellipsis t)
         (egaf-text (or (plist-get ep :title) "") :size 13.5 :weight 'bold
                    :color (egaf-style-get st :text) :ellipsis t)
         (egaf-text (format "已听 %s · 剩余 %s"
                            (egaf-podcast-api-format-sec prog)
                            (egaf-podcast-api-format-sec (max 0 (- dur prog))))
                    :size 11.0 :font (egaf-podcast-ui--num-font st)
                    :color (egaf-podcast-ui--accent st) :ellipsis t))
       (egaf-podcast-ui--circle-play-btn
        st playing-p
        :id (intern (format "pod-continue-play-%d" idx))
        :size 34.0
        :on-click (lambda (ev)
                    (egaf-stop-propagation ev)
                    (if is-cur
                        (egaf-podcast-api-toggle-play cl app)
                      (egaf-podcast-api-play-episode cl app ep source-list)))))
     (egaf-ui-progress frac :height 3.5 :style st))))

(defun egaf-podcast-ui--editorial-pick-card (app st ep idx source-list)
  "Render `精选单集' card with real cover, circular `▶' & highlight quote box."
  (let* ((cl (egaf-podcast-ui--client app))
         (pid (plist-get ep :pid))
         (pod-title (or (plist-get ep :podcast-title) "精选单集"))
         (pod-color (or (plist-get ep :podcast-color) ""))
         (quote-txt (egaf-podcast-ui--clamp-str
                     (let ((q (string-trim (or (plist-get ep :pick-comment) ""))))
                       (if (not (string-empty-p q))
                           q
                         (or (plist-get ep :summary)
                             "近期值得收听的热门播客单集")))
                     96))
         (cur-eid (egaf-get app :current-eid))
         (is-cur (and cur-eid (equal (plist-get ep :eid) cur-eid)))
         (playing-p (and is-cur (eq (egaf-get app :play-state) 'playing))))
    (egaf-vstack
     :key (format "pick-%s" (plist-get ep :eid))
     :id (intern (format "pod-pick-card-%d" idx))
     :width 'fill :padding '(16 16) :gap 12.0 :radius 16.0 :cursor 'hand
     :bg (egaf-style-get st :bg-subtle)
     :hover-style (list :bg (egaf-style-get st :surface-hover))
     :on-click (lambda (_e)
                 (egaf-podcast-ui--open-episode-player
                  app ep source-list 'shownotes))
     :on-context-menu (lambda (ev)
                        (egaf-podcast-ui--episode-context-menu
                         app ev ep source-list))
     (egaf-hstack :width 'fill :gap 12.0 :align 'center
       (egaf-podcast-ui--cover-box st (plist-get ep :cover)
                                   :size 60.0 :radius 10.0
                                   :title pod-title :color pod-color)
       (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
         (egaf-box :cursor 'hand
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (when (and (stringp pid)
                                          (not (string-empty-p pid)))
                                 (egaf-podcast-ui--open-podcast
                                  app (list :pid pid
                                            :feed-url (plist-get ep :feed-url)
                                            :title pod-title
                                            :cover (plist-get ep :cover)
                                            :color pod-color))))
           (egaf-text pod-title :size 12.0 :weight 'medium
                      :color (egaf-style-get st :text-muted) :ellipsis t))
         (egaf-text (or (plist-get ep :title) "")
                    :width 'fill :size 14.5 :weight 'bold :line-height 1.34
                    :color (egaf-style-get st :text) :wrap t :max-lines 2))
       (egaf-podcast-ui--circle-play-btn
        st playing-p
        :id (intern (format "pod-pick-play-%d" idx))
        :size 34.0
        :on-click (lambda (ev)
                    (egaf-stop-propagation ev)
                    (if is-cur
                        (egaf-podcast-api-toggle-play cl app)
                      (egaf-podcast-api-play-episode cl app ep source-list)))))
     (egaf-box :width 'fill :padding '(10 12) :radius 10.0
               :bg (egaf-podcast-ui--sheet-bg st)
       (egaf-text (format "“%s”" quote-txt)
                  :width 'fill :size 12.0 :line-height 1.45
                  :color (egaf-style-get st :text-secondary)
                  :wrap t :max-lines 2))
     (egaf-text (format "精选单集 · %s%s"
                        (egaf-podcast-ui--short-minutes (plist-get ep :duration))
                        (if (string-empty-p (or (plist-get ep :pub-date) ""))
                            ""
                          (concat " · " (egaf-podcast-ui--short-date
                                         (plist-get ep :pub-date)))))
                :size 11.5 :color (egaf-style-get st :text-muted) :ellipsis t))))

(egaf-defcomponent egaf-podcast-ui--podcast-card-item (&key pod idx)
  "Memoized podcast directory card for `< 1 ms' optimistic `+ 订阅' updates."
  :deps (list pod idx)
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (cl (egaf-podcast-ui--client app))
         (sub-p (plist-get pod :subscribed))
         (title (or (plist-get pod :title) "未命名播客"))
         (cat (or (plist-get pod :category) ""))
         (ep-cnt (or (plist-get pod :episode-count) 0))
         (color (or (plist-get pod :color) "")))
    (egaf-vstack
     :id (intern (format "pod-card-%d" idx))
     :width 'fill :padding '(14 15) :gap 10.0 :radius 14.0 :cursor 'hand
     :bg (egaf-style-get st :bg-subtle)
     :hover-style (list :bg (egaf-style-get st :surface-hover))
     :on-click (lambda (_e) (egaf-podcast-ui--open-podcast app pod))
     (egaf-hstack :width 'fill :gap 12.0 :align 'center
       (egaf-podcast-ui--cover-box st (plist-get pod :cover)
                                   :size 60.0 :radius 10.0
                                   :title title :color color)
       (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
         (egaf-text title :size 14.5 :weight 'bold
                    :color (egaf-style-get st :text) :ellipsis t)
         (egaf-text (if (string-empty-p (or (plist-get pod :author) ""))
                        "播客节目"
                      (plist-get pod :author))
                    :size 12.0 :color (egaf-style-get st :text-muted) :ellipsis t)
         (egaf-text (cond
                     ((and (> ep-cnt 0) (not (string-empty-p cat)))
                      (format "%d 集 · %s" ep-cnt cat))
                     ((> ep-cnt 0)
                      (format "%d 集" ep-cnt))
                     ((not (string-empty-p cat))
                      cat)
                     (t "RSS 订阅"))
                    :size 11.0 :color (egaf-style-get st :text-subtle)
                    :ellipsis t))
       (egaf-ui-button (if sub-p "已订阅" "+ 订阅")
                       :id (intern (format "pod-card-sub-%d" idx))
                       :variant (if sub-p 'ghost 'secondary)
                       :size 'xs :radius 999.0
                       :on-click (lambda (ev)
                                   (egaf-stop-propagation ev)
                                   (egaf-podcast-api-toggle-subscribe
                                    cl app pod))))
     (unless (string-empty-p (or (plist-get pod :brief) ""))
       (egaf-text (egaf-podcast-ui--clamp-str (plist-get pod :brief) 96)
                  :width 'fill :size 12.0 :line-height 1.42
                  :color (egaf-style-get st :text-secondary)
                  :wrap t :max-lines 2)))))

(defun egaf-podcast-ui--podcast-card (_app _st pod idx)
  "Instantiate memoized `egaf-podcast-ui--podcast-card-item' for POD at IDX."
  (egaf-podcast-ui--podcast-card-item
   :key (format "pod-%s-%d" (or (plist-get pod :pid) idx) idx)
   :pod pod :idx idx))

(defun egaf-podcast-ui--render-category-channel (app st cw)
  "Render dedicated `分类' peer view (`近期热门' · `为你推荐' · `全部节目')."
  (let* ((cl (egaf-podcast-ui--client app))
         (cats (egaf-get app :categories))
         (cat-expanded (egaf-get app :cat-strip-expanded))
         (fold-cats (and (< cw 640.0) (> (length cats) 6)))
         (vis-cats (if (and fold-cats (not cat-expanded))
                       (cl-subseq cats 0 6)
                     cats))
         (cat-name (or (egaf-get app :discover-cat)
                       (and cats (plist-get (car cats) :name))
                       "分类"))
         (cat-id (or (egaf-get app :discover-cat-id)
                     (and cats (plist-get (car cats) :id))))
         (pods (egaf-get app :category-podcasts))
         (eps (egaf-get app :category-episodes))
         (loading (egaf-get app :category-loading)))
    (egaf-vstack :id 'pod-category-channel :width 'fill :gap 16.0
      (egaf-hstack :id 'pod-cat-strip :width 'fill :gap 6.0 :align 'center :wrap t
        (append
         (cl-loop for c in vis-cats
                  for idx from 0
                  for cid = (plist-get c :id)
                  for nm = (plist-get c :name)
                  for active = (equal cid cat-id)
                  collect
                  (let ((target-id cid)
                        (target-nm nm))
                    (egaf-ui-button
                     nm
                     :key (format "cat-%s" cid)
                     :id (intern (format "pod-cat-%d" idx))
                     :variant (if active 'secondary 'ghost)
                     :active active
                     :size 'xs :radius 999.0
                     :on-click (lambda (_e)
                                 (egaf-podcast-api-load-category
                                  cl app target-id target-nm)))))
         (when fold-cats
           (list
            (egaf-ui-button
             (if cat-expanded "收起" (format "更多 (%d)" (- (length cats) 6)))
             :id 'pod-cat-fold-btn :variant 'ghost :size 'xs :radius 999.0
             :on-click (lambda (_e)
                         (egaf-update app :cat-strip-expanded #'not)))))))

      (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0 :wrap t
        (egaf-text (format "分类频道 · %s" cat-name)
                   :size 17.5 :weight 'bold
                   :color (egaf-style-get st :text) :ellipsis nil)
        (egaf-ui-segmented
         (list '(hot "近期热门") '(recommend "为你推荐") '(all "全部节目"))
         :id 'pod-cat-tabs :bind :category-tab :item-width 82.0
         :on-change (lambda (next)
                      (when cat-id
                        (egaf-podcast-api-load-category
                         cl app cat-id cat-name next)))))

      (if (and loading (null pods) (null eps))
          (egaf-ui-skeleton :height 84.0 :lines 4 :gap 14.0 :animate t)
        (egaf-vstack :width 'fill :gap 18.0
          (when pods
            (egaf-vstack :width 'fill :gap 10.0
              (egaf-podcast-ui--section-title
               st (format "%s · 精选播客 (%d)" cat-name (length pods)))
              (egaf-grid :id 'pod-cat-pods-grid :width 'fill
                         :cols (egaf-podcast-ui--cols-for cw 3 256.0) :gap 14.0
                (cl-loop for p in pods
                         for idx from 0
                         collect (egaf-podcast-ui--podcast-card
                                  app st p (+ 100 idx))))))
          (when eps
            (egaf-vstack :width 'fill :gap 8.0
              (egaf-podcast-ui--section-title
               st (format "%s · 推荐单集 (%d)" cat-name (length eps)))
              (egaf-podcast-ui--episode-sheet
               app st eps
               :id 'pod-cat-eps-sheet :prefix "catep" :cw cw :max-items 24)))
          (when (and (null pods) (null eps))
            (egaf-ui-empty-state "该分类下暂无节目"
                                 :subtitle "切换「全部节目」或选择其他分类看看"
                                 :icon 'radio)))))))

(defun egaf-podcast-ui--render-discover (app st cw)
  "Render Tab 1 `发现' with sticky zero-jitter 4-channel bar (`精选·榜单·分类·播客库')."
  (let* ((cl (egaf-podcast-ui--client app))
         (dsub (egaf-get app :discover-sub 'picks))
         (country (or (egaf-get app :directory-country) "CN"))
         (picks (or (egaf-get app :editor-picks)
                    (cl-subseq (or (egaf-get app :discover-episodes) nil)
                               0 (min 3 (length (egaf-get app :discover-episodes))))))
         (chart-tab (egaf-get app :chart-tab 'hot))
         (chart-eps (pcase chart-tab
                      ('trending (egaf-get app :chart-trending))
                      ('new-star (egaf-get app :chart-new-star))
                      (_         (egaf-get app :chart-hot))))
         (pods (egaf-get app :discover-podcasts))
         (tech-pods (egaf-get app :discover-tech-podcasts))
         (disc-eps (or (egaf-get app :discover-episodes) chart-eps))
         (in-progress
          (when (eq dsub 'picks)
            (let ((seen (make-hash-table :test #'equal))
                  (out nil))
              (dolist (e (append (egaf-get app :history)
                                 (egaf-get app :queue)
                                 (egaf-get app :inbox)))
                (let ((eid (plist-get e :eid))
                      (prog (or (plist-get e :progress-sec) 0))
                      (dur (max 1 (or (plist-get e :duration) 1))))
                  (when (and eid (not (gethash eid seen))
                             (> prog 15)
                             (not (plist-get e :is-finished))
                             (< (/ (float prog) (float dur)) 0.96))
                    (puthash eid t seen)
                    (push e out))))
              (nreverse out))))
         (home-err (egaf-get app :home-error))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (tab-gap (if (< cw 460.0) 4.0 12.0)))
    (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
      (egaf-hstack
       :id 'pod-discover-tabbar :width 'fill :height 40.0 :flex-shrink 0.0
       :padding (list 2 pad-x 0 pad-x) :justify 'between :align 'center
       :bg (egaf-style-get st :bg)
       :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
       (egaf-hstack :gap tab-gap :align 'center
         (egaf-podcast-ui--discover-peer-tab app st 'picks "精选" 44.0)
         (egaf-podcast-ui--discover-peer-tab app st 'charts "榜单" 44.0)
         (egaf-podcast-ui--discover-peer-tab app st 'categories "分类" 44.0)
         (egaf-podcast-ui--discover-peer-tab app st 'podcasts "播客库" 56.0))
       (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
         (egaf-box :id 'pod-region-btn :width 60.0 :height 26.0 :radius 999.0
                   :align 'center :justify 'center :cursor 'hand :focusable t
                   :bg (egaf-style-get st :surface-2)
                   :border (egaf-style-get st :border-subtle) :border-width 1.0
                   :hover-style (list :bg (egaf-style-get st :surface-hover))
                   :tooltip "切换中文 / 全球 (Global) 播客目录"
                   :on-click (lambda (_e)
                               (egaf-podcast-api-switch-country cl app))
           (egaf-text (if (equal country "US") "Global" "中文")
                      :size 11.5 :weight 'medium :align 'center
                      :color (egaf-style-get st :text-secondary) :ellipsis nil))
         (egaf-box :id 'pod-discover-refresh-btn :width 28.0 :height 28.0
                   :align 'center :justify 'center :radius 999.0
                   :cursor 'hand :focusable t
                   :tooltip "换一批精选推荐"
                   :hover-style (list :bg (egaf-style-get st :surface-hover))
                   :on-click (lambda (_e)
                               (egaf-podcast-api-refresh-discover cl app))
           (egaf-podcast-ui--podcast-mark st 22.0))))

      (egaf-scroll :key 'pod-discover-scroll :scroll-id 'pod-discover-scroll
                   :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                   :show-scrollbar t
        (egaf-vstack :width 'fill :padding (list 14 pad-x 22 pad-x) :gap 20.0
          (when (and home-err (null disc-eps) (null pods))
            (egaf-hstack :width 'fill :padding '(12 16) :radius 12.0
                         :justify 'between :align 'center
                         :bg (egaf-style-get st :bg-subtle)
              (egaf-text (format "目录同步遇到网络问题：%s" home-err)
                         :flex 1.0 :size 12.5
                         :color (egaf-style-get st :text-secondary))
              (egaf-ui-button "重试" :variant 'secondary :size 'xs :radius 999.0
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-load-home cl app t)))))

          (pcase dsub
            ('categories
             (egaf-podcast-ui--render-category-channel app st cw))
            ('charts
             (egaf-vstack :width 'fill :gap 12.0
               (egaf-podcast-ui--section-title
                st "热门播客榜"
                (egaf-ui-segmented
                 '((hot "热门榜") (trending "飙升榜") (new-star "新锐榜"))
                 :id 'pod-chart-tabs :bind :chart-tab :item-width 74.0))
               (egaf-podcast-ui--episode-sheet
                app st chart-eps
                :id 'pod-chart-sheet :prefix "chart" :ranked t :cw cw)))
            ('podcasts
             (egaf-vstack :width 'fill :gap 12.0
               (egaf-podcast-ui--section-title
                st (format "热门播客 (%d)" (length pods))
                (egaf-ui-button "+ 添加自定义 RSS"
                                :variant 'ghost :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-podcast-ui--open-add-feed app))))
               (if (null pods)
                   (egaf-ui-empty-state
                    "正在同步播客目录…"
                    :subtitle "也可点击右上角「订阅源」直接粘贴任意 RSS 或 OPML"
                    :icon 'radio)
                 (egaf-grid :id 'pod-pods-grid :width 'fill
                            :cols (egaf-podcast-ui--cols-for cw 3 256.0) :gap 14.0
                   (cl-loop for p in pods
                            for idx from 0
                            collect (egaf-podcast-ui--podcast-card app st p idx))))))
            (_
             (egaf-vstack :width 'fill :gap 22.0
               (when in-progress
                 (egaf-vstack :width 'fill :gap 10.0
                   (egaf-podcast-ui--section-title
                    st "继续收听"
                    (egaf-ui-button "全部历史"
                                    :id 'pod-goto-history-btn
                                    :variant 'ghost :size 'xs :radius 999.0
                                    :on-click (lambda (_e)
                                                (egaf-podcast-ui--select-nav
                                                 app 'history))))
                   (egaf-grid :id 'pod-continue-grid :width 'fill
                              :cols (egaf-podcast-ui--cols-for cw 2 290.0)
                              :gap 12.0
                     (cl-loop for ep in (cl-subseq in-progress
                                                   0 (min 2 (length in-progress)))
                              for idx from 0
                              collect (egaf-podcast-ui--continue-card
                                       app st ep idx in-progress)))))
               (when picks
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-podcast-ui--section-title st "今日精选单集")
                   (egaf-grid :id 'pod-picks-grid :width 'fill
                              :cols (egaf-podcast-ui--cols-for cw 3 276.0)
                              :gap 14.0
                     (cl-loop for ep in (cl-subseq picks 0 (min 3 (length picks)))
                              for idx from 0
                              collect (egaf-podcast-ui--editorial-pick-card
                                       app st ep idx picks)))))
               (when disc-eps
                 (egaf-vstack :width 'fill :gap 8.0
                   (egaf-podcast-ui--section-title
                    st "为你推荐 · 近期更新"
                    (egaf-ui-button "换一批"
                                    :id 'pod-recommend-more-btn
                                    :variant 'ghost :size 'xs
                                    :icon 'refresh :radius 999.0
                                    :on-click (lambda (_e)
                                                (egaf-podcast-api-refresh-discover
                                                 cl app))))
                   (egaf-podcast-ui--episode-sheet
                    app st (cl-subseq disc-eps 0 (min 3 (length disc-eps)))
                    :id 'pod-discover-sheet :prefix "disc" :cw cw)))
               (when tech-pods
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-podcast-ui--section-title
                    st "科技与工程前沿"
                    (egaf-ui-button "浏览分类"
                                    :id 'pod-goto-cats-btn
                                    :variant 'ghost :size 'xs :radius 999.0
                                    :on-click (lambda (_e)
                                                (egaf-podcast-ui--select-nav
                                                 app 'categories))))
                   (egaf-grid :id 'pod-tech-grid :width 'fill
                              :cols (egaf-podcast-ui--cols-for cw 3 256.0)
                              :gap 14.0
                     (cl-loop for p in (cl-subseq tech-pods
                                                  0 (min 3 (length tech-pods)))
                              for idx from 0
                              collect (egaf-podcast-ui--podcast-card
                                       app st p (+ 200 idx))))))
               (egaf-vstack :width 'fill :gap 10.0
                 (egaf-podcast-ui--section-title
                  st "热门播客榜"
                  (egaf-hstack :gap 8.0 :align 'center
                    (egaf-ui-segmented
                     '((hot "热门榜") (trending "飙升榜") (new-star "新锐榜"))
                     :id 'pod-chart-tabs :bind :chart-tab
                     :item-width (if (< cw 480.0) 58.0 74.0))
                    (unless (< cw 460.0)
                      (egaf-ui-button "完整榜单"
                                      :id 'pod-goto-charts-btn
                                      :variant 'ghost :size 'xs :radius 999.0
                                      :on-click (lambda (_e)
                                                  (egaf-set app :discover-sub
                                                            'charts))))))
                 (egaf-podcast-ui--episode-sheet
                  app st (cl-subseq chart-eps 0 (min 3 (length chart-eps)))
                  :id 'pod-chart-sheet :prefix "chart" :ranked t :cw cw))
               (when pods
                 (egaf-vstack :width 'fill :gap 12.0
                   (egaf-podcast-ui--section-title
                    st "热门播客"
                    (egaf-ui-button "全部节目"
                                    :id 'pod-goto-pods-btn
                                    :variant 'ghost :size 'xs :radius 999.0
                                    :on-click (lambda (_e)
                                                (egaf-set app :discover-sub
                                                          'podcasts))))
                   (egaf-grid :id 'pod-pods-grid :width 'fill
                              :cols (egaf-podcast-ui--cols-for cw 3 256.0)
                              :gap 14.0
                     (cl-loop for p in (cl-subseq pods 0 (min 3 (length pods)))
                              for idx from 0
                              collect (egaf-podcast-ui--podcast-card
                                       app st p idx)))))))))))))

;;;; Tab 2: `订阅` (Collapsible RSS Cover Shelf + Inline Filter + Windowed Updates)

(defun egaf-podcast-ui--resolve-sub-tile-dp ()
  "Resolve `egaf-podcast-subscription-icon-size' (`'auto' default) into `1x dp'."
  (let ((spec (and (boundp 'egaf-podcast-subscription-icon-size)
                   egaf-podcast-subscription-icon-size)))
    (cond
     ((or (null spec) (eq spec 'auto)) 48.0)
     ((numberp spec) (max 36.0 (min 96.0 (float spec))))
     (t (/ (egaf-resolve-dim spec :default-dp 48.0 :min-dp 36.0 :max-dp 96.0)
           (max 0.5 (float (egaf-scale))))))))

(defun egaf-podcast-ui--subscription-shelf (app st subs cw)
  "Render compact single-row `我的订阅' strip via `egaf-ui-fold-strip'."
  (let* ((cl (egaf-podcast-ui--client app))
         (filter (egaf-get app :sub-filter 'all))
         (sub-sort (egaf-get app :sub-sort 'updated))
         (sub-q (string-trim (or (egaf-get app :sub-query) "")))
         (expanded-p (or (egaf-get app :sub-shelf-expanded)
                         (eq filter 'starred)
                         (not (string-empty-p sub-q))))
         (sort-loading (egaf-get app :sub-sort-loading))
         (stats (egaf-get app :user-stats))
         (all-subs (if (fboundp 'egaf-dom-draft-items)
                       (egaf-dom-draft-items app 'subscriptions subs)
                     subs))
         (star-filtered (if (eq filter 'starred)
                            (cl-remove-if-not (lambda (p) (plist-get p :starred))
                                              all-subs)
                          all-subs))
         (vis-subs (if (string-empty-p sub-q)
                       star-filtered
                     (let ((lq (downcase sub-q)))
                       (cl-remove-if-not
                        (lambda (p)
                          (or (string-search lq (downcase
                                                 (or (plist-get p :title) "")))
                              (string-search lq (downcase
                                                 (or (plist-get p :author) "")))))
                        star-filtered))))
         (total-cnt (if (or (eq filter 'starred) (not (string-empty-p sub-q)))
                        (length vis-subs)
                      (max (length all-subs)
                           (or (and stats (plist-get stats :subscription-count))
                               0))))
         (base-sz (egaf-podcast-ui--resolve-sub-tile-dp))
         (tile-sz (max 36.0 (if (< cw 500.0) (- base-sz 4.0) base-sz)))
         (cell-w (+ tile-sz 10.0))
         (gap-x 8.0)
         (pad-x (if (< cw 600.0) 28.0 52.0))
         (narrow-sort (< cw 540.0))
         (sort-controls
          (egaf-hstack :gap 4.0 :align 'center :wrap t
            (cl-loop for (mode lbl) in '((updated "最近更新")
                                         (subscribed "订阅时间")
                                         (starred "星标置顶"))
                     for act = (eq sub-sort mode)
                     collect
                     (let ((target-mode mode))
                       (egaf-ui-button
                        (if (and act sort-loading) (concat lbl "…") lbl)
                        :key (format "subsort-%s" mode)
                        :id (intern (format "pod-sub-sort-%s" mode))
                        :variant (if act 'secondary 'ghost)
                        :active act
                        :size 'xs :radius 999.0
                        :on-click (lambda (_e)
                                    (egaf-podcast-api-load-subscriptions
                                     cl app target-mode))))))))
    (egaf-vstack
     :width 'fill :gap 8.0
     :dom (list :role 'collection
                :collection 'subscriptions
                :title "我的订阅"
                :items subs
                :get-id (lambda (p i) (or (plist-get p :pid) i))
                :format-item #'egaf-podcast-dom-format-podcast
                :editable t
                :on-commit (lambda (diff rb)
                             (egaf-podcast-dom-commit-subscriptions
                              cl app diff rb)))
     (when (or expanded-p (> (length all-subs) 6))
       (egaf-hstack :width 'fill :justify 'between :align 'center
                    :gap 8.0 :wrap t
         (egaf-ui-search-bar
          :id 'pod-sub-search-bar :input-id 'pod-sub-search-input
          :bind :sub-query :flex 1.0 :height 28.0 :radius 8.0
          :placeholder "筛选已订阅播客名称或主播…")
         (when narrow-sort sort-controls)))
     (when (and narrow-sort (not (or expanded-p (> (length all-subs) 6))))
       sort-controls)
     (if (null vis-subs)
         (egaf-vstack :id 'pod-sub-shelf :width 'fill :gap 8.0
           (egaf-hstack :width 'fill :justify 'between :align 'center
             (egaf-text (if (eq filter 'starred) "星标常听 (0)" "我的订阅 (0)")
                        :size 14.5 :weight 'bold
                        :color (egaf-style-get st :text))
             (unless narrow-sort sort-controls))
           (egaf-text (cond
                       ((not (string-empty-p sub-q))
                        (format "未找到匹配「%s」的已订阅播客。" sub-q))
                       ((eq filter 'starred)
                        "暂未设置星标常听播客，右键任意已订阅播客即可设为星标。")
                       (t
                        "暂未订阅播客，去「发现」页点 + 订阅或点击右上角导入 RSS / OPML。"))
                      :size 12.5 :color (egaf-style-get st :text-muted)))
       (egaf-ui-fold-strip
        :key 'pod-sub-fold-strip
        :id 'pod-sub-shelf
        :toggle-id 'pod-sub-expand-btn
        :bind :sub-shelf-expanded
        :expanded expanded-p
        :title (if (eq filter 'starred) "星标常听" "我的订阅")
        :title-color (egaf-style-get st :text)
        :count total-cnt
        :header-right (unless narrow-sort sort-controls)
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
             :id (intern (format "pod-sub-card-%d" idx))
             :width cell-w :padding '(3 2) :radius 8.0
             :gap 4.0 :align 'center :cursor 'hand
             :hover-style (list :bg (egaf-style-get st :surface-hover))
             :dom-item (list :collection 'subscriptions
                             :item-id (plist-get pod :pid)
                             :index idx
                             :object pod)
             :on-click (lambda (_e)
                         (egaf-podcast-ui--open-podcast app target-pod))
             :on-context-menu
             (lambda (ev)
               (let ((star-p (plist-get target-pod :starred))
                     (furl (or (plist-get target-pod :feed-url) "")))
                 (egaf-ui-popup-menu
                  app ev
                  (delq nil
                        (list
                         (list "进入播客主页"
                               (lambda ()
                                 (egaf-podcast-ui--open-podcast app target-pod))
                               :icon 'radio)
                         (list (if star-p "取消星标常听" "设为星标常听")
                               (lambda ()
                                 (egaf-podcast-api-toggle-star
                                  cl app target-pod))
                               :icon (if star-p 'star 'star-filled))
                         (when (not (string-empty-p furl))
                           (list "复制 RSS 订阅源地址"
                                 (lambda ()
                                   (kill-new furl)
                                   (egaf-podcast-api-notify
                                    app (format "已复制 RSS：%s" furl) 'info 2.0))
                                 :icon 'copy))
                         'separator
                         (list "取消订阅该播客"
                               (lambda ()
                                 (egaf-podcast-api-toggle-subscribe
                                  cl app target-pod))
                               :icon 'close :danger t))))))
             (egaf-podcast-ui--cover-box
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

(defun egaf-podcast-ui--render-subscriptions (app st cw)
  "Render Tab 2 `订阅': Cover Strip + Windowed Chronological Updates Feed."
  (let* ((cl (egaf-podcast-ui--client app))
         (subs (egaf-get app :subscriptions))
         (inbox (egaf-get app :inbox))
         (limit (or (egaf-get app :inbox-limit) 16))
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
         (total-filtered (length filtered))
         (unplayed-cnt (cl-count-if-not
                        (lambda (e) (plist-get e :is-finished)) filtered))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (more-fn (lambda (&rest _)
                    (egaf-podcast-ui--bump-limit app :inbox-limit total-filtered))))
    (egaf-scroll :key 'pod-sub-scroll :scroll-id 'pod-sub-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
                 :on-reach-end more-fn
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 18.0
        (egaf-podcast-ui--subscription-shelf app st subs cw)
        (egaf-divider :color (egaf-style-get st :border-subtle))

        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (egaf-ui-button "全部更新"
                            :id 'pod-sub-filter-all :size 'xs :radius 999.0
                            :variant (if (eq filter 'all) 'secondary 'ghost)
                            :active (eq filter 'all)
                            :on-click (lambda (_e)
                                        (egaf-batch
                                          (egaf-set app :sub-filter 'all)
                                          (egaf-set app :inbox-limit 16))))
            (egaf-ui-button "星标常听"
                            :id 'pod-sub-filter-starred :size 'xs :radius 999.0
                            :icon 'star
                            :variant (if (eq filter 'starred) 'secondary 'ghost)
                            :active (eq filter 'starred)
                            :on-click (lambda (_e)
                                        (egaf-batch
                                          (egaf-set app :sub-filter 'starred)
                                          (egaf-set app :inbox-limit 16))))
            (egaf-ui-button "未听完"
                            :id 'pod-sub-filter-unplayed :size 'xs :radius 999.0
                            :variant (if (eq filter 'unplayed) 'secondary 'ghost)
                            :active (eq filter 'unplayed)
                            :on-click (lambda (_e)
                                        (egaf-batch
                                          (egaf-set app :sub-filter 'unplayed)
                                          (egaf-set app :inbox-limit 16)))))
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (when (> unplayed-cnt 0)
              (egaf-ui-button "全部已听"
                              :id 'pod-sub-mark-read-btn :variant 'ghost
                              :size 'xs :icon 'check :radius 999.0
                              :tooltip "将当前更新列表全部标记为已听完"
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-mark-finished
                                           cl app filtered t))))
            (egaf-ui-button "OPML"
                            :id 'pod-sub-opml-btn :variant 'ghost
                            :size 'xs :radius 999.0
                            :on-click (lambda (_e)
                                        (egaf-podcast-ui--open-add-feed app)))
            (when filtered
              (egaf-ui-button "连播最新"
                              :id 'pod-play-latest-btn :variant 'secondary
                              :size 'xs :icon 'play :radius 999.0
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-play-episode
                                           cl app (car filtered) filtered))))))

        (egaf-podcast-ui--episode-sheet
         app st filtered
         :id 'pod-inbox-sheet :prefix "inbox" :cw cw
         :dom-collection 'inbox
         :max-items limit
         :on-show-more more-fn
         :empty-title "该筛选下暂无更新"
         :empty-sub "切换到「全部更新」或点击右上角添加更多 RSS 订阅源")))))

;;;; Tab 3: `我的` (`收听统计` + `收听历史 · 我的收藏 · 书签笔记 · 离线下载`)

(defun egaf-podcast-ui--mileage-hero-card (app st subs cw)
  "Render `收听统计' hero & per-podcast cover-tip bar chart."
  (let* ((stats (egaf-get app :user-stats))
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
         (shown-pods (if m-expanded
                         real-ranked
                       (cl-subseq real-ranked 0 (min 4 (length real-ranked)))))
         (max-psec (float (max 1 (if real-ranked
                                     (apply #'max
                                            (mapcar
                                             (lambda (p)
                                               (or (plist-get p :played-seconds) 0))
                                             real-ranked))
                                   1))))
         (max-bar-w (max 116.0 (min 340.0 (* 0.46 cw)))))
    (egaf-vstack
     :id 'pod-mileage-card :width 'fill :padding '(18 20) :gap 16.0 :radius 18.0
     :bg (egaf-style-get st :bg-subtle)
     (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
       (egaf-hstack :gap 12.0 :align 'center :overflow 'hidden
         (egaf-box :width 42.0 :height 42.0 :radius 12.0 :flex-shrink 0.0
                   :align 'center :justify 'center
                   :bg (egaf-podcast-ui--sheet-bg st)
           (egaf-podcast-ui--podcast-mark st 22.0))
         (egaf-vstack :gap 2.0 :overflow 'hidden
           (egaf-text "收听统计" :size 16.0 :weight 'bold
                      :color (egaf-style-get st :text) :ellipsis t)
           (egaf-text (format "已订阅 %d 档播客" sub-cnt)
                      :size 12.0 :color (egaf-style-get st :text-muted)
                      :ellipsis t)))
       (egaf-ui-button "导入 / 导出"
                       :id 'pod-profile-opml-btn
                       :variant 'secondary :size 'xs :radius 999.0
                       :on-click (lambda (_e) (egaf-podcast-ui--open-add-feed app))))

     (egaf-hstack :width 'fill :justify 'between :align 'center :gap 14.0
       (egaf-vstack :gap 4.0
         (egaf-hstack :gap 6.0 :align 'end
           (egaf-text (format "%d" hrs) :size 32.0 :weight 'bold
                      :font (egaf-podcast-ui--num-font st)
                      :color (egaf-style-get st :text) :ellipsis nil)
           (egaf-text "小时" :size 13.5 :color (egaf-style-get st :text-muted)
                      :ellipsis nil)
           (egaf-text (format "%d" mins) :size 32.0 :weight 'bold
                      :font (egaf-podcast-ui--num-font st)
                      :color (egaf-style-get st :text) :ellipsis nil)
           (egaf-text "分钟" :size 13.5 :color (egaf-style-get st :text-muted)
                      :ellipsis nil))
         (egaf-text (format "近 7 天 %s   ·   近 30 天 %s"
                            (egaf-podcast-api-format-hours d7-sec)
                            (egaf-podcast-api-format-hours d30-sec))
                    :size 12.5 :color (egaf-style-get st :text-secondary) :wrap t)))

     (egaf-vstack :width 'fill :gap 10.0 :padding '(4 0 0 0)
       (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
         (egaf-text "常听播客排行" :size 12.5 :weight 'bold
                    :color (egaf-style-get st :text-muted))
         (egaf-ui-segmented
          '((total "累计") (thirty-days "近 30 天") (seven-days "近 7 天"))
          :id 'pod-mileage-tabs :bind :mileage-tab :item-width 68.0))
       (if (null shown-pods)
           (egaf-text "收听任意单集后，收听时长会自动按播客统计在这里"
                      :size 12.0 :color (egaf-style-get st :text-muted))
         (egaf-vstack :width 'fill :gap 8.0
           (cl-loop for pod in shown-pods
                    for idx from 0
                    for psec = (plist-get pod :played-seconds)
                    for ratio = (min 1.0 (max 0.0 (/ (float psec) max-psec)))
                    for bw = (+ 36.0 (* ratio (max 16.0 (- max-bar-w 36.0))))
                    collect
                    (let ((target-pod pod))
                      (egaf-hstack :key (format "sbar-%s-%s" mtab
                                                (plist-get pod :pid))
                                   :id (intern (format "pod-mileage-bar-%d" idx))
                                   :width 'fill :gap 10.0 :align 'center
                                   :cursor 'hand
                                   :on-click (lambda (_e)
                                               (egaf-podcast-ui--open-podcast
                                                app target-pod))
                        (egaf-hstack :width bw :height 36.0 :radius 8.0
                                     :align 'center :justify 'end
                                     :bg (egaf-podcast-ui--accent-wash st 0.18)
                          (egaf-podcast-ui--cover-box
                           st (plist-get pod :cover)
                           :size 36.0 :radius 8.0
                           :title (plist-get pod :title)
                           :color (plist-get pod :color)))
                        (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                          (egaf-text (plist-get pod :title) :size 12.5
                                     :weight 'medium
                                     :color (egaf-style-get st :text)
                                     :ellipsis t)
                          (egaf-text (egaf-podcast-api-format-hours psec)
                                     :size 11.0
                                     :font (egaf-podcast-ui--num-font st)
                                     :color (egaf-style-get st :text-muted)
                                     :ellipsis nil)))))
           (when (> (length real-ranked) 4)
             (egaf-hstack :width 'fill :justify 'start :padding '(2 0 0 0)
               (egaf-ui-button
                (if m-expanded
                    "收起常听列表"
                  (format "展开全部 %d 档常听播客" (length real-ranked)))
                :id 'pod-mileage-expand-btn
                :variant 'ghost :size 'xs :radius 999.0
                :on-click (lambda (_e)
                            (egaf-update app :mileage-expanded #'not)))))))))))

(defun egaf-podcast-ui--bookmarks-sheet (app st bookmarks cw)
  "Render cross-episode `书签笔记' hub with 1-click seek, Org copy & delete."
  (let ((cl (egaf-podcast-ui--client app))
        (compact-p (< cw 480.0)))
    (if (null bookmarks)
        (egaf-box :id 'pod-bookmarks-sheet :width 'fill :padding '(28 20)
                  :radius 16.0 :bg (egaf-style-get st :bg-subtle)
          (egaf-ui-empty-state
           "暂无时间点书签"
           :subtitle "收听时按 m 键或 C 键摘录，即可在此跨单集检索与跳播精彩节点"
           :icon 'star))
      (egaf-vstack :id 'pod-bookmarks-sheet :width 'fill
        (cl-loop for bm in bookmarks
                 for idx from 0
                 for eid = (plist-get bm :eid)
                 for sec = (or (plist-get bm :sec) 0)
                 for ep = (plist-get bm :episode)
                 for lbl = (string-trim (or (plist-get bm :label) ""))
                 for pod-title = (or (and ep (plist-get ep :podcast-title)) "")
                 for ep-title = (or (and ep (plist-get ep :title)) eid)
                 append
                 (delq nil
                       (list
                        (when (> idx 0)
                          (egaf-box :width 'fill :padding '(0 10 0 70)
                            (egaf-divider
                             :color (egaf-style-get st :border-subtle))))
                        (let ((target-eid eid)
                              (target-sec sec)
                              (target-ep ep)
                              (target-lbl lbl))
                          (egaf-hstack
                           :key (format "bmhub-%s-%d" eid sec)
                           :id (intern (format "pod-bm-row-%d" idx))
                           :width 'fill :padding '(12 10) :gap 12.0
                           :align 'center :radius 12.0 :cursor 'hand
                           :hover-style (list :bg (egaf-style-get
                                                   st :surface-hover))
                           :on-click (lambda (_e)
                                       (if (and target-ep
                                                (not (string-empty-p
                                                      (or (plist-get target-ep
                                                                     :audio-url)
                                                          ""))))
                                           (egaf-podcast-api-play-episode
                                            cl app target-ep nil target-sec)
                                         (egaf-podcast-api-play-by-id
                                          cl app target-eid target-sec)))
                           (egaf-podcast-ui--cover-box
                            st (and ep (plist-get ep :cover))
                            :size (if compact-p 44.0 50.0) :radius 8.0
                            :title (if (string-empty-p pod-title)
                                       ep-title pod-title)
                            :color (and ep (plist-get ep :podcast-color)))
                           (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
                             (egaf-hstack :gap 8.0 :align 'center :overflow 'hidden
                               (egaf-text (format "★ %s"
                                                  (egaf-podcast-api-format-sec sec))
                                          :size 12.0 :weight 'bold
                                          :font (egaf-podcast-ui--num-font st)
                                          :color (egaf-podcast-ui--accent st)
                                          :ellipsis nil)
                               (unless (string-empty-p pod-title)
                                 (egaf-text pod-title :size 12.0
                                            :color (egaf-style-get st :text-muted)
                                            :ellipsis t)))
                             (egaf-text ep-title :size 14.0 :weight 'bold
                                        :color (egaf-style-get st :text)
                                        :ellipsis t)
                             (unless (string-empty-p lbl)
                               (egaf-text lbl :size 12.5
                                          :color (egaf-style-get
                                                  st :text-secondary)
                                          :ellipsis t)))
                           (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
                             (unless compact-p
                               (egaf-ui-icon-button
                                'copy :id (intern (format "pod-bm-copy-%d" idx))
                                :size 28.0 :variant 'ghost :radius 999.0
                                :tooltip "复制该时间点 Org 链接"
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-podcast-copy-org-link
                                             target-sec target-lbl target-ep))))
                             (egaf-ui-icon-button
                              'trash :id (intern (format "pod-bm-del-%d" idx))
                              :size 28.0 :variant 'ghost :radius 999.0
                              :tooltip "删除该书签"
                              :on-click (lambda (ev)
                                          (egaf-stop-propagation ev)
                                          (egaf-podcast-api-delete-bookmark
                                           cl app target-eid target-sec)))
                             (egaf-podcast-ui--circle-play-btn
                              st nil
                              :id (intern (format "pod-bm-play-%d" idx))
                              :size 34.0
                              :on-click (lambda (ev)
                                          (egaf-stop-propagation ev)
                                          (if (and target-ep
                                                   (not (string-empty-p
                                                         (or (plist-get
                                                              target-ep
                                                              :audio-url)
                                                             ""))))
                                              (egaf-podcast-api-play-episode
                                               cl app target-ep nil target-sec)
                                            (egaf-podcast-api-play-by-id
                                             cl app target-eid
                                             target-sec))))))))))))))

(defun egaf-podcast-ui--render-profile (app st cw)
  "Render Tab 3 `我的': `收听统计' + History / Favorites / Bookmarks / Downloads."
  (let* ((cl (egaf-podcast-ui--client app))
         (ptab (egaf-get app :profile-tab 'history))
         (subs (egaf-get app :subscriptions))
         (dls (egaf-get app :downloads))
         (dl-prog (egaf-get app :download-progress))
         (limit (or (egaf-get app :history-limit) 16))
         (total-bytes (cl-reduce #'+ dls
                                 :key (lambda (e) (or (plist-get e :bytes) 0))
                                 :initial-value 0))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (rows (pcase ptab
                 ('favorites (egaf-get app :favorites))
                 ('downloads dls)
                 (_          (egaf-get app :history))))
         (total-rows (length rows))
         (more-fn (lambda (&rest _)
                    (egaf-podcast-ui--bump-limit app :history-limit total-rows))))
    (egaf-scroll :key 'pod-profile-scroll :scroll-id 'pod-profile-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
                 :on-reach-end (when (memq ptab '(history favorites)) more-fn)
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 20.0
        (egaf-podcast-ui--mileage-hero-card app st subs cw)
        (egaf-vstack :width 'fill :gap 12.0
          (egaf-hstack :width 'fill :justify 'between :align 'center
                       :gap 10.0 :wrap t
            (egaf-ui-segmented
             '((history "收听历史")
               (favorites "我的收藏")
               (bookmarks "书签笔记")
               (downloads "离线下载"))
             :id 'pod-profile-tabs :bind :profile-tab
             :item-width (if (< cw 500.0) 68.0 84.0)
             :on-change (lambda (_nxt) (egaf-set app :history-limit 16)))
            (egaf-hstack :gap 8.0 :align 'center :wrap t
              (when (eq ptab 'downloads)
                (egaf-hstack :gap 10.0 :align 'center
                  (when (> total-bytes 0)
                    (egaf-text (format "占用 %s"
                                       (egaf-podcast-api-format-bytes total-bytes))
                               :size 12.0 :font (egaf-podcast-ui--num-font st)
                               :color (egaf-style-get st :text-muted)
                               :ellipsis nil))
                  (egaf-ui-button "打开下载目录"
                                  :id 'pod-open-dl-dir-btn :variant 'ghost :size 'xs
                                  :icon 'folder :radius 999.0
                                  :on-click (lambda (_e)
                                              (let ((d (egaf-podcast-api-download-dir)))
                                                (make-directory d t)
                                                (dired-other-window d))))))
              (egaf-ui-button "偏好设置"
                              :id 'pod-profile-settings-btn
                              :variant 'ghost :size 'xs
                              :icon 'settings :radius 999.0
                              :tooltip "打开播客偏好设置 (,)"
                              :on-click (lambda (_e)
                                          (egaf-podcast-ui-toggle-settings app)))))

          (when (and (eq ptab 'downloads) dl-prog)
            (let* ((pct (min 100 (max 0 (or (plist-get dl-prog :percent) 0))))
                   (b (or (plist-get dl-prog :bytes) 0))
                   (tot (or (plist-get dl-prog :total) 0)))
              (egaf-vstack :id 'pod-dl-progress-card :width 'fill
                           :padding '(12 16) :gap 8.0 :radius 14.0
                           :bg (egaf-style-get st :bg-subtle)
                (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0
                  (egaf-text (format "正在缓存：%s"
                                     (or (plist-get dl-prog :title) "单集音频"))
                             :flex 1.0 :size 13.0 :weight 'medium
                             :color (egaf-style-get st :text) :ellipsis t)
                  (egaf-text (if (> tot 0)
                                 (format "%s / %s (%d%%)"
                                         (egaf-podcast-api-format-bytes b)
                                         (egaf-podcast-api-format-bytes tot)
                                         pct)
                               (egaf-podcast-api-format-bytes b))
                             :size 11.5 :font (egaf-podcast-ui--num-font st)
                             :color (egaf-podcast-ui--accent st) :ellipsis nil)
                  (egaf-ui-button "取消" :id 'pod-dl-cancel-btn
                                  :variant 'ghost :size 'xs :radius 999.0
                                  :on-click (lambda (_e)
                                              (egaf-podcast-api-cancel-download
                                               cl app))))
                (egaf-ui-progress (/ (float pct) 100.0) :height 4.0 :style st))))

          (pcase ptab
            ('bookmarks
             (egaf-podcast-ui--bookmarks-sheet
              app st (egaf-get app :all-bookmarks) cw))
            ('favorites
             (egaf-podcast-ui--episode-sheet
              app st rows :id 'pod-favorites-sheet :prefix "fav" :cw cw
              :dom-collection 'favorites :dom-editable t
              :max-items limit :on-show-more more-fn
              :on-dom-commit (lambda (diff rb)
                               (egaf-podcast-dom-commit-favorites cl app diff rb))
              :empty-title "暂无收藏单集"
              :empty-sub "在播放页点心形图标或按 f 即可将单集加入收藏"))
            ('downloads
             (egaf-podcast-ui--episode-sheet
              app st rows :id 'pod-downloads-sheet :prefix "dl" :cw cw
              :allow-delete-dl t
              :dom-collection 'downloads
              :empty-title "暂无离线下载单集"
              :empty-sub "右键单集或在播放页点下载即可离线收听"))
            (_
             (egaf-podcast-ui--episode-sheet
              app st rows :id 'pod-history-sheet :prefix "hist" :cw cw
              :dom-collection 'history
              :max-items limit :on-show-more more-fn
              :empty-title "暂无收听历史"
              :empty-sub "收听过的单集与秒级进度会自动记录在本机"))))))))

;;;; Podcast Detail Page & Search Results Page

(defun egaf-podcast-ui--render-podcast-detail (app st cw)
  "Render Podcast Detail page with in-podcast search, windowing, prefs & related."
  (let* ((cl (egaf-podcast-ui--client app))
         (det (egaf-get app :podcast-detail))
         (pod (plist-get det :podcast))
         (pid (and pod (plist-get pod :pid)))
         (eps (plist-get det :episodes))
         (related (plist-get det :related))
         (order (or (plist-get det :order) "desc"))
         (limit (or (egaf-get app :detail-limit) 16))
         (det-q (string-trim (or (egaf-get app :detail-query) "")))
         (only-unplayed (egaf-get app :detail-only-unplayed))
         (base-eps (if (not (string-empty-p det-q))
                       (egaf-get app :detail-search-episodes)
                     eps))
         (vis-eps (if only-unplayed
                      (cl-remove-if (lambda (e) (plist-get e :is-finished))
                                    base-eps)
                    base-eps))
         (total-vis (length vis-eps))
         (ppref (and pid (egaf-podcast-api-podcast-pref app pid)))
         (sub-p (and pod (plist-get pod :subscribed)))
         (furl (or (and pod (plist-get pod :feed-url)) ""))
         (pod-color (or (and pod (plist-get pod :color)) ""))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (more-fn (lambda (&rest _)
                    (egaf-podcast-ui--bump-limit app :detail-limit total-vis))))
    (egaf-scroll :key 'pod-detail-scroll :scroll-id 'pod-detail-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
                 :on-reach-end more-fn
      (egaf-vstack :width 'fill :padding (list 10 pad-x 24 pad-x) :gap 18.0
        (if (null pod)
            (egaf-ui-skeleton :height 136.0 :lines 4 :gap 12.0 :animate t)
          (egaf-vstack :width 'fill :gap 18.0
            (egaf-vstack :id 'pod-detail-hero :width 'fill :padding '(20 22)
                         :gap 14.0 :radius 18.0
                         :bg (egaf-style-get st :bg-subtle)
                         :border (egaf-style-get st :border-subtle)
                         :border-width 1.0
              (egaf-hstack :width 'fill :gap 16.0 :align 'center
                           :wrap (< cw 480.0)
                (egaf-podcast-ui--cover-box st (plist-get pod :cover)
                                            :size 86.0 :radius 14.0
                                            :title (plist-get pod :title)
                                            :color pod-color)
                (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
                  (egaf-text (or (plist-get pod :title) "")
                             :size 20.0 :weight 'bold
                             :color (egaf-style-get st :text) :wrap t)
                  (egaf-text (format "%s   ·   %d 集%s"
                                     (if (string-empty-p
                                          (or (plist-get pod :author) ""))
                                         "播客主播"
                                       (plist-get pod :author))
                                     (max (length eps)
                                          (or (plist-get pod :episode-count) 0))
                                     (if (string-empty-p furl)
                                         ""
                                       "   ·   RSS"))
                             :size 12.0
                             :color (egaf-style-get st :text-secondary)
                             :wrap t)
                  (egaf-hstack :gap 8.0 :align 'center :padding '(4 0 0 0)
                               :wrap t
                    (egaf-ui-button (if sub-p "已订阅" "订阅")
                                    :id 'pod-sub-btn
                                    :variant (if sub-p 'secondary 'cta)
                                    :size 'sm :radius 999.0
                                    :icon (if sub-p 'check 'plus)
                                    :on-click (lambda (_e)
                                                (egaf-podcast-api-toggle-subscribe
                                                 cl app pod)))
                    (when vis-eps
                      (egaf-ui-button "连播"
                                      :id 'pod-play-all-btn
                                      :variant 'secondary :size 'xs
                                      :icon 'play :radius 999.0
                                      :on-click (lambda (_e)
                                                  (egaf-podcast-api-play-episode
                                                   cl app (car vis-eps) vis-eps))))
                    (when sub-p
                      (let ((star-p (plist-get pod :starred)))
                        (egaf-ui-button (if star-p "已星标" "设为星标")
                                        :id 'pod-star-btn
                                        :variant (if star-p 'secondary 'ghost)
                                        :active star-p
                                        :size 'xs :radius 999.0
                                        :icon (if star-p 'star-filled 'star)
                                        :on-click (lambda (_e)
                                                    (egaf-podcast-api-toggle-star
                                                     cl app pod)))))
                    (egaf-ui-button (if ppref "节目偏好 · 已设" "节目偏好")
                                    :id 'pod-pref-btn
                                    :variant (if ppref 'secondary 'ghost)
                                    :active (not (null ppref))
                                    :size 'xs :icon 'sliders :radius 999.0
                                    :on-click (lambda (ev)
                                                (egaf-podcast-ui--podcast-pref-menu
                                                 app ev pid)))
                    (unless (string-empty-p furl)
                      (egaf-ui-button "复制 RSS"
                                      :id 'pod-copy-rss-btn
                                      :variant 'ghost :size 'xs :radius 999.0
                                      :icon 'copy
                                      :on-click (lambda (_e)
                                                  (kill-new furl)
                                                  (egaf-podcast-api-notify
                                                   app (format "已复制 RSS：%s" furl)
                                                   'info 2.0))))
                    (egaf-ui-icon-button
                     'refresh :id 'pod-refresh-feed-btn
                     :size 26.0 :variant 'ghost :radius 999.0
                     :tooltip "强制重新拉取该播客最新 RSS"
                     :on-click (lambda (_e)
                                 (egaf-podcast-api-open-podcast
                                  cl app pod order t))))))
              (unless (string-empty-p (or (plist-get pod :description) ""))
                (egaf-text (plist-get pod :description)
                           :width 'fill :size 12.5 :line-height 1.5
                           :color (egaf-style-get st :text-secondary)
                           :wrap t :max-lines 4)))

            (egaf-hstack :width 'fill :justify 'between :align 'center
                         :gap 8.0 :wrap t
              (egaf-ui-search-bar
               :id 'pod-detail-search-bar :input-id 'pod-detail-search-input
               :bind :detail-query :flex 1.0 :height 30.0 :radius 10.0
               :placeholder "在本节目全部单集中检索标题或简介…"
               :on-change (lambda (val)
                            (egaf-podcast-api-search-in-podcast cl app pod val))
               :on-submit (lambda (val)
                            (egaf-podcast-api-search-in-podcast cl app pod val)))
              (egaf-hstack :gap 6.0 :align 'center :wrap t
                (egaf-ui-button "只看未听"
                                :id 'pod-unplayed-btn
                                :variant (if only-unplayed 'secondary 'ghost)
                                :active only-unplayed :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-batch
                                              (egaf-update app :detail-only-unplayed
                                                           #'not)
                                              (egaf-set app :detail-limit 16))))
                (egaf-ui-button (if (equal order "asc") "最早发布 ↑" "最新发布 ↓")
                                :id 'pod-order-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-podcast-api-open-podcast
                                             cl app pod
                                             (if (equal order "asc") "desc" "asc"))))
                (when eps
                  (egaf-ui-button "全部已听"
                                  :id 'pod-detail-mark-read-btn
                                  :variant 'ghost :size 'xs :icon 'check
                                  :radius 999.0
                                  :on-click (lambda (_e)
                                              (egaf-podcast-api-mark-finished
                                               cl app eps t))))))

            (egaf-podcast-ui--episode-sheet
             app st vis-eps
             :id 'pod-detail-ep-sheet :prefix "podep" :hide-podcast t :cw cw
             :max-items limit :on-show-more more-fn
             :empty-title (cond
                           ((egaf-get app :detail-loading)
                            "正在同步 RSS 单集列表…")
                           ((not (string-empty-p det-q))
                            (format "本节目中未找到匹配「%s」的单集" det-q))
                           (only-unplayed "全部单集均已听完")
                           (t "暂无单集"))
             :empty-sub "可清除筛选条件或点击刷新重新拉取 RSS 源")

            (when related
              (egaf-vstack :width 'fill :gap 12.0 :padding '(6 0 0 0)
                (egaf-podcast-ui--section-title st "相关推荐")
                (egaf-grid :id 'pod-related-grid :width 'fill
                           :cols (egaf-podcast-ui--cols-for cw 3 250.0) :gap 14.0
                  (cl-loop for p in related
                           for idx from 0
                           collect (egaf-podcast-ui--podcast-card
                                    app st p (+ 300 idx))))))))))))

(defun egaf-podcast-ui--render-search (app st cw)
  "Render Search Page with live suggestions, presets, history & `单集 / 播客' tabs."
  (let* ((cl (egaf-podcast-ui--client app))
         (kw (string-trim (or (egaf-get app :search-query) "")))
         (tab (egaf-get app :search-tab 'episodes))
         (country (or (egaf-get app :directory-country) "CN"))
         (presets (egaf-get app :search-presets))
         (shist (egaf-get app :search-history))
         (suggests (egaf-get app :search-suggest-podcasts))
         (eps (egaf-get app :search-episodes))
         (pods (egaf-get app :search-podcasts))
         (loading (egaf-get app :search-loading))
         (pad-x (if (< cw 600.0) 14.0 26.0)))
    (egaf-scroll :key 'pod-search-scroll :scroll-id 'pod-search-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :width 'fill :padding (list 10 pad-x 22 pad-x) :gap 16.0
        (when (or presets shist)
          (egaf-vstack :width 'fill :gap 10.0
            (when shist
              (egaf-hstack :width 'fill :gap 6.0 :align 'center :wrap t
                (egaf-text "最近搜索" :size 12.0 :weight 'medium
                           :color (egaf-style-get st :text-muted))
                (cl-loop for h in shist
                         for idx from 0
                         collect
                         (let ((th h))
                           (egaf-ui-button
                            th :key (format "shist-%d" idx)
                            :id (intern (format "pod-shist-%d" idx))
                            :variant 'ghost :size 'xs :radius 999.0
                            :on-click (lambda (_e)
                                        (egaf-podcast-api-search cl app th)))))
                (egaf-ui-button "清空" :id 'pod-search-clear-hist-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :on-click (lambda (_e)
                                            (egaf-set app :search-history nil)
                                            (egaf-podcast-api-save-local-queue-async
                                             app)))))
            (when presets
              (egaf-hstack :width 'fill :gap 6.0 :align 'center :wrap t
                (egaf-text "热门话题" :size 12.0 :weight 'medium
                           :color (egaf-style-get st :text-muted))
                (cl-loop for pr in presets
                         for idx from 0
                         collect
                         (let ((tpr pr))
                           (egaf-ui-button
                            tpr :key (format "spreset-%d" idx)
                            :id (intern (format "pod-spreset-%d" idx))
                            :variant 'secondary :size 'xs :radius 999.0
                            :on-click (lambda (_e)
                                        (egaf-podcast-api-search
                                         cl app tpr)))))))))

        (when (and suggests (not loading))
          (egaf-vstack :width 'fill :gap 8.0
            (egaf-text "即时匹配播客" :size 12.5 :weight 'bold
                       :color (egaf-style-get st :text-muted))
            (egaf-grid :width 'fill :cols (egaf-podcast-ui--cols-for cw 3 240.0)
                       :gap 12.0
              (cl-loop for p in (cl-subseq suggests 0 (min 3 (length suggests)))
                       for idx from 0
                       collect (egaf-podcast-ui--podcast-card
                                app st p (+ 400 idx))))))

        (unless (string-empty-p kw)
          (egaf-vstack :width 'fill :gap 14.0
            (egaf-podcast-ui--section-title
             st (format "搜索：%s" kw)
             (egaf-hstack :gap 8.0 :align 'center
               (egaf-ui-button (if (equal country "US") "目录: Global" "目录: 中文")
                               :id 'pod-search-region-btn
                               :variant 'ghost :size 'xs :radius 999.0
                               :on-click (lambda (_e)
                                           (egaf-podcast-api-switch-country cl app)))
               (egaf-ui-segmented
                (list (list 'episodes (format "单集 (%d)" (length eps)))
                      (list 'podcasts (format "播客 (%d)" (length pods))))
                :id 'pod-search-tabs :bind :search-tab :item-width 104.0)))
            (cond
             (loading
              (egaf-ui-skeleton :height 72.0 :lines 5 :gap 12.0 :animate t))
             ((eq tab 'podcasts)
              (if (null pods)
                  (egaf-ui-empty-state "未找到匹配的播客节目" :icon 'search)
                (egaf-grid :width 'fill
                           :cols (egaf-podcast-ui--cols-for cw 3 250.0) :gap 14.0
                  (cl-loop for p in pods
                           for idx from 0
                           collect (egaf-podcast-ui--podcast-card
                                    app st p (+ 40 idx))))))
             (t
              (egaf-podcast-ui--episode-sheet
               app st eps :id 'pod-search-sheet :prefix "srch" :cw cw
               :max-items 25
               :empty-title "未找到匹配的单集"
               :empty-sub "也可直接粘贴任意 RSS 订阅链接或公开播客单集链接")))))))))

;;;; Floating Mini-Player Capsule (Circular Progress Ring) + Bottom 3-Tab Bar

(defun egaf-podcast-ui--ring-play-button (st playing-p frac on-click)
  "Render 36x36 circular Play/Pause button via `egaf-ui-progress-ring'."
  (egaf-ui-progress-ring
   (max 0.03 (min 1.0 (float (or frac 0.0))))
   :id 'pod-play-btn
   :size 36.0
   :thickness 2.5
   :icon (if playing-p 'pause 'play)
   :color (egaf-podcast-ui--accent st)
   :track-color (egaf-style-get st :track)
   :inner-color (egaf-style-get st :text)
   :hover-bg (egaf-style-get st :surface-hover)
   :tooltip "播放 / 暂停 (SPC)"
   :on-click on-click
   :style st))

(egaf-defcomponent egaf-podcast-ui--mini-player-time (&key ep pod-title narrow-time)
  "Component-isolated mini-player elapsed/total subtitle (`:dom-ignore t')."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec) 1.0))))
         (loading (when (null ep) (egaf-get app :loading))))
    (egaf-text (cond
                ((null ep)
                 (if loading
                     "正在同步播客订阅源…"
                   "点击任意单集即可起播"))
                (narrow-time
                 (format "%s/%s"
                         (egaf-podcast-api-format-sec pos)
                         (egaf-podcast-api-format-sec
                          (max 1.0 (or (plist-get ep :duration) dur)))))
                (t
                 (format "%s/%s  ·  %s"
                         (egaf-podcast-api-format-sec pos)
                         (egaf-podcast-api-format-sec
                          (max 1.0 (or (plist-get ep :duration) dur)))
                         pod-title)))
               :dom-ignore (not (null ep))
               :size 11.5 :font (egaf-podcast-ui--num-font st)
               :color (egaf-style-get st :text-muted) :ellipsis t)))

(egaf-defcomponent egaf-podcast-ui--mini-player-ring ()
  "Component-isolated circular progress ring Play/Pause button."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (cl (egaf-podcast-ui--client app))
         (playing (eq (egaf-get app :play-state) 'playing))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec) 1.0))))
         (frac (min 1.0 (max 0.0 (/ pos dur)))))
    (egaf-podcast-ui--ring-play-button
     st playing frac
     (lambda (_e) (egaf-podcast-api-toggle-play cl app)))))

(defun egaf-podcast-ui--mini-player-bar (app st vw)
  "Render floating Mini-Player Capsule with circular progress ring & audio btn."
  (let* ((cl (egaf-podcast-ui--client app))
         (ep (egaf-get app :current-episode))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (vol (float (or (egaf-get app :volume) 75.0)))
         (muted (or (egaf-get app :muted) (<= vol 0.0)))
         (dsp-on (or (egaf-get app :trim-silence) (egaf-get app :voice-boost)))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "播客"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (narrow-p (< vw 500.0)))
    (egaf-box :width 'fill :flex-shrink 0.0
              :padding (if narrow-p '(2 10 6 10) '(4 20 8 20))
              :bg (egaf-style-get st :bg)
      (egaf-hstack
       :id 'pod-player-bar :width 'fill :height 56.0
       :padding (if narrow-p '(0 10) '(0 14))
       :gap (if narrow-p 8.0 12.0) :radius 14.0
       :align 'center :justify 'between
       :bg (egaf-podcast-ui--sheet-bg st)
       :border (egaf-style-get st :border) :border-width 1.0
       :shadow '(:blur 18.0 :dy 3.0 :color "#0F172A14")
       (egaf-hstack
        :id 'pod-open-player-btn :flex 1.0 :gap 11.0 :align 'center
        :overflow 'hidden :cursor 'hand
        :tooltip "点击展开单集播放页 (e)"
        :on-click (lambda (_e)
                    (egaf-podcast-ui--open-episode-player app ep nil 'shownotes))
        (egaf-podcast-ui--cover-box st (and ep (plist-get ep :cover))
                                    :size 40.0 :radius 8.0
                                    :title pod-title :color pod-color)
        (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
          (egaf-text (or (and ep (plist-get ep :title)) "选择一集播客开始收听")
                     :size 13.5 :weight 'bold
                     :color (egaf-style-get st :text) :ellipsis t)
          (egaf-podcast-ui--mini-player-time
           :key 'pod-mini-time
           :ep ep :pod-title pod-title :narrow-time (< vw 660.0))))

       (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
         (unless (< vw 620.0)
           (egaf-ui-button "-15s" :id 'pod-seek-back-btn :variant 'ghost :size 'xs
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-seek-relative
                                        cl app -15.0))))
         (unless (< vw 620.0)
           (egaf-ui-button "+30s" :id 'pod-seek-fwd-btn :variant 'ghost :size 'xs
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-seek-relative
                                        cl app 30.0))))
         (unless (< vw 720.0)
           (egaf-ui-button (egaf-podcast-api-format-speed spd)
                           :id 'pod-speed-btn :variant 'ghost :size 'xs
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-cycle-speed cl app))))
         (unless (< vw 430.0)
           (egaf-ui-icon-button
            (if muted 'volume-mute 'volume)
            :id 'pod-vol-btn :size 32.0 :variant 'ghost :radius 999.0
            :color (cond (muted (egaf-podcast-ui--danger st))
                         (dsp-on (egaf-podcast-ui--accent st))
                         (t (egaf-style-get st :text-secondary)))
            :tooltip "音量、倍速与播客音频增强面板 (A)"
            :on-click (lambda (_e)
                        (egaf-update app :audio-popover-open #'not))))
         (unless (< vw 900.0)
           (egaf-ui-button "简介" :id 'pod-notes-btn :variant 'ghost :size 'xs
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-ui--open-episode-player
                                        app ep nil 'shownotes))))
         (egaf-podcast-ui--mini-player-ring :key 'pod-mini-ring)
         (egaf-box
          :id 'pod-queue-btn :width 36.0 :height 36.0 :radius 999.0
          :align 'center :justify 'center :cursor 'hand :focusable t
          :bg (egaf-style-get st :surface-2)
          :border (egaf-style-get st :border-subtle) :border-width 1.0
          :hover-style (list :bg (egaf-style-get st :surface-hover))
          :tooltip "打开待播列表 (u)"
          :on-click (lambda (_e) (egaf-update app :queue-open #'not))
          (egaf-icon 'list :size 15.0
                     :color (egaf-style-get st :text-secondary))))))))

(defun egaf-podcast-ui--bottom-tab-bar (app st)
  "Render docked bottom 3-tab bar (`发现' · `订阅' · `我的') with fixed weight."
  (let* ((nav (egaf-get app :nav 'discover))
         (active-tab (if (memq nav '(discover subscriptions profile))
                         nav
                       'discover))
         (subs (egaf-get app :subscriptions))
         (has-unread (cl-some (lambda (p) (plist-get p :has-unread)) subs))
         (acc (egaf-podcast-ui--accent st))
         (muted (egaf-style-get st :text-muted)))
    (egaf-set-bottom-inset app 116.0)
    (egaf-grid
     :id 'pod-bottom-nav :cols '((:fr 1) (:fr 1) (:fr 1))
     :width 'fill :height 52.0 :flex-shrink 0.0
     :bg (egaf-style-get st :surface-chrome)
     :border-top (list 1.0 (egaf-style-get st :border-chrome))
     (let ((act (eq active-tab 'discover)))
       (egaf-vstack :id 'pod-tab-discover :height 52.0 :gap 2.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e)
                                (egaf-podcast-ui--select-nav app 'discover))
         (egaf-podcast-ui--podcast-mark st 20.0 (if act acc muted))
         (egaf-text "发现" :size 11.0 :weight 'medium
                    :color (if act acc muted) :ellipsis nil)))
     (let ((act (eq active-tab 'subscriptions)))
       (egaf-vstack :id 'pod-tab-subscriptions :height 52.0 :gap 3.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e)
                                (egaf-podcast-ui--select-nav app 'subscriptions))
         (egaf-zstack :width 22.0 :height 18.0 :align 'center :justify 'center
           (egaf-icon 'layers :size 17.0 :color (if act acc muted))
           (when has-unread
             (egaf-box :position 'absolute :right -2.0 :top -1.0
                       :width 6.5 :height 6.5 :radius 999.0 :bg acc)))
         (egaf-text "订阅" :size 11.0 :weight 'medium
                    :color (if act acc muted) :ellipsis nil)))
     (let ((act (eq active-tab 'profile)))
       (egaf-vstack :id 'pod-tab-profile :height 52.0 :gap 3.0
                    :align 'center :justify 'center :cursor 'hand :focusable t
                    :on-click (lambda (_e)
                                (egaf-podcast-ui--select-nav app 'profile))
         (egaf-icon 'user :size 17.0 :color (if act acc muted))
         (egaf-text "我的" :size 11.0 :weight 'medium
                    :color (if act acc muted) :ellipsis nil))))))

;;;; Calm Host-Theme Episode Player Studio (Frameless Symmetric Soundwave)

(defun egaf-podcast-ui--waveform-scrubber (app st pos dur bins bookmarks
                                               &optional hov-sig compact)
  "Render 1-node frameless symmetric `egaf-vector' soundwave (`38px') + times."
  (let* ((cl (egaf-podcast-ui--client app))
         (safe-dur (max 1.0 (float (or dur 1.0))))
         (frac (min 1.0 (max 0.0 (/ (float (or pos 0.0)) safe-dur))))
         (hov-frac (and hov-sig (egaf-sig-get hov-sig)))
         (eff-bins (if (and (listp bins) (>= (length bins) 8))
                       bins
                     '(8 13 10 17 22 14 19 25 16 11
                       18 24 15 20 27 19 14 21 16 12
                       22 28 18 15 24 20 13 19 23 17
                       12 20 25 16 14 21 18 13 16 10)))
         (n-bins (length eff-bins))
         (max-v (float (max 1 (apply #'max eff-bins))))
         (acc (egaf-podcast-ui--accent st))
         (preview-col (egaf-color-alpha acc 0.48))
         (track-col (or (egaf-style-get st :track)
                        (egaf-color-alpha (egaf-style-get st :text-muted) 0.26)))
         (wf-h (if compact 32.0 38.0))
         (seek-ev
          (lambda (ev commit-p)
            (let* ((f (max 0.0 (min 1.0
                                    (float (or (plist-get ev :fraction-x) 0.5)))))
                   (target (* f safe-dur)))
              (if commit-p
                  (egaf-podcast-api-seek cl app target)
                (egaf-set app :pos-sec target))))))
    (egaf-vstack :width 'fill :gap 4.0
      (egaf-vector
       :id 'pod-waveform-box
       :width 'fill :height wf-h :cursor 'hand :focusable t
       :on-pointer-move
       (when hov-sig
         (lambda (ev)
           (when-let* ((fx (plist-get ev :fraction-x)))
             (egaf-sig-set hov-sig (max 0.0 (min 1.0 (float fx)))))))
       :on-pointer-leave
       (when hov-sig
         (lambda (_ev) (egaf-sig-set hov-sig nil)))
       :on-click (lambda (ev) (funcall seek-ev ev t))
       :on-drag (lambda (ev)
                  (funcall seek-ev ev (eq (plist-get ev :phase) 'end)))
       :render
       (lambda (w h)
         (let* ((vw (max 80.0 (float w)))
                (vh (max 24.0 (float h)))
                (cy (* 0.5 vh))
                (bar-count (max 28 (min 64 (round (/ vw 6.4)))))
                (step (/ vw (float bar-count)))
                (bar-w (max 2.0 (min 3.2 (* 0.46 step))))
                (max-bh (- vh 6.0))
                (lo-f (if (numberp hov-frac) (min frac hov-frac) frac))
                (hi-f (if (numberp hov-frac) (max frac hov-frac) frac))
                (cmds nil))
           (dotimes (i bar-count)
             (let* ((bf (/ (+ (float i) 0.5) (float bar-count)))
                    (src-idx (min (1- n-bins)
                                  (floor (* bf (float n-bins)))))
                    (v (float (max 0 (or (nth src-idx eff-bins) 8))))
                    (norm (sqrt (/ v max-v)))
                    (bh (max 5.0 (+ 4.0 (* (- max-bh 4.0) norm))))
                    (bx (+ (* (float i) step) (* 0.5 (- step bar-w))))
                    (by (- cy (* 0.5 bh)))
                    (col (cond
                          ((<= bf frac) acc)
                          ((and (numberp hov-frac) (>= bf lo-f) (<= bf hi-f))
                           preview-col)
                          (t track-col))))
               (push (list :rect :x bx :y by :w bar-w :h bh
                           :radius 99.0 :fill col)
                     cmds)))
           (when (numberp hov-frac)
             (let ((hx (max 1.0 (min (- vw 1.0) (* hov-frac vw)))))
               (push (list :rect :x (- hx 0.6) :y 2.0 :w 1.2 :h (- vh 4.0)
                           :radius 99.0 :fill preview-col)
                     cmds)))
           (let ((px (max 1.0 (min (- vw 2.0) (* frac vw)))))
             (push (list :rect :x (- px 1.0) :y 1.0 :w 2.0 :h (- vh 2.0)
                         :radius 99.0 :fill acc)
                   cmds))
           (nreverse cmds))))

      (egaf-hstack :width 'fill :justify 'between :align 'center :dom-ignore t
        (egaf-hstack :gap 8.0 :align 'center
          (egaf-text (egaf-podcast-api-format-sec pos)
                     :size 12.0 :weight 'medium
                     :font (egaf-podcast-ui--num-font st)
                     :color (egaf-style-get st :text-secondary) :ellipsis nil)
          (when (numberp hov-frac)
            (egaf-text (format "→ %s"
                               (egaf-podcast-api-format-sec
                                (* hov-frac safe-dur)))
                       :size 11.5 :font (egaf-podcast-ui--num-font st)
                       :color acc :ellipsis nil)))
        (egaf-text (egaf-podcast-api-format-remaining pos safe-dur)
                   :size 12.0 :font (egaf-podcast-ui--num-font st)
                   :color (egaf-style-get st :text-muted) :ellipsis nil))

      (when (and bookmarks (not compact))
        (egaf-hstack :width 'fill :gap 6.0 :wrap t :align 'center
                     :padding '(2 0 0 0)
          (cl-loop for bm in (cl-subseq bookmarks 0 (min 4 (length bookmarks)))
                   for idx from 0
                   for sec = (plist-get bm :sec)
                   collect
                   (let ((target-sec sec))
                     (egaf-box
                      :key (format "bmdot-%d" idx)
                      :id (intern (format "pod-bookmark-dot-%d" idx))
                      :padding '(2 8) :radius 999.0 :cursor 'hand
                      :bg (egaf-podcast-ui--accent-wash st 0.12)
                      :hover-style (list :bg (egaf-podcast-ui--accent-wash
                                              st 0.20))
                      :on-click (lambda (_e)
                                  (egaf-podcast-api-seek cl app target-sec))
                      (egaf-text (concat "★ " (egaf-podcast-api-format-sec sec))
                                 :size 11.0 :weight 'medium
                                 :font (egaf-podcast-ui--num-font st)
                                 :color acc :ellipsis nil)))))))))

(egaf-defcomponent egaf-podcast-ui--live-waveform (&key ep bins bookmarks compact)
  "Component-isolated frameless soundwave with local hover signal `:wf-hov'."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (hov-sig (egaf-use-signal :wf-hov nil))
         (pos (float (or (egaf-get app :pos-sec) 0.0)))
         (dur (float (max 1.0 (or (egaf-get app :dur-sec)
                                  (and ep (plist-get ep :duration)) 1.0)))))
    (egaf-podcast-ui--waveform-scrubber
     app st pos dur bins bookmarks hov-sig compact)))

(defun egaf-podcast-ui--player-sleep-menu (app cl ev)
  "Open sleep timer popup menu on Episode Player."
  (egaf-ui-popup-menu
   app ev
   (list
    (list "本集播完自动暂停"
          (lambda () (egaf-podcast-api-set-sleep cl app 'after-episode))
          :icon 'clock)
    (list "15 分钟后暂停"
          (lambda () (egaf-podcast-api-set-sleep cl app 15)))
    (list "30 分钟后暂停"
          (lambda () (egaf-podcast-api-set-sleep cl app 30)))
    (list "60 分钟后暂停"
          (lambda () (egaf-podcast-api-set-sleep cl app 60)))
    'separator
    (list "关闭睡眠定时"
          (lambda () (egaf-podcast-api-set-sleep cl app nil))
          :icon 'close))))

(defun egaf-podcast-ui--player-top-actions (app st cl ep muted dsp-on fav-p sleep
                                                status-txt)
  "Render calm top utility bar inside Episode Player studio console."
  (let ((acc (egaf-podcast-ui--accent st)))
    (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0
      (egaf-hstack :gap 8.0 :align 'center :overflow 'hidden
        (egaf-ui-button "收起"
                        :id 'pod-player-close-btn
                        :variant 'ghost :size 'xs
                        :icon 'chevron-down :radius 10.0
                        :tooltip "收起单集播放页 (ESC / e)"
                        :on-click (lambda (_e) (egaf-set app :player-open nil)))
        (when (and status-txt (not (string-empty-p status-txt)))
          (egaf-text status-txt :size 11.5
                     :color (if muted
                                (egaf-podcast-ui--danger st)
                              (egaf-style-get st :text-muted))
                     :ellipsis t)))
      (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
        (egaf-ui-icon-button
         (if muted 'volume-mute 'volume)
         :id 'pod-player-audio-btn :size 30.0 :variant 'ghost :radius 999.0
         :color (cond (muted (egaf-podcast-ui--danger st))
                      (dsp-on acc)
                      (t (egaf-style-get st :text-secondary)))
         :tooltip "音量、倍速与音频增强面板 (A)"
         :on-click (lambda (_e)
                     (egaf-update app :audio-popover-open #'not)))
        (egaf-ui-icon-button
         (if fav-p 'heart-filled 'heart)
         :id 'pod-fav-btn :size 30.0 :variant 'ghost :radius 999.0
         :color (if fav-p acc (egaf-style-get st :text-secondary))
         :tooltip "收藏单集 (f)"
         :on-click (lambda (_e)
                     (when ep
                       (egaf-podcast-api-toggle-favorite cl app ep))))
        (egaf-ui-icon-button
         'download :id 'pod-dl-btn :size 30.0 :variant 'ghost :radius 999.0
         :color (egaf-style-get st :text-secondary)
         :tooltip "离线缓存到本地"
         :on-click (lambda (_e)
                     (when ep
                       (egaf-podcast-api-download-episode cl app ep))))
        (egaf-ui-icon-button
         'clock :id 'pod-sleep-btn :size 30.0 :variant 'ghost :radius 999.0
         :color (if sleep acc (egaf-style-get st :text-secondary))
         :tooltip "睡眠定时关闭 (z)"
         :on-click (lambda (ev)
                     (egaf-podcast-ui--player-sleep-menu app cl ev)))))))

(defun egaf-podcast-ui--player-console-pane (app st ep vw wide-split-p)
  "Render calm host-theme Episode Player studio console (wide column or header)."
  (let* ((cl (egaf-podcast-ui--client app))
         (playing (eq (egaf-get app :play-state) 'playing))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (vol (float (or (egaf-get app :volume) 75.0)))
         (muted (or (egaf-get app :muted) (<= vol 0.0)))
         (sleep (egaf-get app :sleep-mode))
         (trim-s (egaf-get app :trim-silence))
         (vboost (egaf-get app :voice-boost))
         (dsp-on (or trim-s vboost))
         (bins (egaf-get app :waveform-bins))
         (bookmarks (egaf-get app :bookmarks))
         (q-len (length (egaf-get app :queue)))
         (fav-p (and ep (plist-get ep :favorited)))
         (pid (and ep (plist-get ep :pid)))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "播客"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (pub-date (egaf-podcast-ui--short-date (and ep (plist-get ep :pub-date))))
         (acc (egaf-podcast-ui--accent st))
         (status-txt
          (string-join
           (delq nil
                 (list (and muted "已静音")
                       (when sleep
                         (if (eq sleep 'after-episode)
                             "本集播完暂停"
                           (format "%d 分钟后暂停" sleep)))
                       (and trim-s "静音跳过")
                       (and vboost "人声增强")))
           " · "))
         (open-pod-fn
          (lambda (_e)
            (when (and (stringp pid) (not (string-empty-p pid)))
              (egaf-podcast-ui--open-podcast
               app (list :pid pid
                         :feed-url (plist-get ep :feed-url)
                         :title pod-title
                         :cover (plist-get ep :cover)
                         :color pod-color)))))
         (col-w (if (>= vw 1080.0) 384.0 348.0)))
    (if wide-split-p
        ;; Wide Desktop Studio Left Column (`vw >= 840.0')
        (egaf-vstack
         :id 'pod-player-console
         :width col-w :height 'fill :flex-shrink 0.0
         :padding '(16 24 20 24) :gap 16.0 :justify 'between
         :bg (egaf-style-get st :bg-subtle)
         :border-right (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-podcast-ui--player-top-actions
          app st cl ep muted dsp-on fav-p sleep status-txt)

         (egaf-vstack :width 'fill :gap 12.0 :align 'center
           (egaf-podcast-ui--cover-box
            st (and ep (plist-get ep :cover))
            :size (if (>= vw 1080.0) 156.0 140.0) :radius 14.0
            :title pod-title :color pod-color
            :shadow '(:blur 22.0 :dy 6.0 :color "#0F172A1E"))
           (egaf-vstack :width 'fill :gap 5.0 :align 'center
             (egaf-text (or (and ep (plist-get ep :title)) "未选择单集")
                        :width 'fill :size 16.0 :weight 'bold :line-height 1.38
                        :align 'center :color (egaf-style-get st :text)
                        :wrap t :max-lines 2)
             (egaf-hstack :gap 6.0 :align 'center :justify 'center
               (egaf-box :id 'pod-player-pod-btn :cursor 'hand
                         :on-click open-pod-fn
                 (egaf-text pod-title :size 13.0 :weight 'medium
                            :color acc :ellipsis t))
               (unless (string-empty-p pub-date)
                 (egaf-text (concat "· " pub-date) :size 12.0
                            :color (egaf-style-get st :text-muted)
                            :ellipsis nil)))))

         (egaf-podcast-ui--live-waveform
          :key 'pod-live-waveform
          :ep ep :bins bins :bookmarks bookmarks)

         (egaf-vstack :width 'fill :gap 14.0
           (egaf-hstack :width 'fill :justify 'center :align 'center :gap 14.0
             (egaf-ui-icon-button
              'skip-prev :id 'pod-player-prev-ep-btn
              :size 34.0 :variant 'ghost :radius 999.0
              :tooltip "上一集 (p)"
              :on-click (lambda (_e) (egaf-podcast-api-step cl app -1)))
             (egaf-ui-button "-15s" :id 'pod-player-back-btn
                             :variant 'ghost :size 'sm :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-seek-relative
                                          cl app -15.0)))
             (egaf-podcast-ui--circle-play-btn
              st playing
              :id 'pod-player-play-btn :size 50.0 :solid t
              :on-click (lambda (_e) (egaf-podcast-api-toggle-play cl app)))
             (egaf-ui-button "+30s" :id 'pod-player-fwd-btn
                             :variant 'ghost :size 'sm :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-seek-relative
                                          cl app 30.0)))
             (egaf-ui-icon-button
              'skip-next :id 'pod-player-next-ep-btn
              :size 34.0 :variant 'ghost :radius 999.0
              :tooltip "下一集 (n)"
              :on-click (lambda (_e) (egaf-podcast-api-step cl app 1))))

           (egaf-hstack :width 'fill :justify 'between :align 'center
             (egaf-ui-button (egaf-podcast-api-format-speed spd)
                             :id 'pod-player-speed-btn
                             :variant 'secondary :size 'xs :radius 999.0
                             :tooltip "循环切换倍速 (v)"
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-cycle-speed cl app)))
             (egaf-ui-button "书签"
                             :id 'pod-bookmark-btn
                             :variant 'ghost :size 'xs :icon 'star :radius 999.0
                             :tooltip "将当前秒记为时间点书签 (m)"
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-add-bookmark cl app)))
             (egaf-ui-button (format "待播 (%d)" q-len)
                             :id 'pod-player-queue-btn
                             :variant 'ghost :size 'xs :icon 'list :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-update app :queue-open #'not))))))

      ;; Split-Pane Compact Full-Bleed Studio Header (`vw < 840.0')
      (let* ((very-narrow (< vw 470.0))
             (ultra-narrow (< vw 360.0))
             (pad-x (cond (ultra-narrow 10.0)
                          ((< vw 480.0) 14.0)
                          (t 20.0))))
        (egaf-vstack
         :id 'pod-player-console
         :width 'fill :flex-shrink 0.0
         :padding (list 10 pad-x 12 pad-x) :gap 10.0
         :bg (egaf-style-get st :bg-subtle)
         :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-podcast-ui--player-top-actions
          app st cl ep muted dsp-on fav-p sleep status-txt)

         ;; Horizontal Left-Aligned Media Identity Row (compact & balanced)
         (egaf-hstack :width 'fill :gap (if ultra-narrow 10.0 14.0) :align 'center
           (egaf-podcast-ui--cover-box
            st (and ep (plist-get ep :cover))
            :size (cond (ultra-narrow 48.0) (very-narrow 54.0) (t 66.0))
            :radius 11.0
            :title pod-title :color pod-color
            :shadow '(:blur 14.0 :dy 3.0 :color "#0F172A18"))
           (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
             (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
               (egaf-box :id 'pod-player-pod-btn :cursor 'hand
                         :on-click open-pod-fn
                 (egaf-text pod-title :size 12.5 :weight 'medium
                            :color acc :ellipsis t))
               (unless (string-empty-p pub-date)
                 (egaf-text (concat "· " pub-date) :size 11.5
                            :color (egaf-style-get st :text-muted)
                            :flex-shrink 0.0 :ellipsis nil)))
             (egaf-text (or (and ep (plist-get ep :title)) "未选择单集")
                        :width 'fill :size (if very-narrow 14.5 16.0)
                        :weight 'bold :line-height 1.34
                        :color (egaf-style-get st :text)
                        :wrap t :max-lines 2)))

         (egaf-podcast-ui--live-waveform
          :key 'pod-live-waveform
          :ep ep :bins bins :bookmarks bookmarks)

         ;; Single-Row Balanced Transport + Speed / Bookmark / Queue
         (egaf-hstack :width 'fill :justify 'between :align 'center
                      :gap (if ultra-narrow 2.0 6.0)
           (egaf-ui-button (egaf-podcast-api-format-speed spd)
                           :id 'pod-player-speed-btn
                           :variant 'secondary :size 'xs :radius 999.0
                           :tooltip "循环切换倍速 (v)"
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-cycle-speed cl app)))

           (egaf-hstack :gap (cond (ultra-narrow 1.0)
                                   (very-narrow 4.0)
                                   (t 10.0))
                        :align 'center
             (egaf-ui-icon-button
              'skip-prev :id 'pod-player-prev-ep-btn
              :size (if ultra-narrow 26.0 30.0) :variant 'ghost :radius 999.0
              :tooltip "上一集 (p)"
              :on-click (lambda (_e) (egaf-podcast-api-step cl app -1)))
             (egaf-ui-button "-15" :id 'pod-player-back-btn
                             :variant 'ghost :size 'xs :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-seek-relative
                                          cl app -15.0)))
             (egaf-podcast-ui--circle-play-btn
              st playing
              :id 'pod-player-play-btn :size (if ultra-narrow 38.0 42.0) :solid t
              :on-click (lambda (_e) (egaf-podcast-api-toggle-play cl app)))
             (egaf-ui-button "+30" :id 'pod-player-fwd-btn
                             :variant 'ghost :size 'xs :radius 999.0
                             :on-click (lambda (_e)
                                         (egaf-podcast-api-seek-relative
                                          cl app 30.0)))
             (egaf-ui-icon-button
              'skip-next :id 'pod-player-next-ep-btn
              :size (if ultra-narrow 26.0 30.0) :variant 'ghost :radius 999.0
              :tooltip "下一集 (n)"
              :on-click (lambda (_e) (egaf-podcast-api-step cl app 1))))

           (egaf-hstack :gap (if ultra-narrow 2.0 4.0)
                        :align 'center :flex-shrink 0.0
             (egaf-ui-icon-button
              'star :id 'pod-bookmark-btn
              :size (if ultra-narrow 26.0 30.0) :variant 'ghost :radius 999.0
              :tooltip "将当前秒记为时间点书签 (m)"
              :on-click (lambda (_e) (egaf-podcast-api-add-bookmark cl app)))
             (if very-narrow
                 (egaf-ui-icon-button
                  'list :id 'pod-player-queue-btn
                  :size (if ultra-narrow 26.0 30.0) :variant 'ghost :radius 999.0
                  :tooltip (format "待播列表 (%d)" q-len)
                  :on-click (lambda (_e) (egaf-update app :queue-open #'not)))
               (egaf-ui-button (format "待播 (%d)" q-len)
                               :id 'pod-player-queue-btn
                               :variant 'ghost :size 'xs :icon 'list
                               :radius 999.0
                               :on-click (lambda (_e)
                                           (egaf-update app :queue-open
                                                        #'not)))))))))))

(defun egaf-podcast-ui--player-shownotes-body (app st ep active-ch)
  "Render Shownotes with clickable `[MM:SS]' & URLs and zero-jitter chapters."
  (let* ((cl (egaf-podcast-ui--client app))
         (dur (and ep (plist-get ep :duration)))
         (clean (egaf-podcast-api-clean-shownotes
                 (and ep (plist-get ep :shownotes))))
         (chapters (or (egaf-get app :current-chapters)
                       (egaf-podcast-api-extract-timestamps clean dur))))
    (egaf-vstack :width 'fill :max-width 780.0 :gap 16.0
      (when chapters
        (egaf-vstack :width 'fill :padding '(12 14) :gap 6.0 :radius 14.0
                     :bg (egaf-style-get st :bg-subtle)
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text (format "章节导览 (%d)" (length chapters))
                       :size 12.0 :weight 'bold
                       :color (egaf-style-get st :text-muted))
            (egaf-hstack :gap 4.0 :align 'center
              (egaf-ui-button "上一章" :id 'pod-sn-prev-ch-btn
                              :variant 'ghost :size 'xs :radius 999.0
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-step-chapter
                                           cl app -1)))
              (egaf-ui-button "下一章" :id 'pod-sn-next-ch-btn
                              :variant 'ghost :size 'xs :radius 999.0
                              :on-click (lambda (_e)
                                          (egaf-podcast-api-step-chapter
                                           cl app 1)))))
          (cl-loop for ch in chapters
                   for idx from 0
                   for is-act = (= idx active-ch)
                   collect
                   (let ((target-sec (plist-get ch :sec)))
                     (egaf-hstack
                      :key (format "pch-%d" idx)
                      :id (intern (format "pod-chapter-%d" idx))
                      :width 'fill :padding '(6 8) :gap 10.0 :radius 8.0
                      :align 'center :cursor 'hand
                      :bg (when is-act (egaf-podcast-ui--accent-wash st 0.14))
                      :hover-style (unless is-act
                                     (list :bg (egaf-style-get
                                                st :surface-hover)))
                      :on-click (lambda (_e)
                                  (egaf-podcast-api-seek cl app target-sec))
                      (egaf-text (plist-get ch :time)
                                 :size 12.5 :weight 'bold
                                 :font (egaf-podcast-ui--num-font st)
                                 :color (egaf-podcast-ui--accent st)
                                 :ellipsis nil)
                      (egaf-text (plist-get ch :label)
                                 :flex 1.0 :size 13.0 :weight 'normal
                                 :color (if is-act
                                            (egaf-podcast-ui--accent st)
                                          (egaf-style-get st :text))
                                 :ellipsis t))))))
      (egaf-podcast-ui--rich-prose
       app st (if (string-empty-p clean) "本集暂无节目简介。" clean)
       :key 'pod-sn-prose :size 14.0 :line-height 1.72 :max-dur dur))))

(defun egaf-podcast-ui--player-transcript-body (app st ep active-idx)
  "Render windowed, zero-reflow searchable transcript (`逐字稿') with auto-follow."
  (let* ((cl (egaf-podcast-ui--client app))
         (tlines (egaf-get app :transcript-lines))
         (tstatus (egaf-get app :transcript-status))
         (tx-q (string-trim (or (egaf-get app :tx-query) "")))
         (auto-follow (egaf-get app :tx-auto-follow t))
         (hide-music (egaf-get app :tx-hide-music))
         (win-start-override (egaf-get app :tx-window-start))
         (indexed
          (cl-loop for seg in tlines
                   for i from 0
                   for txt = (cdr seg)
                   unless (and hide-music
                               (string-match-p
                                "\\`\\[\\(?:Music\\|音乐\\)\\]\\|\\`【音乐】\\'"
                                (string-trim txt)))
                   collect (list i (car seg) txt)))
         (filtered
          (if (string-empty-p tx-q)
              indexed
            (let ((lq (downcase tx-q)))
              (cl-remove-if-not
               (lambda (row) (string-search lq (downcase (nth 2 row))))
               indexed))))
         (total (length filtered))
         (win-size 60)
         (pos-in-filtered
          (or (cl-position active-idx filtered :key #'car :test #'eql) 0))
         (eff-start
          (cond
           ((not (string-empty-p tx-q)) 0)
           ((<= total win-size) 0)
           ((and (integerp win-start-override) (not auto-follow))
            (max 0 (min (- total win-size) win-start-override)))
           (t
            (max 0 (min (- total win-size) (- pos-in-filtered 14))))))
         (eff-end (if (not (string-empty-p tx-q))
                      (min total 120)
                    (min total (+ eff-start win-size))))
         (slice (if (> total 0) (cl-subseq filtered eff-start eff-end) nil)))
    (cond
     ((eq tstatus 'loading)
      (egaf-ui-skeleton :height 42.0 :lines 5 :gap 10.0 :animate t))
     ((eq tstatus 'transcribing)
      (egaf-ui-empty-state "正在后台语音转写…"
                           :subtitle "完成后自动缓存并加载可点击逐字稿"
                           :icon 'sparkles))
     ((null tlines)
      (egaf-ui-empty-state
       "该单集暂无逐字稿"
       :subtitle "支持自动读取 Podcasting 2.0 原生字幕，或接入 Whisper 生成逐字稿"
       :icon 'captions
       :action (egaf-ui-button "启动语音转写"
                               :id 'pod-transcribe-btn :variant 'cta :size 'sm
                               :radius 999.0 :icon 'sparkles
                               :on-click (lambda (_e)
                                           (egaf-podcast-api-transcribe-episode
                                            cl app ep)))))
     (t
      (egaf-vstack :width 'fill :max-width 780.0 :gap 10.0
        (egaf-hstack :id 'pod-tx-toolbar :width 'fill :gap 8.0
                     :align 'center :wrap t
          (egaf-ui-search-bar
           :id 'pod-tx-search-bar :input-id 'pod-tx-search-input
           :bind :tx-query :flex 1.0 :height 28.0 :radius 8.0
           :placeholder (format "在 %d 段逐字稿中检索关键词…" (length tlines)))
          (egaf-ui-button "跟随" :id 'pod-tx-follow-btn
                          :variant (if auto-follow 'secondary 'ghost)
                          :active auto-follow :size 'xs :radius 999.0
                          :tooltip "随播放进度自动定位当前段落"
                          :on-click
                          (lambda (_e)
                            (let ((next (not (egaf-untracked
                                              (egaf-get app :tx-auto-follow t)))))
                              (egaf-batch
                                (egaf-set app :tx-auto-follow next)
                                (when next
                                  (egaf-set app :tx-window-start nil))))))
          (egaf-ui-button "滤音乐" :id 'pod-tx-music-btn
                          :variant (if hide-music 'secondary 'ghost)
                          :active hide-music :size 'xs :radius 999.0
                          :tooltip "隐藏 [Music] 过场片段"
                          :on-click (lambda (_e)
                                      (egaf-update app :tx-hide-music #'not)))
          (egaf-text (if (string-empty-p tx-q)
                         (format "%d-%d / %d 段"
                                 (if (> total 0) (1+ eff-start) 0) eff-end total)
                       (format "命中 %d 段" total))
                     :size 11.5 :font (egaf-podcast-ui--num-font st)
                     :color (egaf-style-get st :text-muted) :ellipsis nil))

        (when (and (string-empty-p tx-q) (> eff-start 0))
          (egaf-hstack :width 'fill :justify 'center :gap 8.0
            (egaf-ui-button (format "↑ 查看更早段落（前 %d 段）"
                                    (min win-size eff-start))
                            :id 'pod-tx-prev-win-btn :variant 'secondary
                            :size 'xs :radius 999.0
                            :on-click
                            (lambda (_e)
                              (egaf-batch
                                (egaf-set app :tx-auto-follow nil)
                                (egaf-set app :tx-window-start
                                          (max 0 (- eff-start 45))))))
            (unless auto-follow
              (egaf-ui-button "回到当前句" :id 'pod-tx-jump-cur-btn
                              :variant 'ghost :size 'xs :radius 999.0
                              :on-click
                              (lambda (_e)
                                (egaf-batch
                                  (egaf-set app :tx-auto-follow t)
                                  (egaf-set app :tx-window-start nil)))))))

        (if (null slice)
            (egaf-ui-empty-state (format "逐字稿中未找到「%s」" tx-q) :icon 'search)
          (egaf-vstack :width 'fill :gap 8.0
            (cl-loop for row in slice
                     for idx = (nth 0 row)
                     for sec = (nth 1 row)
                     for txt = (nth 2 row)
                     for is-act = (= idx active-idx)
                     collect
                     (let ((target-sec sec)
                           (target-txt txt))
                       (egaf-vstack
                        :key (format "ptx-%d" idx)
                        :id (intern (format "pod-tx-seg-%d" idx))
                        :width 'fill :padding '(10 12) :gap 4.0 :radius 12.0
                        :cursor 'hand
                        :bg (if is-act
                                (egaf-podcast-ui--accent-wash st 0.14)
                              (egaf-style-get st :bg-subtle))
                        :on-click (lambda (_e)
                                    (egaf-podcast-api-seek cl app target-sec))
                        (egaf-hstack :width 'fill :justify 'between
                                     :align 'center
                          (egaf-text (egaf-podcast-api-format-sec sec)
                                     :size 11.5 :weight 'bold
                                     :font (egaf-podcast-ui--num-font st)
                                     :color (egaf-podcast-ui--accent st)
                                     :ellipsis nil)
                          (egaf-ui-button
                           "摘录" :id (intern (format "pod-tx-clip-%d" idx))
                           :variant 'ghost :size 'xs :radius 999.0
                           :tooltip "将本段文字与 Org 时间戳链接复制到剪贴板"
                           :on-click (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (egaf-podcast-copy-org-link
                                        target-sec target-txt))))
                        (egaf-text txt :width 'fill :size 13.5 :line-height 1.58
                                   :weight 'normal
                                   :color (egaf-style-get st :text)
                                   :wrap t))))))

        (when (and (string-empty-p tx-q) (< eff-end total))
          (egaf-hstack :width 'fill :justify 'center
            (egaf-ui-button (format "↓ 查看后续段落（余 %d 段）"
                                    (- total eff-end))
                            :id 'pod-tx-next-win-btn :variant 'secondary
                            :size 'xs :radius 999.0
                            :on-click
                            (lambda (_e)
                              (egaf-batch
                                (egaf-set app :tx-auto-follow nil)
                                (egaf-set app :tx-window-start
                                          (+ eff-start 45))))))))))))

(egaf-defcomponent egaf-podcast-ui--shownotes-pane (&key ep)
  "Component-isolated Shownotes subscribing only to `:active-ch-idx'."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (active-ch (egaf-get app :active-ch-idx -1)))
    (egaf-podcast-ui--player-shownotes-body app st ep active-ch)))

(egaf-defcomponent egaf-podcast-ui--transcript-pane (&key ep scroll-id)
  "Component-isolated transcript subscribing to `:active-tx-idx' + auto-follow."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (active-tx (egaf-get app :active-tx-idx -1))
         (auto-follow (egaf-get app :tx-auto-follow t)))
    (egaf-use-effect
     :tx-follow (list active-tx auto-follow scroll-id)
     (lambda ()
       (when (and auto-follow (>= active-tx 0) scroll-id
                  (egaf-live-p app) (not (egaf-headless-p app)))
         (let ((seg-id (intern (format "pod-tx-seg-%d" active-tx))))
           (when (egaf-layout-rect app seg-id)
             (ignore-errors
               (egaf-scroll-into-view app scroll-id seg-id 32.0 nil)))))
       nil))
    (egaf-podcast-ui--player-transcript-body app st ep active-tx)))

(defun egaf-podcast-ui--render-episode-player (app st vw)
  "Render calm host-theme Episode Player (2-col desktop or full-bleed split)."
  (let* ((cl (egaf-podcast-ui--client app))
         (ep (egaf-get app :current-episode))
         (ptab (if (eq (egaf-get app :player-tab) 'transcript)
                   'transcript
                 'shownotes))
         (wide-split-p (>= vw 840.0))
         (right-w (if wide-split-p
                      (- vw (if (>= vw 1080.0) 384.0 348.0))
                    vw))
         (show-extra-tools (>= right-w 580.0))
         (scroll-sym (if wide-split-p 'pod-pl-right-scroll 'pod-pl-stack-scroll))
         (pad-x (cond (wide-split-p 26.0)
                      ((< vw 480.0) 14.0)
                      (t 20.0)))
         (reading-toolbar
          (egaf-hstack :width 'fill :height 44.0 :flex-shrink 0.0
                       :padding (list 0 pad-x 0 pad-x)
                       :justify 'between :align 'center :gap 8.0
                       :bg (egaf-style-get st :bg)
                       :border-bottom (list 1.0 (egaf-style-get
                                                 st :border-subtle))
            (egaf-ui-segmented
             '((shownotes "节目简介") (transcript "逐字稿"))
             :id 'pod-player-tabs :bind :player-tab
             :item-width (if (< right-w 440.0) 76.0 88.0))
            (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
              (egaf-ui-icon-button
               'chevron-left :id 'pod-prev-ch-btn
               :size 26.0 :variant 'ghost :radius 999.0
               :tooltip "上一章节 ({)"
               :on-click (lambda (_e)
                           (egaf-podcast-api-step-chapter cl app -1)))
              (egaf-ui-icon-button
               'chevron-right :id 'pod-next-ch-btn
               :size 26.0 :variant 'ghost :radius 999.0
               :tooltip "下一章节 (})"
               :on-click (lambda (_e)
                           (egaf-podcast-api-step-chapter cl app 1)))
              (egaf-ui-button "摘录" :id 'pod-capture-btn
                              :variant 'ghost :size 'xs :icon 'plus :radius 999.0
                              :tooltip "摘录当前时间点与片段到 Org 笔记 (C)"
                              :on-click (lambda (_e)
                                          (egaf-podcast-capture-clip)))
              (when show-extra-tools
                (egaf-ui-button "导出" :id 'pod-export-notes-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :tooltip "导出整集 Org 笔记 (X)"
                                :on-click (lambda (_e)
                                            (egaf-podcast-export-notes))))
              (when show-extra-tools
                (egaf-ui-button "Buffer" :id 'pod-emacs-notes-btn
                                :variant 'ghost :size 'xs :radius 999.0
                                :tooltip "在 Emacs 原生 Buffer 中打开 (N / L)"
                                :on-click
                                (lambda (_e)
                                  (if (eq ptab 'transcript)
                                      (egaf-podcast-transcript-buffer)
                                    (egaf-podcast-shownotes-buffer))))))))
         (tab-body
          (if (eq ptab 'transcript)
              (egaf-podcast-ui--transcript-pane
               :key 'pod-tx-pane :ep ep :scroll-id scroll-sym)
            (egaf-podcast-ui--shownotes-pane :key 'pod-sn-pane :ep ep))))
    (if wide-split-p
        (egaf-hstack :id 'pod-player-screen :width 'fill :flex 1.0
                     :overflow 'hidden :bg (egaf-style-get st :bg)
          (egaf-podcast-ui--player-console-pane app st ep vw t)
          (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
                       :bg (egaf-style-get st :bg)
            reading-toolbar
            (egaf-scroll :key 'pod-pl-right-scroll
                         :scroll-id 'pod-pl-right-scroll
                         :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                         :show-scrollbar t
              (egaf-vstack :width 'fill :padding (list 18 pad-x 28 pad-x)
                tab-body))))
      (egaf-vstack :id 'pod-player-screen :width 'fill :flex 1.0
                   :overflow 'hidden :bg (egaf-style-get st :bg)
        (egaf-podcast-ui--player-console-pane app st ep vw nil)
        reading-toolbar
        (egaf-scroll :key 'pod-pl-stack-scroll :scroll-id 'pod-pl-stack-scroll
                     :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                     :bg (egaf-style-get st :bg) :show-scrollbar t
          (egaf-vstack :width 'fill :padding (list 16 pad-x 26 pad-x)
            tab-body))))))

;;;; Audio & Podcast DSP Modal, Play Queue Drawer & Open RSS / OPML Modal

(defun egaf-podcast-ui--audio-modal (app st)
  "Render Audio & Podcast DSP settings modal (0 subscriptions when closed)."
  (let ((open (egaf-get app :audio-popover-open)))
    (egaf-ui-modal
     open
     :key 'pod-audio-modal
     :title "音量与播客音频增强"
     :width 396.0
     :on-close (lambda () (egaf-set app :audio-popover-open nil))
     :footer
     (when open
       (let* ((cl (egaf-podcast-ui--client app))
              (vol (float (or (egaf-get app :volume) 75.0)))
              (muted (or (egaf-get app :muted) (<= vol 0.0))))
         (egaf-hstack :width 'fill :justify 'between :align 'center
           (egaf-ui-button (if muted "取消静音" "一键静音")
                           :id 'pod-audio-mute-btn
                           :variant (if muted 'cta 'secondary)
                           :size 'xs :icon (if muted 'volume 'volume-mute)
                           :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-toggle-mute cl app)))
           (egaf-ui-button "完成" :id 'pod-audio-done-btn
                           :variant 'secondary :size 'xs :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-set app :audio-popover-open nil))))))
     :body
     (when open
       (let* ((cl (egaf-podcast-ui--client app))
              (vol (float (or (egaf-get app :volume) 75.0)))
              (muted (or (egaf-get app :muted) (<= vol 0.0)))
              (spd (float (or (egaf-get app :playback-speed) 1.0)))
              (trim-s (not (null (egaf-get app :trim-silence))))
              (vboost (not (null (egaf-get app :voice-boost)))))
         (egaf-vstack :id 'pod-audio-panel :width 'fill :gap 16.0
           (egaf-ui-slider
            vol :id 'pod-vol-slider :min 0.0 :max 100.0 :step 1
            :label (if muted "音量（当前已静音）" "输出音量")
            :format-fn (lambda (v) (format "%.0f%%" v))
            :on-change (lambda (v) (egaf-podcast-api-set-volume cl app v t))
            :on-commit (lambda (v) (egaf-podcast-api-set-volume cl app v t))
            :style st)
           (egaf-divider :color (egaf-style-get st :border-subtle))
           (egaf-vstack :width 'fill :gap 8.0
             (egaf-text (format "播放倍速（当前 %s）"
                                (egaf-podcast-api-format-speed spd))
                        :size 12.0 :weight 'medium
                        :color (egaf-style-get st :text-secondary))
             (egaf-hstack :width 'fill :gap 6.0 :wrap t
               (cl-loop for s in '(0.8 1.0 1.25 1.5 1.75 2.0 2.5)
                        for act = (< (abs (- s spd)) 0.04)
                        collect
                        (let ((target-s s))
                          (egaf-ui-button
                           (egaf-podcast-api-format-speed s)
                           :key (format "spd-opt-%s" s)
                           :id (intern (format "pod-spd-opt-%d"
                                               (round (* s 100))))
                           :variant (if act 'secondary 'ghost)
                           :active act :size 'xs :radius 999.0
                           :on-click (lambda (_e)
                                       (egaf-podcast-api-set-speed
                                        cl app target-s)))))))
           (egaf-divider :color (egaf-style-get st :border-subtle))
           (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
             (egaf-vstack :flex 1.0 :gap 2.0
               (egaf-text "静音跳过 (Trim Silence)" :size 13.0 :weight 'medium
                          :color (egaf-style-get st :text))
               (egaf-text "自动压缩停顿冷场，提升对谈信息密度" :size 11.5
                          :color (egaf-style-get st :text-muted)))
             (egaf-ui-toggle
              trim-s :id 'pod-trim-silence-toggle
              :on-change (lambda (v)
                           (egaf-podcast-api-set-audio-filters
                            cl app v vboost))))
           (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
             (egaf-vstack :flex 1.0 :gap 2.0
               (egaf-text "人声增强 (Voice Boost)" :size 13.0 :weight 'medium
                          :color (egaf-style-get st :text))
               (egaf-text "动态响度均衡与低频滤噪，多人对谈音量更平稳" :size 11.5
                          :color (egaf-style-get st :text-muted)))
             (egaf-ui-toggle
              vboost :id 'pod-voice-boost-toggle
              :on-change (lambda (v)
                           (egaf-podcast-api-set-audio-filters
                            cl app trim-s v))))))))))

(defun egaf-podcast-ui--queue-drawer (app st vw)
  "Render local `待播列表' slide-over drawer (0 subscriptions when closed)."
  (let* ((open (egaf-get app :queue-open))
         (cl (egaf-podcast-ui--client app))
         (queue (when open (egaf-get app :queue)))
         (cur-eid (when open (egaf-get app :current-eid)))
         (dw (min 392.0 (max 288.0 (* 0.42 vw)))))
    (egaf-ui-drawer
     open
     :key 'pod-queue-drawer :id 'pod-queue-drawer-panel
     :side 'right :width dw
     :title (if open (format "待播列表 (%d)" (length queue)) "待播列表")
     :subtitle "C-x C-q 原位重排"
     :on-close (lambda () (egaf-set app :queue-open nil))
     :header-right
     (when (and open queue)
       (egaf-hstack :gap 4.0 :align 'center
         (egaf-ui-button "清已播" :id 'pod-queue-clear-done-btn
                         :variant 'ghost :size 'xs
                         :on-click (lambda (_e)
                                     (egaf-podcast-api-queue-clear-finished
                                      cl app)))
         (egaf-ui-button "清空" :id 'pod-queue-clear-btn
                         :variant 'ghost :size 'xs
                         :on-click (lambda (_e)
                                     (egaf-set app :queue nil)
                                     (egaf-podcast-api-save-local-queue-async
                                      app)))))
     :body
     (when open
       (if (null queue)
           (egaf-ui-empty-state "待播列表为空"
                                :subtitle "点单集右侧 + 或右键可加入队列"
                                :icon 'list)
         (egaf-ui-virtual-list
          app queue
          :key 'pod-queue-vlist :id 'pod-queue-vlist :scroll-id 'pod-queue-scroll
          :flex 1.0 :item-height 58.0
          :dom-collection 'queue
          :dom-editable t
          :dom-format-item (lambda (ep idx)
                             (egaf-podcast-dom-format-episode ep idx cur-eid))
          :on-dom-commit (lambda (diff rb)
                           (egaf-podcast-dom-commit-queue cl app diff rb))
          :on-activate (lambda (ep _idx)
                         (egaf-podcast-api-play-episode cl app ep))
          :render-item
          (lambda (ep idx)
            (let* ((eid (plist-get ep :eid))
                   (is-cur (and cur-eid (equal eid cur-eid))))
              (egaf-hstack
               :key (format "qrow-%s" eid)
               :id (intern (format "pod-qrow-%d" idx))
               :width 'fill :height 56.0 :padding '(6 12) :gap 10.0 :align 'center
               :bg (when is-cur (egaf-podcast-ui--accent-wash st 0.14))
               :cursor 'hand
               :hover-style (unless is-cur
                              (list :bg (egaf-style-get st :surface-hover)))
               :on-click (lambda (_e) (egaf-podcast-api-play-episode cl app ep))
               (egaf-podcast-ui--cover-box st (plist-get ep :cover)
                                           :size 38.0 :radius 7.0
                                           :title (plist-get ep :podcast-title)
                                           :color (plist-get ep :podcast-color))
               (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                 (egaf-text (plist-get ep :title) :size 12.5 :weight 'medium
                            :color (if is-cur
                                       (egaf-podcast-ui--accent st)
                                     (egaf-style-get st :text))
                            :ellipsis t)
                 (egaf-text (format "%s · %s"
                                    (plist-get ep :podcast-title)
                                    (egaf-podcast-ui--short-minutes
                                     (plist-get ep :duration)))
                            :size 11.0 :color (egaf-style-get st :text-muted)
                            :ellipsis t))
               (egaf-ui-icon-button
                'close :size 24.0 :variant 'ghost
                :tooltip "移出待播列表"
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (egaf-podcast-api-queue-remove cl app eid))))))))))))

(defun egaf-podcast-ui--add-feed-modal (app st)
  "Render RSS / Public Share URL / OPML 2.0 modal (0 subscriptions when closed)."
  (let ((open (egaf-get app :add-feed-open))
        (cl (egaf-podcast-ui--client app)))
    (egaf-ui-modal
     open
     :key 'pod-add-feed-modal
     :title "添加订阅与 OPML"
     :subtitle "免登录支持标准 RSS / Atom、Apple Podcasts 与小宇宙公开链接"
     :width 476.0
     :on-close (lambda () (egaf-set app :add-feed-open nil))
     :footer
     (when open
       (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0
         (egaf-hstack :gap 6.0 :align 'center
           (egaf-ui-button "导入 OPML" :id 'pod-opml-import-btn
                           :variant 'secondary :size 'sm :radius 10.0
                           :on-click (lambda (_e) (egaf-podcast-import-opml)))
           (egaf-ui-button "导出 OPML" :id 'pod-opml-export-btn
                           :variant 'ghost :size 'sm :radius 10.0
                           :on-click (lambda (_e) (egaf-podcast-export-opml))))
         (egaf-hstack :gap 8.0 :align 'center
           (egaf-ui-button "关闭" :id 'pod-feed-cancel-btn
                           :variant 'ghost :size 'sm :radius 10.0
                           :on-click (lambda (_e)
                                       (egaf-set app :add-feed-open nil)))
           (egaf-ui-button "解析并添加" :id 'pod-feed-submit-btn
                           :variant 'cta :size 'sm :radius 10.0
                           :on-click
                           (lambda (_e)
                             (egaf-podcast-api-add-feed
                              cl app
                              (egaf-untracked
                               (egaf-get app :add-feed-draft))))))))
     :body
     (when open
       (let ((subs (egaf-get app :subscriptions)))
         (egaf-vstack :width 'fill :gap 12.0
           (egaf-text "粘贴播客 RSS 订阅链接、Apple Podcasts 节目链接或小宇宙公开节目/单集链接："
                      :width 'fill :size 12.5 :line-height 1.45 :wrap t
                      :color (egaf-style-get st :text-secondary))
           (egaf-ui-input
            :id 'pod-feed-input
            :bind :add-feed-draft :width 'fill
            :placeholder "https://pan.icu/feed 或 https://www.xiaoyuzhoufm.com/episode/..."
            :on-submit (lambda (v) (egaf-podcast-api-add-feed cl app v)))
           (when subs
             (egaf-vstack :width 'fill :gap 6.0 :padding '(4 0 0 0)
               (egaf-text (format "当前本机已订阅源 (%d)" (length subs))
                          :size 11.5 :weight 'bold
                          :color (egaf-style-get st :text-muted))
               (egaf-scroll :key 'pod-feed-list-scroll
                            :scroll-id 'pod-feed-list-scroll
                            :width 'fill :height (min 156.0 (* 38.0 (length subs)))
                            :padding 0 :overflow-x 'hidden :show-scrollbar t
                 (egaf-vstack :width 'fill :gap 4.0
                   (cl-loop for pod in subs
                            for idx from 0
                            for furl = (or (plist-get pod :feed-url) "")
                            collect
                            (let ((target-pod pod)
                                  (target-url furl))
                              (egaf-hstack :key (format "mfeed-%s"
                                                        (plist-get pod :pid))
                                           :width 'fill :padding '(6 8) :gap 8.0
                                           :align 'center :radius 8.0
                                           :bg (egaf-style-get st :bg-subtle)
                                (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                                  (egaf-text (or (plist-get pod :title) "")
                                             :size 12.0 :weight 'medium
                                             :color (egaf-style-get st :text)
                                             :ellipsis t)
                                  (unless (string-empty-p furl)
                                    (egaf-text furl :size 10.5
                                               :color (egaf-style-get
                                                       st :text-muted)
                                               :ellipsis t)))
                                (unless (string-empty-p furl)
                                  (egaf-ui-icon-button
                                   'copy :size 24.0 :variant 'ghost :radius 999.0
                                   :tooltip "复制 RSS 地址"
                                   :on-click (lambda (_e)
                                               (kill-new target-url)
                                               (egaf-podcast-api-notify
                                                app "已复制 RSS 地址" 'info 1.5))))
                                (egaf-ui-icon-button
                                 'trash :size 24.0 :variant 'ghost :radius 999.0
                                 :tooltip "取消订阅"
                                 :on-click
                                 (lambda (_e)
                                   (egaf-podcast-api-toggle-subscribe
                                    cl app target-pod))))))))))
           (egaf-text "提示：从 Apple Podcasts、Overcast、Pocket Casts、AntennaPod 导出的 .opml 文件可一键批量迁移。"
                      :width 'fill :size 11.5 :line-height 1.45 :wrap t
                      :color (egaf-style-get st :text-muted))))))))

;;;; Unified Desktop Preferences View (`settings')

(defun egaf-podcast-ui--render-settings (app st cw)
  "Render structured desktop Preferences page (`外观 · 音频 · 存储 · Emacs')."
  (let* ((cl (egaf-podcast-ui--client app))
         (pad-x (if (< cw 600.0) 14.0 26.0))
         (theme (egaf-get app :theme 'emacs))
         (font-preset (egaf-get app :font-preset 'wenkai))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (trim-s (not (null (egaf-get app :trim-silence))))
         (vboost (not (null (egaf-get app :voice-boost))))
         (sb-sec (or (egaf-get app :seek-back-sec)
                     egaf-podcast-seek-backward-seconds
                     15))
         (sf-sec (or (egaf-get app :seek-fwd-sec)
                     egaf-podcast-seek-forward-seconds
                     30))
         (country (or (egaf-get app :directory-country) "CN"))
         (sub-dp (or (egaf-get app :sub-icon-dp)
                     egaf-podcast-subscription-icon-size
                     'auto))
         (auto-follow (egaf-get app :tx-auto-follow t))
         (hide-music (not (null (egaf-get app :tx-hide-music))))
         (ml-on (bound-and-true-p egaf-podcast-mode-line-mode))
         (dl-dir (abbreviate-file-name (egaf-podcast-api-download-dir)))
         (notes-f (abbreviate-file-name
                   (or (and (boundp 'egaf-podcast-notes-file)
                            egaf-podcast-notes-file)
                       "~/.emacs.d/egaf-podcast/notes.org"))))
    (egaf-scroll :key 'pod-settings-scroll :scroll-id 'pod-settings-scroll
                 :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                 :show-scrollbar t
      (egaf-vstack :id 'pod-settings-view
                   :width 'fill :max-width 760.0 :margin '(0 auto)
                   :padding (list 12 pad-x 96 pad-x) :gap 18.0
        ;; Page Header
        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0 :wrap t
          (egaf-vstack :gap 3.0 :flex 1.0
            (egaf-text "偏好设置" :size 18.0 :weight 'bold
                       :color (egaf-style-get st :text))
            (egaf-text "所有改动即时生效并自动持久化至本地，按 ESC 或 q 返回上一视图。"
                       :size 11.5 :color (egaf-style-get st :text-muted) :wrap t))
          (egaf-ui-button "完成返回"
                          :id 'pod-settings-done-btn
                          :variant 'secondary :size 'xs :radius 8.0
                          :on-click (lambda (_e)
                                      (egaf-podcast-ui--go-back app))))

        ;; Section 1: Framework-Standard Appearance & CJK x Latin Typography
        (egaf-ui-appearance-settings-section
         :app app :id 'pod-sec-appearance :style st
         :themes egaf-podcast-ui--themes
         :current-theme theme
         :apply-theme (lambda (th)
                        (egaf-podcast-ui-apply-style app th nil)
                        (egaf-podcast-api-save-local-queue-async app))
         :presets (or egaf-podcast-font-presets egaf-typography-presets)
         :current-typography font-preset
         :apply-typography (lambda (fp)
                             (egaf-podcast-ui-apply-style app nil fp)
                             (egaf-podcast-api-save-local-queue-async app)))

        ;; Section 2: Playback & Podcast Audio DSP
        (egaf-ui-settings-section
         "播放与播客声学增强"
         :id 'pod-sec-audio :style st
         :subtitle "配置默认语速、快退快进步长与 mpv 实时人声滤镜"
         (egaf-ui-settings-row
          "播放倍速"
          (egaf-hstack :gap 5.0 :align 'center :wrap t
            (cl-loop for s in '(0.8 1.0 1.25 1.5 1.75 2.0 2.5)
                     for act = (< (abs (- s spd)) 0.04)
                     collect
                     (let ((target-s s))
                       (egaf-ui-button
                        (egaf-podcast-api-format-speed s)
                        :key (format "set-spd-%s" s)
                        :id (intern (format "pod-set-spd-%d" (round (* s 100))))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (egaf-podcast-api-set-speed cl app target-s))))))
          :description "支持针对单个播客节目在详情页覆盖独立倍速 (快捷键 v 循环)"
          :style st)
         (egaf-ui-settings-row
          "快退与快进秒数"
          (egaf-hstack :gap 8.0 :align 'center :wrap t
            (egaf-text "快退" :size 11.5 :color (egaf-style-get st :text-muted))
            (cl-loop for b in '(10 15 30)
                     for act = (= b sb-sec)
                     collect
                     (let ((sec b))
                       (egaf-ui-button
                        (format "-%ds" sec)
                        :key (format "set-sb-%d" sec)
                        :id (intern (format "pod-set-sb-%d" sec))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (setq egaf-podcast-seek-backward-seconds sec)
                                    (egaf-set app :seek-back-sec sec)))))
            (egaf-text "快进" :size 11.5 :color (egaf-style-get st :text-muted))
            (cl-loop for f in '(15 30 60)
                     for act = (= f sf-sec)
                     collect
                     (let ((sec f))
                       (egaf-ui-button
                        (format "+%ds" sec)
                        :key (format "set-sf-%d" sec)
                        :id (intern (format "pod-set-sf-%d" sec))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click (lambda (_e)
                                    (setq egaf-podcast-seek-forward-seconds sec)
                                    (egaf-set app :seek-fwd-sec sec))))))
          :description "同步作用于播放器按钮与键盘快捷键 [ / ]"
          :style st)
         (egaf-ui-settings-row
          "静音跳过 (Trim Silence)"
          (egaf-ui-toggle
           trim-s :id 'pod-set-trim-toggle :style st
           :on-change (lambda (v)
                        (egaf-podcast-api-set-audio-filters cl app v vboost)))
          :description "自动切掉对谈停顿空白，不改变自然说话音调 (快捷键 S)"
          :style st)
         (egaf-ui-settings-row
          "人声增强 (Voice Boost)"
          (egaf-ui-toggle
           vboost :id 'pod-set-boost-toggle :style st
           :on-change (lambda (v)
                        (egaf-podcast-api-set-audio-filters cl app trim-s v)))
          :description "动态响度压缩与低频滤噪，平衡多人远近麦音量差 (快捷键 B)"
          :style st))

        ;; Section 3: Directory, Subscriptions & Offline Storage
        (egaf-ui-settings-section
         "订阅、目录与本地存储"
         :id 'pod-sec-storage :style st
         :subtitle "开放协议 RSS / OPML 2.0 订阅迁移与本地离线缓存"
         (egaf-ui-settings-row
          "发现页播客目录"
          (egaf-hstack :gap 6.0 :align 'center
            (egaf-ui-button "中文目录"
                            :id 'pod-set-dir-cn
                            :variant (if (equal country "CN") 'secondary 'ghost)
                            :active (equal country "CN")
                            :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (unless (equal country "CN")
                                          (egaf-set app :directory-country "CN")
                                          (egaf-podcast-api-save-local-queue-async app)
                                          (egaf-podcast-api-load-home cl app t))))
            (egaf-ui-button "Global 国际"
                            :id 'pod-set-dir-us
                            :variant (if (not (equal country "CN")) 'secondary 'ghost)
                            :active (not (equal country "CN"))
                            :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (when (equal country "CN")
                                          (egaf-set app :directory-country "US")
                                          (egaf-podcast-api-save-local-queue-async app)
                                          (egaf-podcast-api-load-home cl app t)))))
          :description "切换精选榜单与分类频道的默认语区"
          :style st)
         (egaf-ui-settings-row
          "订阅架封面尺寸"
          (egaf-hstack :gap 6.0 :align 'center
            (cl-loop for pair in '((40 "紧凑") (auto "标准") (58 "舒展"))
                     for val = (car pair)
                     for lbl = (cadr pair)
                     for act = (equal sub-dp val)
                     collect
                     (let ((v val))
                       (egaf-ui-button
                        lbl
                        :key (format "set-subdp-%s" v)
                        :id (intern (format "pod-set-subdp-%s" v))
                        :variant (if act 'secondary 'ghost)
                        :active act :size 'xs :radius 6.0 :style st
                        :on-click
                        (lambda (_e)
                          (setq egaf-podcast-subscription-icon-size v)
                          (egaf-set app :sub-icon-dp v))))))
          :description "调整「订阅」页顶部常听播客封面墙的图标密度"
          :style st)
         (egaf-ui-settings-row
          "OPML 2.0 订阅导入与备份"
          (egaf-hstack :gap 6.0 :align 'center
            (egaf-ui-button "导入 OPML" :id 'pod-set-opml-in
                            :variant 'secondary :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e) (egaf-podcast-import-opml)))
            (egaf-ui-button "导出 OPML" :id 'pod-set-opml-out
                            :variant 'ghost :size 'xs :radius 6.0 :style st
                            :on-click (lambda (_e) (egaf-podcast-export-opml))))
          :description "与 Apple Podcasts、Overcast、Pocket Casts 无缝双向迁移"
          :style st)
         (egaf-ui-settings-row
          "离线单集缓存目录"
          (egaf-hstack :gap 8.0 :align 'center :wrap t
            (egaf-text dl-dir :size 11.5
                       :font (egaf-style-get st :font-mono)
                       :color (egaf-style-get st :text-secondary)
                       :ellipsis t)
            (egaf-ui-button "打开目录" :id 'pod-set-open-dl
                            :variant 'ghost :size 'xs :icon 'folder :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (let ((d (egaf-podcast-api-download-dir)))
                                          (make-directory d t)
                                          (dired-other-window d)))))
          :description "通过 `egaf-podcast-download-dir' 自定义离线音频存放位置"
          :style st))

        ;; Section 4: Emacs Ecosystem & Org Capture Integration
        (egaf-ui-settings-section
         "Emacs 协同与知识摘录"
         :id 'pod-sec-emacs :style st
         :subtitle "原生 mode-line 进度联动、逐字稿跟随与 Org 时间戳笔记"
         (egaf-ui-settings-row
          "状态栏实时播放进度"
          (egaf-ui-toggle
           ml-on :id 'pod-set-modeline-toggle :style st
           :on-change (lambda (v)
                        (egaf-podcast-mode-line-mode (if v 1 -1))
                        (egaf-refresh app)))
          :description "在全局 Emacs `mode-line' 显示当前播客进度，点击即可暂停或唤起窗口"
          :style st)
         (egaf-ui-settings-row
          "逐字稿自动跟随进度"
          (egaf-ui-toggle
           auto-follow :id 'pod-set-txfollow-toggle :style st
           :on-change (lambda (v) (egaf-set app :tx-auto-follow v)))
          :description "单集播放页切至「逐字稿」时自动滚动高亮当前时间点句段"
          :style st)
         (egaf-ui-settings-row
          "隐藏逐字稿过场音乐标记"
          (egaf-ui-toggle
           hide-music :id 'pod-set-txmusic-toggle :style st
           :on-change (lambda (v) (egaf-set app :tx-hide-music v)))
          :description "自动过滤 `[Music]` / `【音乐】` 纯伴奏段落"
          :style st)
         (egaf-ui-settings-row
          "Org 一键摘录笔记文件"
          (egaf-hstack :gap 8.0 :align 'center :wrap t
            (egaf-text notes-f :size 11.5
                       :font (egaf-style-get st :font-mono)
                       :color (egaf-style-get st :text-secondary)
                       :ellipsis t)
            (egaf-ui-button "打开笔记" :id 'pod-set-open-notes
                            :variant 'ghost :size 'xs :radius 6.0 :style st
                            :on-click
                            (lambda (_e)
                              (let ((f (expand-file-name notes-f)))
                                (make-directory (file-name-directory f) t)
                                (find-file-other-window f)))))
          :description "按 C 键摘录当前时间戳链接与前后 20 秒文稿写入该 Org 文件"
          :style st))))))

;;;; Root Renderer & Docked Mini-Player Sidebar

(egaf-defcomponent egaf-podcast-ui--top-bar-pane (&key vw)
  "Component-isolated top search chrome so typing `:search-draft' skips page body."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-podcast-ui--top-search-header app st vw)))

(egaf-defcomponent egaf-podcast-ui--page-body-pane (&key vw)
  "Component-isolated main page router decoupled from modals and search input."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nav (egaf-get app :nav 'discover)))
    (pcase nav
      ('subscriptions  (egaf-podcast-ui--render-subscriptions app st vw))
      ('profile        (egaf-podcast-ui--render-profile app st vw))
      ('settings       (egaf-podcast-ui--render-settings app st vw))
      ('podcast-detail (egaf-podcast-ui--render-podcast-detail app st vw))
      ('search         (egaf-podcast-ui--render-search app st vw))
      (_               (egaf-podcast-ui--render-discover app st vw)))))

(egaf-defcomponent egaf-podcast-ui--mini-player-pane (&key vw)
  "Component-isolated floating mini-player capsule."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-podcast-ui--mini-player-bar app st vw)))

(egaf-defcomponent egaf-podcast-ui--bottom-nav-pane ()
  "Component-isolated bottom 3-tab bar."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-podcast-ui--bottom-tab-bar app st)))

(egaf-defcomponent egaf-podcast-ui--overlays-pane (&key vw)
  "Component-isolated drawer & modal overlays so dialogs never rebuild background."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-box :width 0.0 :height 0.0 :overflow 'visible
      (egaf-podcast-ui--queue-drawer app st vw)
      (egaf-podcast-ui--audio-modal app st)
      (egaf-podcast-ui--add-feed-modal app st))))

(defun egaf-podcast-ui--on-node-ready (_info)
  "Reload `egaf-podcast' home feed once managed Node.js runtime finishes setup."
  (when-let* ((app (egaf-app-find 'egaf-podcast)))
    (when (egaf-live-p app)
      (egaf-podcast-api-load-home (egaf-podcast-ui--client app) app))))

(defun egaf-podcast-ui-render (app st vw _vh)
  "Render `egaf-podcast' (`发现' · `订阅' · `我的' + Capsule + Player)."
  (let ((player-open (egaf-get app :player-open)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (if player-open
          (egaf-podcast-ui--render-episode-player app st vw)
        (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
          (egaf-podcast-ui--top-bar-pane :key 'pod-top-pane :vw vw)
          (unless (or (egaf-podcast-api--mock-p)
                      (egaf-podcast-api-node-ready-p))
            (egaf-ui-nodejs-banner
             :key 'pod-node-banner :id 'pod-node-missing-banner
             :program-var 'egaf-podcast-node-program
             :on-ready #'egaf-podcast-ui--on-node-ready))
          (egaf-podcast-ui--page-body-pane :key 'pod-body-pane :vw vw)
          (egaf-podcast-ui--mini-player-pane :key 'pod-mini-pane :vw vw)
          (egaf-podcast-ui--bottom-nav-pane :key 'pod-bnav-pane)))
      (egaf-podcast-ui--overlays-pane :key 'pod-ovl-pane :vw vw))))

(defun egaf-podcast-ui-render-sidebar (app st _vw _vh)
  "Render compact 36-column docked side-window podcast mini-player."
  (let* ((cl (egaf-podcast-ui--client app))
         (ep (egaf-get app :current-episode))
         (playing (eq (egaf-get app :play-state) 'playing))
         (spd (float (or (egaf-get app :playback-speed) 1.0)))
         (vol (float (or (egaf-get app :volume) 75.0)))
         (muted (or (egaf-get app :muted) (<= vol 0.0)))
         (bins (egaf-get app :waveform-bins))
         (bookmarks (egaf-get app :bookmarks))
         (queue (egaf-get app :queue))
         (cur-eid (egaf-get app :current-eid))
         (pod-title (or (and ep (plist-get ep :podcast-title)) "播客"))
         (pod-color (or (and ep (plist-get ep :podcast-color)) ""))
         (acc (egaf-podcast-ui--accent st)))
    (egaf-vstack :width 'fill :height 'fill :padding '(12 12) :gap 12.0
                 :bg (egaf-style-get st :bg)
      (egaf-vstack :width 'fill :padding '(14 14) :gap 10.0 :radius 16.0
                   :bg (egaf-style-get st :bg-subtle)
                   :border (egaf-style-get st :border-subtle) :border-width 1.0
        (egaf-hstack :width 'fill :gap 10.0 :align 'center
          (egaf-podcast-ui--cover-box st (and ep (plist-get ep :cover))
                                      :size 46.0 :radius 9.0
                                      :title pod-title :color pod-color)
          (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
            (egaf-text pod-title :size 11.0 :weight 'medium
                       :color acc :ellipsis t)
            (egaf-text (or (and ep (plist-get ep :title)) "未选择单集")
                       :size 12.5 :weight 'bold
                       :color (egaf-style-get st :text)
                       :wrap t :max-lines 2)))
        (egaf-podcast-ui--live-waveform
         :key 'pod-sb-waveform
         :ep ep :bins bins :bookmarks bookmarks :compact t)
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-ui-icon-button
           (if muted 'volume-mute 'volume)
           :id 'pod-sb-vol :size 28.0 :variant 'ghost :radius 999.0
           :color (if muted
                      (egaf-podcast-ui--danger st)
                    (egaf-style-get st :text-secondary))
           :tooltip "音量与音频增强 (A)"
           :on-click (lambda (_e)
                       (egaf-update app :audio-popover-open #'not)))
          (egaf-ui-button "-15s" :id 'pod-sb-back
                          :variant 'ghost :size 'xs :radius 999.0
                          :on-click (lambda (_e)
                                      (egaf-podcast-api-seek-relative
                                       cl app -15.0)))
          (egaf-podcast-ui--circle-play-btn
           st playing :id 'pod-sb-play :size 36.0 :solid t
           :on-click (lambda (_e) (egaf-podcast-api-toggle-play cl app)))
          (egaf-ui-button "+30s" :id 'pod-sb-fwd
                          :variant 'ghost :size 'xs :radius 999.0
                          :on-click (lambda (_e)
                                      (egaf-podcast-api-seek-relative
                                       cl app 30.0)))
          (egaf-ui-button (egaf-podcast-api-format-speed spd)
                          :id 'pod-sb-speed
                          :variant 'secondary :size 'xs :radius 999.0
                          :on-click (lambda (_e)
                                      (egaf-podcast-api-cycle-speed cl app)))))
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-hstack :gap 6.0 :align 'center
          (egaf-podcast-ui--podcast-mark st 18.0)
          (egaf-text (format "待播列表 (%d)" (length queue))
                     :size 12.0 :weight 'bold
                     :color (egaf-style-get st :text-secondary)))
        (egaf-ui-button "主界面" :variant 'ghost :size 'xs :radius 999.0
                        :on-click (lambda (_e) (egaf-podcast))))
      (egaf-scroll :key 'pod-sb-scroll :scroll-id 'pod-sb-scroll
                   :width 'fill :flex 1.0 :padding 0 :overflow-x 'hidden
                   :show-scrollbar t
        (egaf-vstack :width 'fill :gap 2.0
          (cl-loop for item in queue
                   for is-cur = (and cur-eid
                                     (equal cur-eid (plist-get item :eid)))
                   collect
                   (let ((target item))
                     (egaf-hstack
                      :key (format "sbq-%s" (plist-get item :eid))
                      :width 'fill :padding '(7 8) :gap 9.0 :radius 9.0
                      :align 'center :cursor 'hand
                      :bg (when is-cur (egaf-podcast-ui--accent-wash st 0.14))
                      :hover-style (unless is-cur
                                     (list :bg (egaf-style-get
                                                st :surface-hover)))
                      :on-click (lambda (_e)
                                  (egaf-podcast-api-play-episode cl app target))
                      (egaf-podcast-ui--cover-box
                       st (plist-get item :cover)
                       :size 34.0 :radius 6.0
                       :title (plist-get item :podcast-title)
                       :color (plist-get item :podcast-color))
                      (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                        (egaf-text (or (plist-get item :title) "")
                                   :size 12.0 :weight 'medium
                                   :color (if is-cur
                                              acc
                                            (egaf-style-get st :text))
                                   :ellipsis t)
                        (egaf-text (or (plist-get item :podcast-title) "")
                                   :size 10.5
                                   :color (egaf-style-get st :text-muted)
                                   :ellipsis t)))))))
      (egaf-podcast-ui--audio-modal app st))))

(provide 'egaf-podcast-ui)
;;; egaf-podcast-ui.el ends here
