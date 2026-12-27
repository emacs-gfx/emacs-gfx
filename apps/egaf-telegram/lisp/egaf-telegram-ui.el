;;; egaf-telegram-ui.el --- Sub-ms component-isolated Telegram Desktop GPU UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Sub-millisecond, signal-isolated declarative GPU replica of macOS Telegram
;; (`Telegram.app') + `telega.el' power capabilities:
;; - Fine-grained `egaf-defcomponent' isolation (`chat-list', `conv-header',
;;   `voice-pill', `timeline' with O(1) per-message VNode memoization,
;;   `composer', `info-dock', `overlays', and `media-viewer' + `media-stage')
;;   so typing in the composer or playing 24 FPS video never touches sibling
;;   panes or message bubbles.
;; - 100% Full-Viewport Edge-to-Edge Cinema Media Gallery & 24 FPS In-Emacs
;;   GPU Video / GIF / Video-Note Player (`egaf-ui-slider' timeline scrubber,
;;   live download progress ring + automatic playback on completion, zoom,
;;   rotate, chat-wide filmstrip, save, copy, and external `mpv' popout).
;; - Full TDLib & Telega content coverage: Albums, Photos, Videos, GIFs, Round
;;   Video Notes, Voice Waveforms, Audio, Stickers, Animated Emojis, Documents,
;;   Interactive Polls, Contacts, Locations, Dice, Call cards, Click-to-Reveal
;;   Text & Media Spoilers, Blockquotes, Inline Bot Keyboards, Tabbed
;;   Emoji/Sticker/GIF Picker, Multi-Message Batch Selection, Thread Replies,
;;   Clipboard Image Paste, Silent/Scheduled Send, and Centered Modals.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-telegram-api)
(require 'egaf-telegram-dom)

(declare-function egaf-telegram "egaf-telegram" ())
(declare-function egaf-telegram-chat-buffer "egaf-telegram-emacs" ())
(declare-function egaf-telegram-org-insert-link "egaf-telegram-emacs" (&optional msg))

(defvar egaf-telegram-font-presets)
(defvar egaf-telegram-default-theme)
(defvar egaf-telegram-default-font)
(defvar egaf-telegram-ret-behavior)

;;;; Palettes (`emacs' Host Theme + Modern High-Craft Night & Day)

(defconst egaf-telegram-ui--night-palette
  (list :dark t
        :bg "#1E2126" :bg-subtle "#111316"
        :surface "#252930" :surface-2 "#2C3038"
        :surface-hover "#272B33" :surface-active "#2A3647"
        :surface-elevated "#22262D" :surface-chrome "#1E2126"
        :input-bg "#2C3037" :track "#363B44" :scrim "#06080BC4"
        :border "#131519" :border-chrome "#131519"
        :border-subtle "#2B3038" :border-strong "#383E48" :border-focus "#5A9EE6"
        :text "#F3F5F8" :text-secondary "#C2CAD4"
        :text-muted "#8B94A3" :text-subtle "#687180" :text-inverse "#FFFFFF"
        :accent "#5A9EE6" :accent-soft "#5A9EE624"
        :accent-border "#5A9EE655" :accent-text "#FFFFFF"
        :cta-bg "#2D6AB0" :cta-hover "#3677C2" :cta-active "#245792" :cta-text "#FFFFFF"
        :success "#3B82F6" :warning "#F59E0B" :danger "#EF4444")
  "Modern macOS Telegram Obsidian Graphite dark color palette.")

(defconst egaf-telegram-ui--day-palette
  (list :dark nil
        :bg "#F8F9FB" :bg-subtle "#EDF0F5"
        :surface "#FFFFFF" :surface-2 "#EEF1F6"
        :surface-hover "#EFF3F8" :surface-active "#E2ECF8"
        :surface-elevated "#FFFFFF" :surface-chrome "#FFFFFF"
        :input-bg "#EEF1F6" :track "#D6DEE8" :scrim "#0F172A54"
        :border "#E5E9F0" :border-chrome "#E5E9F0"
        :border-subtle "#ECF0F5" :border-strong "#CBD5E1" :border-focus "#2B6CB0"
        :text "#0F172A" :text-secondary "#475569"
        :text-muted "#647080" :text-subtle "#94A3B8" :text-inverse "#FFFFFF"
        :accent "#2B6CB0" :accent-soft "#2B6CB018"
        :accent-border "#2B6CB044" :accent-text "#FFFFFF"
        :cta-bg "#2B6CB0" :cta-hover "#235A96" :cta-active "#1C497A" :cta-text "#FFFFFF"
        :success "#2563EB" :warning "#D97706" :danger "#DC2626")
  "Modern Nordic Alabaster & Slate-Azure light color palette.")

(defvar egaf-telegram-ui--text-px-cache (make-hash-table :test #'equal)
  "Memoized single-line pixel width cache for tight content-hugging bubbles.")

(defvar egaf-telegram-ui--bubble-cache (make-hash-table :test #'equal)
  "Per-message VNode memoization cache preserving `eq' identity across renders.")

(defun egaf-telegram-ui-clear-caches ()
  "Clear memoized text measurement and message VNode caches on style changes."
  (clrhash egaf-telegram-ui--text-px-cache)
  (clrhash egaf-telegram-ui--bubble-cache))

(defun egaf-telegram-ui-palette (theme)
  "Resolve THEME symbol (`emacs', `tg-night', `tg-day') to EGAF palette."
  (pcase theme
    ('tg-night egaf-telegram-ui--night-palette)
    ('tg-day   egaf-telegram-ui--day-palette)
    (_         'emacs)))

(defun egaf-telegram-ui-apply-style (app &optional theme font-preset)
  "Apply THEME and/or FONT-PRESET onto APP and update reactive style tokens."
  (let* ((th (or theme (egaf-untracked (egaf-get app :theme)) 'emacs))
         (fp (or font-preset (egaf-untracked (egaf-get app :font-preset)) 'system))
         (fmeta (alist-get fp egaf-telegram-font-presets))
         (typo (if fmeta
                   (list :font-sans (plist-get fmeta :sans)
                         :font-num (plist-get fmeta :num)
                         :font-mono (plist-get fmeta :mono))
                 fp)))
    (egaf-telegram-ui-clear-caches)
    (egaf-batch
      (when theme (egaf-set app :theme th))
      (when font-preset (egaf-set app :font-preset fp)))
    (egaf-set-style app :palette (egaf-telegram-ui-palette th) :typography typo)))

(defun egaf-telegram-ui--measure-px (text size &optional weight font)
  "Return memoized single-line width in dp for TEXT at SIZE, WEIGHT, and FONT."
  (if (or (null text) (string-empty-p text))
      0.0
    (let* ((key (list text size weight font))
           (hit (gethash key egaf-telegram-ui--text-px-cache)))
      (or hit
          (let ((w (if (fboundp 'egfx-measure-text)
                       (float (or (plist-get (egfx-measure-text
                                              text :size (float size)
                                              :font font
                                              :weight (or weight 'normal))
                                             :width)
                                  (* (string-width text) size 0.56)))
                     (* (string-width text) (float size) 0.56))))
            (when (> (hash-table-count egaf-telegram-ui--text-px-cache) 4000)
              (clrhash egaf-telegram-ui--text-px-cache))
            (puthash key w egaf-telegram-ui--text-px-cache)
            w)))))

(defun egaf-telegram-ui--dark-p (app st)
  "Return non-nil when APP and ST are rendering a dark palette."
  (and (not (eq (egaf-get app :theme) 'tg-day))
       (or (eq (egaf-get app :theme) 'tg-night)
           (egaf-style-get st :dark))))

(defun egaf-telegram-ui--accent-col (app st)
  "Return theme accent color across `emacs', `tg-night', and `tg-day'."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-day "#2B6CB0")
    ('tg-night "#5A9EE6")
    (_ (or (egaf-style-get st :accent)
           (if (egaf-style-get st :dark) "#5A9EE6" "#2B6CB0")))))

(defun egaf-telegram-ui--sidebar-bg (app st)
  "Return left & right sidebar surface harmonized with active theme."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#1E2126")
    ('tg-day   "#F8F9FB")
    (_         (or (egaf-style-get st :bg) "#212428"))))

(defun egaf-telegram-ui--chrome-bg (app st)
  "Return top header & bottom composer chrome surface."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#1E2126")
    ('tg-day   "#FFFFFF")
    (_         (or (egaf-style-get st :bg) "#212428"))))

(defun egaf-telegram-ui--search-bg (app st)
  "Return pill search input surface matching active theme."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#2C3037")
    ('tg-day   "#EEF1F6")
    (_         (let ((hbg (or (egaf-style-get st :bg) "#212428")))
                 (if (egaf-style-get st :dark)
                     (egaf-color-mix hbg "#FFFFFF" 0.085)
                   (egaf-color-mix hbg "#0F172A" 0.055))))))

(defun egaf-telegram-ui--border-col (app st)
  "Return crisp `1px' hairline divider color."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#131519")
    ('tg-day   "#E5E9F0")
    (_         (let ((hbg (or (egaf-style-get st :bg) "#212428")))
                 (if (egaf-style-get st :dark)
                     (egaf-color-mix hbg "#000000" 0.34)
                   (egaf-color-mix hbg "#0F172A" 0.10))))))

(defun egaf-telegram-ui--hover-bg (app st)
  "Return calm hover surface for chat rows & sidebar items."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#262A32")
    ('tg-day   "#EFF3F8")
    (_         (let ((hbg (or (egaf-style-get st :bg) "#212428")))
                 (if (egaf-style-get st :dark)
                     (egaf-color-mix hbg "#FFFFFF" 0.055)
                   (egaf-color-mix hbg "#0F172A" 0.04))))))

(defun egaf-telegram-ui--text-col (app st)
  "Return primary foreground text color."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#F3F5F8")
    ('tg-day   "#0F172A")
    (_         (or (egaf-style-get st :text)
                   (if (egaf-style-get st :dark) "#F3F5F8" "#0F172A")))))

(defun egaf-telegram-ui--muted-col (app st)
  "Return readable secondary metadata color."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#8B94A3")
    ('tg-day   "#647080")
    (_         (or (egaf-style-get st :text-muted)
                   (if (egaf-style-get st :dark) "#8B94A3" "#647080")))))

(defun egaf-telegram-ui--canvas-bg (app st)
  "Return conversation canvas backdrop distinct from message bubbles."
  (let ((th (egaf-get app :theme 'emacs))
        (dark-p (egaf-style-get st :dark))
        (hbg (or (egaf-style-get st :bg) "#212428")))
    (cond
     ((eq th 'tg-night) "#111316")
     ((eq th 'tg-day)   "#EDF0F5")
     (dark-p            (egaf-color-mix hbg "#07090C" 0.34))
     (t                 (egaf-color-mix hbg "#CBD5E1" 0.24)))))

(defun egaf-telegram-ui--incoming-bubble-bg (app st)
  "Return incoming message bubble card color."
  (let ((th (egaf-get app :theme 'emacs))
        (dark-p (egaf-style-get st :dark))
        (hbg (or (egaf-style-get st :bg) "#212428")))
    (cond
     ((eq th 'tg-night) "#252930")
     ((eq th 'tg-day)   "#FFFFFF")
     (dark-p            (egaf-color-mix hbg "#FFFFFF" 0.06))
     (t                 "#FFFFFF"))))

(defun egaf-telegram-ui--outgoing-bubble-bg (app st)
  "Return refined outgoing message bubble surface color."
  (let ((th (egaf-get app :theme 'emacs))
        (dark-p (egaf-style-get st :dark))
        (hbg (or (egaf-style-get st :bg) "#212428"))
        (hacc (or (egaf-style-get st :accent) "#5A9EE6")))
    (cond
     ((eq th 'tg-night) "#21374F")
     ((eq th 'tg-day)   "#DFECFA")
     (dark-p            (egaf-color-mix (egaf-color-mix hbg "#FFFFFF" 0.07) hacc 0.21))
     (t                 (egaf-color-mix "#FFFFFF" hacc 0.13)))))

(defun egaf-telegram-ui--active-row-bg (app st)
  "Return calm, refined active selected chat row fill."
  (let ((th (egaf-get app :theme 'emacs))
        (dark-p (egaf-style-get st :dark))
        (hbg (or (egaf-style-get st :bg) "#212428"))
        (hacc (or (egaf-style-get st :accent) "#5A9EE6")))
    (cond
     ((eq th 'tg-night) "#2A3647")
     ((eq th 'tg-day)   "#E2ECF8")
     (dark-p            (egaf-color-mix (egaf-color-mix hbg "#FFFFFF" 0.08) hacc 0.22))
     (t                 (egaf-color-mix hbg hacc 0.14)))))

;;;; Crisp Monochrome Telegram Vector Icons (`egaf-vector')

(defun egaf-telegram-ui--icon-plane (size color &optional key)
  "Render crisp Telegram paper-plane vector icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((21.5 3.5) (2.5 11.0) (9.2 13.8) (18.5 6.5)
                   (11.4 15.2) (11.2 20.2) (14.4 16.8) (18.8 20.0) (21.5 3.5))
         :stroke color :line-width 1.8)))

(defun egaf-telegram-ui--icon-checks (delivery color &optional key)
  "Render Telegram `'sent' (`✓') or `'read' (`✓✓') checkmarks in COLOR."
  (if (equal delivery "read")
      (egaf-vector
       :key key :width 15.5 :height 11.0 :view-box '(0 0 18 12)
       (list :polyline :points '((1.4 6.4) (4.6 9.6) (11.0 2.3))
             :stroke color :line-width 1.65)
       (list :polyline :points '((6.3 6.4) (9.5 9.6) (16.2 2.3))
             :stroke color :line-width 1.65))
    (egaf-vector
     :key key :width 11.5 :height 11.0 :view-box '(0 0 13 12)
     (list :polyline :points '((1.8 6.4) (5.0 9.6) (11.0 2.3))
           :stroke color :line-width 1.65))))

(defun egaf-telegram-ui--icon-users (size color &optional key)
  "Render solid filled 2-person group silhouette icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :circle :cx 8.5 :cy 8.0 :r 3.4 :fill color)
   (list :pie :cx 8.5 :cy 19.6 :r 6.4 :start 180.0 :sweep 180.0 :fill color)
   (list :circle :cx 16.6 :cy 9.0 :r 2.7 :fill color :opacity 0.85)
   (list :pie :cx 16.8 :cy 19.4 :r 5.0 :start 180.0 :sweep 180.0 :fill color :opacity 0.85)))

(defun egaf-telegram-ui--icon-megaphone (size color &optional key)
  "Render solid filled channel megaphone silhouette icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :rect :x 3.2 :y 9.4 :w 5.0 :h 4.8 :radius 1.4 :fill color)
   (list :polygon :points '((8.0 9.4) (19.0 4.6) (19.0 18.8) (8.0 14.2)) :fill color)
   (list :rect :x 6.2 :y 14.0 :w 2.6 :h 4.8 :radius 1.0 :fill color)))

(defun egaf-telegram-ui--icon-bot (size color &optional key)
  "Render solid filled bot head silhouette icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :line :x1 12.0 :y1 3.2 :x2 12.0 :y2 6.8 :stroke color :line-width 2.0)
   (list :circle :cx 12.0 :cy 3.0 :r 1.4 :fill color)
   (list :rect :x 4.8 :y 6.8 :w 14.4 :h 11.6 :radius 3.8 :fill color)
   (list :circle :cx 9.2 :cy 12.4 :r 1.5 :fill "#181A1F")
   (list :circle :cx 14.8 :cy 12.4 :r 1.5 :fill "#181A1F")))

(defun egaf-telegram-ui--icon-paperclip (size color &optional key)
  "Render 45-degree tilted Telegram attachment paperclip icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((17.5 7.5) (9.2 15.8) (7.4 15.8) (7.4 14.0)
                   (16.2 5.2) (19.6 5.2) (20.8 7.8) (19.6 10.6)
                   (10.0 20.2) (5.6 20.2) (4.0 17.6) (5.4 14.4) (13.6 6.2))
         :stroke color :line-width 1.75)))

(defun egaf-telegram-ui--icon-mic (size color &optional key)
  "Render smooth rounded capsule Voice Microphone icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :rect :x 9.3 :y 3.8 :w 5.4 :h 9.6 :radius 2.7 :stroke color :line-width 1.75)
   (list :arc :cx 12.0 :cy 11.2 :r 5.8 :start 0.0 :sweep 180.0 :stroke color :line-width 1.75)
   (list :line :x1 12.0 :y1 17.0 :x2 12.0 :y2 20.4 :stroke color :line-width 1.75)))

(defun egaf-telegram-ui--icon-slash-box (size color bg &optional key)
  "Render Telegram Bot Commands `[/]' filled rounded-square keycap."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :rect :x 1.5 :y 1.5 :w 21.0 :h 21.0 :radius 5.5 :fill bg)
   (list :line :x1 14.4 :y1 6.8 :x2 9.6 :y2 17.2 :stroke color :line-width 1.9)))

(defun egaf-telegram-ui--icon-story-plus (size color &optional key)
  "Render Telegram search-bar right circle-plus icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :circle :cx 12.0 :cy 12.0 :r 8.2 :stroke color :line-width 1.55)
   (list :line :x1 12.0 :y1 8.5 :x2 12.0 :y2 15.5 :stroke color :line-width 1.6)
   (list :line :x1 8.5 :y1 12.0 :x2 15.5 :y2 12.0 :stroke color :line-width 1.6)))

(defun egaf-telegram-ui--icon-pin (size color &optional key)
  "Render solid 45-degree tilted pushpin silhouette icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polygon :points '((13.5 3.2) (20.8 10.5) (18.8 12.2) (11.8 5.2)) :fill color)
   (list :polygon :points '((12.4 5.8) (18.2 11.6) (14.4 15.2) (14.8 18.2) (5.8 9.2) (8.8 9.6)) :fill color)
   (list :line :x1 9.6 :y1 14.4 :x2 4.2 :y2 19.8 :stroke color :line-width 1.9)))

(defun egaf-telegram-ui--icon-folder (size color &optional key)
  "Render Chat Folder icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((3.0 6.0) (9.5 6.0) (11.5 8.5) (21.0 8.5)
                   (21.0 19.0) (3.0 19.0) (3.0 6.0))
         :stroke color :line-width 1.75)))

(defun egaf-telegram-ui--icon-bookmark (size color &optional key)
  "Render Saved Messages bookmark ribbon icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((6.0 4.0) (18.0 4.0) (18.0 20.5) (12.0 15.8) (6.0 20.5) (6.0 4.0))
         :stroke color :line-width 1.85)))

(defun egaf-telegram-ui--icon-sidebar (size color &optional key)
  "Render Right Info Pane split-sidebar icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline :points '((3.5 5.0) (20.5 5.0) (20.5 19.0) (3.5 19.0) (3.5 5.0))
         :stroke color :line-width 1.7)
   (list :line :x1 14.5 :y1 5.0 :x2 14.5 :y2 19.0 :stroke color :line-width 1.7)))

(defun egaf-telegram-ui--icon-more-vert (size color &optional key)
  "Render vertical 3-dots (`⋮') Chat Menu icon matching Telegram Desktop."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :circle :cx 12.0 :cy 5.5 :r 1.4 :stroke color :line-width 1.8)
   (list :circle :cx 12.0 :cy 12.0 :r 1.4 :stroke color :line-width 1.8)
   (list :circle :cx 12.0 :cy 18.5 :r 1.4 :stroke color :line-width 1.8)))

(defun egaf-telegram-ui--icon-smile (size color &optional key)
  "Render Emoji smiley icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :circle :cx 12.0 :cy 12.0 :r 8.8 :stroke color :line-width 1.7)
   (list :circle :cx 9.0 :cy 10.0 :r 1.1 :stroke color :line-width 1.6)
   (list :circle :cx 15.0 :cy 10.0 :r 1.1 :stroke color :line-width 1.6)
   (list :polyline :points '((8.4 14.4) (10.5 16.2) (13.5 16.2) (15.6 14.4))
         :stroke color :line-width 1.65)))

(defun egaf-telegram-ui--icon-reply (size color &optional key)
  "Render Reply curved arrow icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline :points '((9.5 6.0) (4.0 11.5) (9.5 17.0))
         :stroke color :line-width 1.85)
   (list :polyline :points '((4.5 11.5) (15.5 11.5) (19.0 14.5) (19.0 18.0))
         :stroke color :line-width 1.85)))

(defun egaf-telegram-ui--icon-forward (size color &optional key)
  "Render solid filled Forward curved arrow icon of SIZE and COLOR."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :triangle :p0 '(13.2 5.0) :p1 '(21.2 11.5) :p2 '(13.2 18.0) :fill color)
   (list :polyline :points '((14.2 11.5) (8.5 11.5) (5.2 14.2) (4.2 18.2))
         :stroke color :line-width 2.4)))

(defun egaf-telegram-ui--icon-eye (size color &optional key)
  "Render monochrome channel view counter eye icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline :points '((2.5 12.0) (7.5 7.0) (12.0 6.2) (16.5 7.0) (21.5 12.0)
                             (16.5 17.0) (12.0 17.8) (7.5 17.0) (2.5 12.0))
         :stroke color :line-width 1.7)
   (list :circle :cx 12.0 :cy 12.0 :r 2.6 :stroke color :line-width 1.7)))

(defun egaf-telegram-ui--icon-moon (size color &optional key)
  "Render clean crescent moon icon for Night Mode."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((15.5 3.6) (11.8 4.4) (8.6 6.8) (6.8 10.2) (6.8 14.0)
                   (8.6 17.4) (11.8 19.8) (15.6 20.4) (19.0 19.2) (20.6 17.4)
                   (17.8 17.8) (14.8 16.8) (12.8 14.6) (12.0 11.6) (12.8 8.4)
                   (15.0 5.6) (15.5 3.6))
         :stroke color :line-width 1.75)))

(defun egaf-telegram-ui--icon-phone (size color &optional key)
  "Render clean telephone receiver icon for Calls."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline
         :points '((6.6 4.2) (9.6 4.2) (11.0 8.2) (9.0 9.8) (10.8 12.8)
                   (13.8 14.8) (15.6 12.8) (19.8 14.4) (19.8 17.6)
                   (17.8 19.6) (13.8 19.2) (9.6 16.6) (6.8 13.4) (4.8 9.2)
                   (4.6 6.0) (6.6 4.2))
         :stroke color :line-width 1.75)))

(defun egaf-telegram-ui--icon-rotate (size color &optional key)
  "Render 90-degree clockwise rotation icon for Fullscreen Media Viewer."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :arc :cx 12.0 :cy 12.5 :r 7.2 :start 210.0 :sweep 270.0 :stroke color :line-width 1.8)
   (list :polyline :points '((15.6 4.2) (19.4 6.2) (17.2 10.0)) :stroke color :line-width 1.8)))

(defun egaf-telegram-ui--icon-expand (size color &optional key)
  "Render fullscreen frame corners icon."
  (egaf-vector
   :key key :width (float size) :height (float size) :view-box '(0 0 24 24)
   (list :polyline :points '((4.0 9.0) (4.0 4.0) (9.0 4.0)) :stroke color :line-width 1.8)
   (list :polyline :points '((15.0 4.0) (20.0 4.0) (20.0 9.0)) :stroke color :line-width 1.8)
   (list :polyline :points '((20.0 15.0) (20.0 20.0) (15.0 20.0)) :stroke color :line-width 1.8)
   (list :polyline :points '((9.0 20.0) (4.0 20.0) (4.0 15.0)) :stroke color :line-width 1.8)))

;;;; Avatar Disc & Thumbnail vs Full-Res Image Resolvers

(defun egaf-telegram-ui--avatar (peer-id title avatar-path size st
                                         &optional is-saved is-online on-click key)
  "Render circular Telegram avatar of SIZE with initials & online dot."
  (let* ((sz (float size))
         (has-img (egaf-telegram-api-file-exists-p avatar-path))
         (pcol (if is-saved "#3390EC" (egaf-telegram-api-peer-color peer-id)))
         (initials (egaf-telegram-api-initials title))
         (dot-sz (max 10.0 (round (* sz 0.24)))))
    (egaf-zstack
     :key key :width sz :height sz :flex-shrink 0.0
     :cursor (when (functionp on-click) 'hand)
     :on-click on-click
     (cond
      (is-saved
       (egaf-box :width sz :height sz :radius 999.0
                 :bg pcol :align 'center :justify 'center
         (egaf-telegram-ui--icon-bookmark (* sz 0.46) "#FFFFFF")))
      (has-img
       (egaf-ui-avatar avatar-path :size sz :radius 999.0
                       :fallback-text initials :bg pcol :fg "#FFFFFF" :style st))
      (t
       (egaf-box :width sz :height sz :radius 999.0
                 :bg pcol :align 'center :justify 'center
         (egaf-text initials
                    :size (max 11.0 (* sz 0.36))
                    :weight 'bold :color "#FFFFFF"
                    :align 'center :valign 'middle :ellipsis nil))))
     (when (and is-online (not is-saved))
       (egaf-box :position 'absolute
                 :left (- sz dot-sz) :top (- sz dot-sz)
                 :width dot-sz :height dot-sz :radius 999.0
                 :bg "#3B82F6"
                 :border (egaf-style-get st :bg) :border-width 2.0)))))

(defun egaf-telegram-ui--item-thumb-path (item)
  "Return lightweight thumbnail path FIRST for chat bubbles and grids."
  (let ((tobj (plist-get item :thumb))
        (fobj (plist-get item :file)))
    (or (and (consp tobj)
             (egaf-telegram-api-file-exists-p (plist-get tobj :path))
             (plist-get tobj :path))
        (and (consp fobj)
             (egaf-telegram-api-file-exists-p (plist-get fobj :path))
             (plist-get fobj :path)))))

(defun egaf-telegram-ui--item-full-path (item)
  "Return full-resolution file path FIRST for Gallery, else `:thumb'."
  (let ((fobj (plist-get item :file))
        (tobj (plist-get item :thumb)))
    (or (and (consp fobj)
             (egaf-telegram-api-file-exists-p (plist-get fobj :path))
             (plist-get fobj :path))
        (and (consp tobj)
             (egaf-telegram-api-file-exists-p (plist-get tobj :path))
             (plist-get tobj :path)))))

(defun egaf-telegram-ui--item-dl-progress (item)
  "Return `(DOWNLOADING-P COMPLETED-P PCT SIZE-BYTES)' for media ITEM."
  (let* ((fobj (plist-get item :file))
         (dl-p (and (consp fobj) (egaf-telegram-api--json-bool (plist-get fobj :downloading))))
         (done-p (and (consp fobj) (egaf-telegram-api--json-bool (plist-get fobj :completed))))
         (sz (or (and (consp fobj) (plist-get fobj :size)) 0))
         (got (or (and (consp fobj) (plist-get fobj :downloaded)) 0))
         (pct (cond (done-p 1.0)
                    ((and (> sz 0) (> got 0)) (min 0.99 (/ (float got) (float sz))))
                    (dl-p 0.08)
                    (t 0.0))))
    (list dl-p done-p pct sz got)))

;;;; Composer Override Keymap (`RET' Send vs `S-RET'/`C-j' Newline + `C-c C-v' Paste)

(defun egaf-telegram-ui--composer-override-keymap (app)
  "Build buffer-safe override keymap for multiline composer on APP."
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "RET")
                (lambda ()
                  (interactive)
                  (when (egaf-live-p app)
                    (if (eq (egaf-untracked (egaf-get app :ret-behavior)) 'newline)
                        (egaf-editable-type app 'tg-composer-input "\n")
                      (egaf-telegram-api-send-or-commit
                       (egaf-untracked (egaf-get app :client)) app)))))
    (define-key km (kbd "<return>")
                (lambda ()
                  (interactive)
                  (when (egaf-live-p app)
                    (if (eq (egaf-untracked (egaf-get app :ret-behavior)) 'newline)
                        (egaf-editable-type app 'tg-composer-input "\n")
                      (egaf-telegram-api-send-or-commit
                       (egaf-untracked (egaf-get app :client)) app)))))
    (dolist (nl-key '("S-RET" "<S-return>" "C-j" "M-RET" "<M-return>"))
      (define-key km (kbd nl-key)
                  (lambda ()
                    (interactive)
                    (when (egaf-live-p app)
                      (egaf-editable-type app 'tg-composer-input "\n")))))
    (dolist (sub-key '("C-c C-c" "<C-return>" "C-RET"))
      (define-key km (kbd sub-key)
                  (lambda ()
                    (interactive)
                    (when (egaf-live-p app)
                      (egaf-telegram-api-send-or-commit
                       (egaf-untracked (egaf-get app :client)) app)))))
    (define-key km (kbd "C-c C-v")
                (lambda ()
                  (interactive)
                  (when (egaf-live-p app)
                    (egaf-telegram-api-paste-clipboard-image
                     (egaf-untracked (egaf-get app :client)) app))))
    km))

;;;; Left Folder Rail Component & Navigation Drawer

(defun egaf-telegram-ui--rail-bg (app st)
  "Return Left Folder Rail background color."
  (pcase (egaf-get app :theme 'emacs)
    ('tg-night "#16181C")
    ('tg-day   "#EFF2F7")
    (_         (egaf-telegram-ui--canvas-bg app st))))

(defun egaf-telegram-ui--rail-fg (app st active-p)
  "Return Left Folder Rail icon/label color for ACTIVE-P state."
  (if active-p
      (egaf-telegram-ui--accent-col app st)
    (egaf-telegram-ui--muted-col app st)))

(defun egaf-telegram-ui--rail-item (_app st id label spec active-spec badge icon-node on-click fg)
  "Render one `62px' vertical folder button in the Left Folder Rail."
  (let ((pill-bg (when (equal spec active-spec)
                   (egaf-color-alpha (egaf-style-get st :accent) 0.18)))
        (active-p (equal spec active-spec)))
    (egaf-zstack
     :key (format "rail-%s" spec) :id id
     :width 'fill :height 56.0 :padding '(4 4)
     :align 'center :justify 'center :cursor 'hand
     :hover (list :bg (egaf-color-alpha "#FFFFFF" 0.05))
     :on-click on-click
     (when active-p
       (egaf-box :position 'absolute :left 0.0 :top 12.0
                 :width 3.0 :height 32.0 :radius 2.0
                 :bg (egaf-style-get st :accent)))
     (egaf-vstack :width 'fill :gap 3.0 :align 'center :justify 'center
       (egaf-box :width 38.0 :height 26.0 :radius 8.0
                 :bg pill-bg :align 'center :justify 'center
         icon-node)
       (egaf-text label :size 10.0 :weight (if active-p 'bold 'medium)
                  :color fg :align 'center :max-lines 1 :ellipsis t))
     (when (and (integerp badge) (> badge 0))
       (egaf-box :position 'absolute :left 35.0 :top 3.0
                 :min-width 17.0 :height 15.0 :padding '(0 4) :radius 999.0
                 :bg (egaf-style-get st :accent)
                 :align 'center :justify 'center
         (egaf-text (if (> badge 99) "99+" (number-to-string badge))
                    :size 9.0 :weight 'bold :font "tabular"
                    :color "#FFFFFF" :ellipsis nil))))))

(defun egaf-telegram-ui--open-main-menu (app _ev)
  "Slide open the full-height Left Telegram Navigation Sidebar Drawer."
  (egaf-set app :nav-drawer-open
            (not (egaf-untracked (egaf-get app :nav-drawer-open)))))

(egaf-defcomponent egaf-telegram-ui--folder-rail-comp (&key st)
  "Isolated 62px Left Chat Folders Rail component."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (cur-spec (or (egaf-get app :active-folder) "main"))
         (folders (egaf-get app :folders))
         (main-u (or (egaf-get app :main-unread) 0))
         (arch-u (or (egaf-get app :archived-unread) 0))
         (arch-t (or (egaf-get app :archived-total) 0))
         (rbg (egaf-telegram-ui--rail-bg app st)))
    (egaf-vstack
     :key 'tg-folder-rail :id 'tg-folder-rail
     :width 62.0 :height 'fill :flex-shrink 0.0
     :bg rbg
     :border-right (egaf-style-get st :border) :border-width 1.0
     (egaf-box :id 'tg-btn-menu :width 'fill :height 56.0
               :align 'center :justify 'center :cursor 'hand
               :tooltip "Open Telegram Menu"
               :hover (list :bg (egaf-color-alpha "#FFFFFF" 0.08))
               :on-click (lambda (ev) (egaf-telegram-ui--open-main-menu app ev))
       (egaf-icon 'menu :size 18.0 :color (egaf-telegram-ui--rail-fg app st nil)))
     (egaf-scroll :scroll-id 'tg-rail-scroll :flex 1.0 :width 'fill
       (egaf-vstack :width 'fill :gap 2.0
         (egaf-telegram-ui--rail-item
          app st 'tg-folder-main "All Chats" "main" cur-spec main-u
          (egaf-telegram-ui--icon-plane 17.0 (egaf-telegram-ui--rail-fg app st (equal cur-spec "main")))
          (lambda (_e) (egaf-telegram-api-load-chats cl app "main"))
          (egaf-telegram-ui--rail-fg app st (equal cur-spec "main")))
         (egaf-telegram-ui--rail-item
          app st 'tg-folder-unread "Unread" "unread" cur-spec nil
          (egaf-icon 'radio :size 16.0 :color (egaf-telegram-ui--rail-fg app st (equal cur-spec "unread")))
          (lambda (_e) (egaf-telegram-api-load-chats cl app "unread"))
          (egaf-telegram-ui--rail-fg app st (equal cur-spec "unread")))
         (cl-loop
          for f in folders
          for fid = (plist-get f :id)
          for fspec = (format "folder:%s" fid)
          for ftitle = (or (plist-get f :title) "Folder")
          for funread = (or (plist-get f :unread_count) 0)
          collect
          (let ((spec fspec)
                (act-fg (egaf-telegram-ui--rail-fg app st (equal cur-spec fspec))))
            (egaf-telegram-ui--rail-item
             app st (intern (format "tg-folder-%s" fid))
             ftitle spec cur-spec funread
             (egaf-telegram-ui--icon-folder 17.0 act-fg)
             (lambda (_e) (egaf-telegram-api-load-chats cl app spec))
             act-fg)))
         (when (> arch-t 0)
           (let ((afg (egaf-telegram-ui--rail-fg app st (equal cur-spec "archive"))))
             (egaf-telegram-ui--rail-item
              app st 'tg-folder-archive "Archived" "archive" cur-spec arch-u
              (egaf-icon 'list :size 16.0 :color afg)
              (lambda (_e) (egaf-telegram-api-load-chats cl app "archive"))
              afg)))))
     (egaf-vstack :width 'fill :padding '(6 0) :gap 4.0 :align 'center
       (egaf-box :id 'tg-btn-saved :width 42.0 :height 36.0 :radius 8.0
                 :align 'center :justify 'center :cursor 'hand
                 :tooltip "Saved Messages"
                 :hover (list :bg (egaf-color-alpha "#FFFFFF" 0.08))
                 :on-click (lambda (_e)
                             (let* ((me (egaf-untracked (egaf-get app :me)))
                                    (sc (or (cl-find-if (lambda (c)
                                                          (egaf-telegram-api--json-bool (plist-get c :is_saved)))
                                                        (egaf-untracked (egaf-get app :chats)))
                                            (and me (list :id (plist-get me :id))))))
                               (when (and sc (plist-get sc :id))
                                 (egaf-telegram-api-select-chat cl app (plist-get sc :id)))))
         (egaf-telegram-ui--icon-bookmark 16.5 (egaf-telegram-ui--rail-fg app st nil)))
       (egaf-box :id 'tg-rail-theme :width 42.0 :height 34.0 :radius 8.0
                 :align 'center :justify 'center :cursor 'hand
                 :tooltip "Switch Theme: Emacs / Night / Day (t)"
                 :hover (list :bg (egaf-color-alpha "#FFFFFF" 0.08))
                 :on-click (lambda (_e) (egaf-telegram-ui-cycle-theme app))
         (egaf-icon 'sliders :size 15.0 :color (egaf-telegram-ui--rail-fg app st nil)))))))

;;;; Isolated Virtualized `68px` Chat List Sidebar Component

(defun egaf-telegram-ui--chat-context-menu (app ev chat)
  "Open right-click context menu on CHAT at pointer event EV."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (cid (plist-get chat :id))
         (kind (or (plist-get chat :kind) "private"))
         (pinned (egaf-telegram-api--json-bool (plist-get chat :is_pinned)))
         (muted (egaf-telegram-api--json-bool (plist-get chat :is_muted)))
         (archived (egaf-telegram-api--json-bool (plist-get chat :is_archived)))
         (unread (or (plist-get chat :unread_count) 0))
         (marked-u (egaf-telegram-api--json-bool (plist-get chat :is_marked_unread)))
         (spec (or (egaf-untracked (egaf-get app :active-folder)) "main")))
    (egaf-ui-popup-menu
     app ev
     (delq
      nil
      (list
       (list (if pinned "Unpin from Top" "Pin to Top")
             (lambda ()
               (egaf-telegram-api-call
                cl "toggle_pin_chat"
                (list :chat_id cid :is_pinned (if pinned :false t) :list_spec spec)
                (lambda (ok data _e)
                  (when ok (egaf-telegram-api--apply-chats-snapshot app data)))))
             :icon 'star)
       (if (or (> unread 0) marked-u)
           (list "Mark as Read"
                 (lambda ()
                   (egaf-telegram-api-call
                    cl "mark_read" (list :chat_id cid)
                    (lambda (_ok _d _e)
                      (egaf-telegram-api-load-chats cl app spec))))
                 :icon 'check)
         (list "Mark as Unread"
               (lambda ()
                 (egaf-telegram-api-call
                  cl "toggle_chat_unread" (list :chat_id cid :is_marked_unread t)
                  (lambda (_ok _d _e)
                    (egaf-telegram-api-load-chats cl app spec))))
               :icon 'radio))
       (list (if muted "Unmute Notifications" "Mute Notifications")
             (lambda ()
               (egaf-telegram-api-call
                cl "toggle_mute_chat"
                (list :chat_id cid :mute (if muted :false t))
                (lambda (_ok _d _e)
                  (egaf-telegram-api-load-chats cl app spec))))
             :icon (if muted 'volume 'volume-mute))
       (list (if archived "Unarchive Chat" "Archive Chat")
             (lambda ()
               (egaf-telegram-api-call
                cl "toggle_archive_chat"
                (list :chat_id cid :archive (if archived :false t))
                (lambda (ok data _e)
                  (when ok (egaf-telegram-api--apply-chats-snapshot app data)))))
             :icon 'list)
       'separator
       (list "Clear Chat History…"
             (lambda ()
               (egaf-ui-confirm
                app :title (format "Clear history in %s?" (or (plist-get chat :title) "chat"))
                :subtitle "Messages will be cleared from your local history."
                :confirm-label "Clear History" :danger t
                :on-confirm (lambda () (egaf-telegram-api-clear-history cl app cid))))
             :icon 'trash)
       (when (member kind '("group" "supergroup" "channel"))
         (list (if (equal kind "channel") "Leave Channel…" "Leave Group…")
               (lambda ()
                 (egaf-ui-confirm
                  app :title (format "Leave %s?" (or (plist-get chat :title) "chat"))
                  :subtitle "You can rejoin later if the group or channel is public."
                  :confirm-label "Leave" :danger t
                  :on-confirm (lambda () (egaf-telegram-api-leave-chat cl app cid))))
               :icon 'close :danger t)))))))

(defun egaf-telegram-ui--peer-type-icon (kind fg cid)
  "Render 13px monochrome peer silhouette icon matching `Telegram.app'."
  (pcase kind
    ((or "group" "supergroup")
     (egaf-telegram-ui--icon-users 13.5 fg (format "ptic-%s" cid)))
    ("channel"
     (egaf-telegram-ui--icon-megaphone 13.5 fg (format "ptic-%s" cid)))
    ("bot"
     (egaf-telegram-ui--icon-bot 13.5 fg (format "ptic-%s" cid)))
    (_ nil)))

(defun egaf-telegram-ui--render-chat-row (app st chat active-cid)
  "Render one `68px' borderless Telegram chat row with refined tonal highlight."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (cid (plist-get chat :id))
         (sel-p (and active-cid (eql cid active-cid)))
         (dark-p (egaf-telegram-ui--dark-p app st))
         (sel-dark-p (and sel-p dark-p))
         (act-bg (egaf-telegram-ui--active-row-bg app st))
         (row-bg (when sel-p act-bg))
         (ac (egaf-telegram-ui--accent-col app st))
         (fg-base (egaf-telegram-ui--text-col app st))
         (fg-title (cond (sel-dark-p "#F8FAFC")
                         (sel-p "#0F172A")
                         (t fg-base)))
         (fg-sender (cond (sel-dark-p "#E2E8F0")
                          (sel-p "#1E293B")
                          (dark-p "#DCE1E8")
                          (t "#334155")))
         (fg-sub (cond (sel-dark-p "#B8C7D9")
                       (sel-p "#4A5C70")
                       (t (egaf-telegram-ui--muted-col app st))))
         (title (or (plist-get chat :title) "Chat"))
         (kind (or (plist-get chat :kind) "private"))
         (is-saved (egaf-telegram-api--json-bool (plist-get chat :is_saved)))
         (is-online (egaf-telegram-api--json-bool (plist-get chat :is_online)))
         (is-verified (egaf-telegram-api--json-bool (plist-get chat :is_verified)))
         (is-muted (egaf-telegram-api--json-bool (plist-get chat :is_muted)))
         (is-pinned (egaf-telegram-api--json-bool (plist-get chat :is_pinned)))
         (marked-u (egaf-telegram-api--json-bool (plist-get chat :is_marked_unread)))
         (unread (or (plist-get chat :unread_count) 0))
         (mentions (or (plist-get chat :unread_mentions) 0))
         (ureact (or (plist-get chat :unread_reactions) 0))
         (typing (or (plist-get chat :typing) ""))
         (draft (or (plist-get chat :draft) ""))
         (sender (or (plist-get chat :last_sender) ""))
         (preview (or (plist-get chat :last_preview) ""))
         (thumbs (cl-remove-if-not #'egaf-telegram-api-file-exists-p
                                   (plist-get chat :last_thumbs)))
         (fwd-p (egaf-telegram-api--json-bool (plist-get chat :last_forwarded)))
         (ts (egaf-telegram-api-format-chat-time (plist-get chat :last_date)))
         (last-out (egaf-telegram-api--json-bool (plist-get chat :last_outgoing)))
         (delivery (or (plist-get chat :last_delivery) ""))
         (peer-ic (egaf-telegram-ui--peer-type-icon kind fg-title cid)))
    (egaf-hstack
     :key (format "chat-%s" cid)
     :id (intern (format "tg-chat-%s" cid))
     :width 'fill :height 68.0 :padding '(9 12) :gap 12.0
     :align 'center :overflow 'hidden
     :bg row-bg
     :cursor 'hand
     :hover (unless sel-p (list :bg (egaf-telegram-ui--hover-bg app st)))
     :active (list :bg (if sel-p act-bg (egaf-color-alpha ac 0.14)))
     :on-click (lambda (_e) (egaf-telegram-api-select-chat cl app cid))
     :on-context-menu (lambda (ev) (egaf-telegram-ui--chat-context-menu app ev chat))
     (egaf-telegram-ui--avatar
      cid title (plist-get chat :avatar) 48.0 st is-saved is-online nil
      (format "av-c-%s" cid))
     (egaf-vstack :flex 1.0 :gap 5.0 :overflow 'hidden
       (egaf-hstack :width 'fill :gap 6.0 :align 'center :justify 'between :overflow 'hidden
         (egaf-hstack :flex 1.0 :gap 5.0 :align 'center :overflow 'hidden
           (when peer-ic
             (egaf-box :flex-shrink 0.0 :align 'center :justify 'center peer-ic))
           (egaf-text title :size 13.8 :weight 'semibold
                      :color fg-title :max-lines 1 :ellipsis t)
           (when is-verified
             (egaf-box :width 15.0 :height 15.0 :radius 999.0 :flex-shrink 0.0
                       :bg ac :align 'center :justify 'center
               (egaf-icon 'check :size 9.5 :color "#FFFFFF"))))
         (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
           (when (and last-out (member delivery '("sent" "read")))
             (egaf-telegram-ui--icon-checks
              delivery
              (if sel-dark-p "#8CC8FF" ac)
              (format "chk-c-%s" cid)))
           (unless (string-empty-p ts)
             (egaf-text ts :size 11.5 :font "tabular"
                        :color fg-sub :ellipsis nil))))
       (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
         (cond
          ((not (string-empty-p typing))
           (egaf-text typing :flex 1.0 :size 12.5 :weight 'medium
                      :color ac :max-lines 1 :ellipsis t))
          ((not (string-empty-p draft))
           (egaf-hstack :flex 1.0 :gap 4.0 :align 'center :overflow 'hidden
             (egaf-text "Draft:" :size 12.5 :weight 'semibold :flex-shrink 0.0
                        :color (egaf-style-get st :danger) :ellipsis nil)
             (egaf-text draft :flex 1.0 :size 12.5 :color fg-sub
                        :max-lines 1 :ellipsis t)))
          (t
           (egaf-hstack :flex 1.0 :gap 4.5 :align 'center :overflow 'hidden
             (when (not (string-empty-p sender))
               (egaf-text (concat sender ":") :size 12.5 :weight 'medium
                          :flex-shrink 0.0 :color fg-sender :ellipsis nil))
             (when fwd-p
               (egaf-box :flex-shrink 0.0 :align 'center :justify 'center
                 (egaf-telegram-ui--icon-forward 12.0 fg-sub (format "fw-c-%s" cid))))
             (when thumbs
               (egaf-hstack :gap 2.5 :align 'center :flex-shrink 0.0
                 (cl-loop for tp in thumbs
                          for tidx from 0
                          collect (egaf-image tp
                                              :key (format "cth-%s-%d" cid tidx)
                                              :width 16.0 :height 16.0
                                              :radius 3.0 :fit 'cover))))
             (egaf-text (if (string-empty-p preview) "No messages" preview)
                        :flex 1.0 :size 12.5 :color fg-sub
                        :max-lines 1 :ellipsis t))))
         (when (> ureact 0)
           (egaf-box :width 19.0 :height 19.0 :radius 999.0 :flex-shrink 0.0
                     :bg (egaf-color-alpha (egaf-style-get st :danger) 0.16)
                     :align 'center :justify 'center
             (egaf-text "♥" :size 10.5
                        :color (egaf-style-get st :danger) :ellipsis nil)))
         (when (> mentions 0)
           (egaf-box :width 19.0 :height 19.0 :radius 999.0 :flex-shrink 0.0
                     :bg ac :align 'center :justify 'center
             (egaf-text "@" :size 10.5 :weight 'bold :color "#FFFFFF" :ellipsis nil)))
         (cond
          ((> unread 0)
           (egaf-box :min-width 20.0 :height 20.0 :padding '(0 6) :radius 999.0
                     :flex-shrink 0.0 :align 'center :justify 'center
                     :bg (if is-muted
                             (if dark-p "#424852" "#9EA8B6")
                           ac)
             (egaf-text (if (> unread 999) "999+" (number-to-string unread))
                        :size 11.0 :weight 'bold :font "tabular"
                        :color "#FFFFFF" :ellipsis nil)))
          (marked-u
           (egaf-box :width 12.0 :height 12.0 :radius 999.0 :flex-shrink 0.0 :bg ac))
          (is-pinned
           (egaf-box :flex-shrink 0.0 :align 'center :justify 'center
             (egaf-telegram-ui--icon-pin 14.0 fg-sub (format "pin-c-%s" cid))))))))))

(defun egaf-telegram-ui--render-compact-folder-strip (app st)
  "Render horizontal folder tabs when user has custom folders on medium view."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (cur-spec (or (egaf-get app :active-folder) "main"))
         (folders (egaf-get app :folders))
         (main-u (or (egaf-get app :main-unread) 0))
         (arch-t (or (egaf-get app :archived-total) 0)))
    (egaf-hstack
     :key 'tg-compact-folders :id 'tg-compact-folders
     :width 'fill :padding '(6 10) :gap 6.0 :wrap t :align 'center
     :border-bottom (egaf-style-get st :border-subtle) :border-width 1.0
     (egaf-ui-button "All" :id 'tg-cf-main :size 'xs
                     :variant (if (equal cur-spec "main") 'secondary 'ghost)
                     :active (equal cur-spec "main")
                     :badge (when (> main-u 0) main-u)
                     :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app "main")))
     (egaf-ui-button "Unread" :id 'tg-cf-unread :size 'xs
                     :variant (if (equal cur-spec "unread") 'secondary 'ghost)
                     :active (equal cur-spec "unread")
                     :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app "unread")))
     (cl-loop
      for f in folders
      for fid = (plist-get f :id)
      for fspec = (format "folder:%s" fid)
      for ftitle = (or (plist-get f :title) "Folder")
      for funread = (or (plist-get f :unread_count) 0)
      collect
      (let ((spec fspec))
        (egaf-ui-button ftitle
                        :id (intern (format "tg-cf-%s" fid))
                        :size 'xs
                        :variant (if (equal cur-spec spec) 'secondary 'ghost)
                        :active (equal cur-spec spec)
                        :badge (when (> funread 0) funread)
                        :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app spec)))))
     (when (> arch-t 0)
       (egaf-ui-button "Archived" :id 'tg-cf-archive :size 'xs
                       :variant (if (equal cur-spec "archive") 'secondary 'ghost)
                       :active (equal cur-spec "archive")
                       :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app "archive")))))))

(defun egaf-telegram-ui--render-search-pill (app st cl &optional has-q-override)
  "Render clean borderless 36px Pill Search input matching `Telegram.app'."
  (let* ((has-q (if has-q-override
                     (eq has-q-override :yes)
                   (not (string-empty-p (string-trim (or (egaf-get app :chat-search) ""))))))
         (sview (egaf-get app :sidebar-view 'chats))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (ac (egaf-telegram-ui--accent-col app st)))
    (egaf-hstack
     :id 'tg-chat-search-bar
     :flex 1.0 :height 36.0 :padding '(0 8 0 14) :gap 6.0 :radius 18.0
     :align 'center :overflow 'hidden
     :bg (egaf-telegram-ui--search-bg app st)
     (egaf-editable
      :key 'tg-chat-search-ed
      :id 'tg-chat-search
      :flex 1.0 :min-width 0.0 :height 30.0 :padding '(0 2)
      :no-focus-ring t
      :bind (egaf-bind app :chat-search)
      :placeholder "Search"
      :size 13.0 :color fg
      :placeholder-color muted
      :caret-color ac
      :on-focus (lambda ()
                  (when (eq (egaf-untracked (egaf-get app :sidebar-view)) 'chats)
                    (egaf-set app :sidebar-view 'search)))
      :on-change (lambda (txt)
                   (egaf-set app :sidebar-view
                             (if (string-empty-p (string-trim txt)) 'chats 'search))
                   (egaf-telegram-api-search-chats cl app txt)))
     (if (or has-q (eq sview 'search))
         (egaf-box :id 'tg-chat-search-clear
                   :width 22.0 :height 22.0 :radius 999.0 :flex-shrink 0.0
                   :align 'center :justify 'center :cursor 'hand
                   :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-batch
                                 (egaf-set app :chat-search "")
                                 (egaf-set app :global-msg-hits nil)
                                 (egaf-set app :sidebar-view 'chats))
                               (egaf-telegram-api-load-chats cl app))
           (egaf-icon 'close :size 11.0 :color muted))
       (egaf-box :id 'tg-btn-new-compose
                 :width 24.0 :height 24.0 :radius 999.0 :flex-shrink 0.0
                 :align 'center :justify 'center :cursor 'hand
                 :tooltip "New Group / Channel / Join / Contacts"
                 :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                 :on-click
                 (lambda (ev)
                   (egaf-ui-popup-menu
                    app ev
                    (list
                     (list "New Group"
                           (lambda ()
                             (egaf-set app :create-chat-title "")
                             (egaf-set app :create-chat-kind 'group))
                           :icon 'plus)
                     (list "New Channel"
                           (lambda ()
                             (egaf-set app :create-chat-title "")
                             (egaf-set app :create-chat-kind 'channel))
                           :icon 'sparkles)
                     (list "Join by Invite Link / @username…"
                           (lambda ()
                             (egaf-set app :join-target "")
                             (egaf-set app :join-modal-open t))
                           :icon 'arrow-right)
                     (list "Contacts"
                           (lambda () (egaf-telegram-api-load-contacts cl app))
                           :icon 'user))))
         (egaf-telegram-ui--icon-story-plus 18.5 muted 'tg-story-ic))))))

(defun egaf-telegram-ui--render-sidebar-search (app st cl chats active-cid)
  "Render Telegram Global Search Mode (Quick Peers + Scope Tabs + Messages)."
  (let* ((scope (or (egaf-get app :search-scope) 'chats))
         (ghits (egaf-get app :global-msg-hits))
         (top-peers (seq-take chats 5))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (ac (egaf-telegram-ui--accent-col app st)))
    (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
      (egaf-hstack :width 'fill :height 36.0 :padding '(0 10) :gap 6.0 :align 'center
                   :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
        (mapcar
         (lambda (pair)
           (let* ((sc (car pair))
                  (lbl (cdr pair))
                  (act (eq scope sc)))
             (egaf-box
              :key (format "ssc-%s" sc)
              :id (intern (format "tg-search-scope-%s" sc))
              :height 26.0 :padding '(0 9) :radius 999.0 :cursor 'hand
              :bg (when act (egaf-color-alpha ac 0.18))
              :align 'center :justify 'center
              :on-click (lambda (_e) (egaf-set app :search-scope sc))
              (egaf-text lbl :size 12.0 :weight (if act 'bold 'medium)
                         :color (if act ac muted) :ellipsis nil))))
         '((chats . "Chats")
           (messages . "Messages")
           (channels . "Channels")
           (groups . "Groups")
           (bots . "Bots"))))
      (egaf-scroll :scroll-id 'tg-search-res-scroll :flex 1.0 :width 'fill
        (egaf-vstack :width 'fill :padding '(6 0)
          (when (and (eq scope 'chats) top-peers)
            (egaf-hstack :width 'fill :padding '(6 12 10 12) :gap 10.0 :justify 'between
                         :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
              (mapcar
               (lambda (p)
                 (let ((pcid (plist-get p :id))
                       (pt (or (plist-get p :title) "Peer")))
                   (egaf-vstack
                    :key (format "qp-%s" pcid)
                    :width 54.0 :gap 4.0 :align 'center :cursor 'hand
                    :on-click (lambda (_e)
                                (egaf-set app :sidebar-view 'chats)
                                (egaf-telegram-api-select-chat cl app pcid))
                    (egaf-telegram-ui--avatar
                     pcid pt (plist-get p :avatar) 40.0 st
                     (egaf-telegram-api--json-bool (plist-get p :is_saved))
                     (egaf-telegram-api--json-bool (plist-get p :is_online)))
                    (egaf-text pt :width 54.0 :size 10.5 :color fg
                               :align 'center :max-lines 1 :ellipsis t))))
               top-peers)))
          (unless (eq scope 'messages)
            (let ((fchats
                   (cl-remove-if-not
                    (lambda (c)
                      (let ((k (plist-get c :kind)))
                        (pcase scope
                          ('channels (equal k "channel"))
                          ('groups (member k '("group" "supergroup")))
                          ('bots (equal k "bot"))
                          (_ t))))
                    chats)))
              (when fchats
                (egaf-vstack :width 'fill
                  (egaf-box :width 'fill :padding '(6 14 4 14)
                    (egaf-text "CHATS & CONTACTS" :size 10.5 :weight 'bold :color muted))
                  (mapcar (lambda (ch)
                            (egaf-telegram-ui--render-chat-row app st ch active-cid))
                          (seq-take fchats 18))))))
          (when (and ghits (memq scope '(chats messages)))
            (egaf-vstack :width 'fill
              (egaf-box :width 'fill :padding '(10 14 4 14)
                (egaf-text (format "GLOBAL MESSAGES (%d)" (length ghits))
                           :size 10.5 :weight 'bold :color muted))
              (mapcar
               (lambda (m)
                 (let ((mcid (plist-get m :chat_id))
                       (mmid (plist-get m :id))
                       (ctitle (or (plist-get m :chat_title) "Chat")))
                   (egaf-hstack
                    :key (format "gm-%s-%s" mcid mmid)
                    :width 'fill :height 64.0 :padding '(8 12) :gap 11.0 :align 'center
                    :cursor 'hand
                    :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                    :on-click (lambda (_e)
                                (egaf-set app :sidebar-view 'chats)
                                (egaf-telegram-api-select-chat cl app mcid)
                                (egaf-set app :selected-msg-id mmid))
                    (egaf-telegram-ui--avatar mcid ctitle (plist-get m :chat_avatar) 42.0 st)
                    (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
                      (egaf-hstack :width 'fill :justify 'between :align 'center
                        (egaf-text ctitle :size 13.5 :weight 'semibold :color fg
                                   :max-lines 1 :ellipsis t)
                        (egaf-text (egaf-telegram-api-format-chat-time (plist-get m :date))
                                   :size 11.0 :font "tabular" :color muted :ellipsis nil))
                      (egaf-text (or (plist-get m :preview) "")
                                 :size 12.0 :color muted :max-lines 1 :ellipsis t)))))
               ghits))))))))

(egaf-defcomponent egaf-telegram-ui--chat-list-comp (&key st width show-rail show-compact-folders)
  "Isolated `343px' Virtualized Chat List & Search Sidebar component."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (chats (egaf-get app :chats))
         (active-cid (egaf-get app :active-chat-id))
         (sview (or (egaf-get app :sidebar-view) 'chats))
         (cur-spec (or (egaf-get app :active-folder) "main"))
         (has-q-sig
          (egaf-use-computed
           :has-chat-q
           (lambda ()
             (not (string-empty-p
                   (string-trim (or (egaf-get app :chat-search) "")))))))
         (has-q (egaf-sig-get has-q-sig))
         (arch-t (or (egaf-get app :archived-total) 0))
         (arch-u (or (egaf-get app :archived-unread) 0))
         (in-sublist (member cur-spec '("archive" "unread" "personal" "groups" "channels" "bots")))
         (sbg (egaf-telegram-ui--sidebar-bg app st))
         (cbg (egaf-telegram-ui--chrome-bg app st))
         (bd (egaf-telegram-ui--border-col app st))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st)))
    (egaf-vstack
     :key 'tg-chat-list-pane :id 'tg-chat-list-pane
     :width width :height 'fill :flex-shrink 0.0
     :bg sbg
     :border-right (when (and (numberp width) (< width 420.0)) bd)
     :border-width (if (and (numberp width) (< width 420.0)) 1.0 0.0)
     (if in-sublist
         (egaf-hstack
          :width 'fill :height 56.0 :padding '(0 12) :gap 10.0 :align 'center
          :bg cbg :border-bottom bd :border-width 1.0
          (egaf-ui-icon-button
           'chevron-left :id 'tg-btn-sublist-back :size 34.0 :variant 'ghost
           :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app "main")))
          (egaf-text (pcase cur-spec
                       ("archive" "Archived chats")
                       ("unread" "Unread chats")
                       ("personal" "Personal chats")
                       ("groups" "Groups")
                       ("channels" "Channels")
                       ("bots" "Bots")
                       (_ "Chats"))
                     :flex 1.0 :size 14.5 :weight 'bold :color fg :ellipsis t))
       (egaf-hstack
        :width 'fill :height 56.0 :padding '(0 11 0 8) :gap 8.0 :align 'center
        :bg cbg :border-bottom bd :border-width 1.0
        (unless show-rail
          (egaf-box
           :id 'tg-btn-menu :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
           :align 'center :justify 'center :cursor 'hand
           :tooltip "Open Telegram Menu"
           :bg (when (egaf-get app :nav-drawer-open) (egaf-telegram-ui--hover-bg app st))
           :hover (list :bg (egaf-telegram-ui--hover-bg app st))
           :on-click (lambda (ev) (egaf-telegram-ui--open-main-menu app ev))
           (egaf-icon 'menu :size 18.0 :color muted)))
        (egaf-telegram-ui--render-search-pill app st cl (if has-q :yes :no))))
     (when (and show-compact-folders (eq sview 'chats))
       (egaf-telegram-ui--render-compact-folder-strip app st))
     (pcase sview
       ('search (egaf-telegram-ui--render-sidebar-search app st cl chats active-cid))
       (_
        (list
         (when (and (equal cur-spec "main") (> arch-t 0) (not has-q))
           (egaf-hstack
            :id 'tg-archived-banner :width 'fill :height 38.0 :padding '(0 14) :gap 10.0
            :align 'center :justify 'between :overflow 'hidden
            :cursor 'hand
            :hover (list :bg (egaf-telegram-ui--hover-bg app st))
            :on-click (lambda (_e) (egaf-telegram-api-load-chats cl app "archive"))
            (egaf-text "Archived chats" :size 13.8 :weight 'bold
                       :color fg :ellipsis t)
            (egaf-box :min-width 20.0 :height 20.0 :padding '(0 6) :radius 999.0
                      :flex-shrink 0.0 :align 'center :justify 'center
                      :bg (if (egaf-telegram-ui--dark-p app st) "#424852" "#9EA8B6")
              (egaf-text (number-to-string (if (> arch-u 0) arch-u arch-t))
                         :size 11.0 :weight 'bold :font "tabular"
                         :color "#FFFFFF" :ellipsis nil))))
         (if (null chats)
             (egaf-box :flex 1.0 :width 'fill :align 'center :justify 'center :padding 20.0
               (egaf-ui-empty-state
                (if (egaf-get app :loading) "Syncing Telegram…" "No chats found")
                :subtitle "Try another folder or clear the search query."
                :icon 'search :style st))
           (egaf-scroll
            :key 'tg-chat-scroll :id 'tg-chat-vlist :scroll-id 'tg-chat-scroll
            :dom (list :role 'collection
                       :collection 'chats
                       :title "Telegram Chats"
                       :items chats
                       :get-id (lambda (c i) (or (plist-get c :id) i))
                       :format-item (lambda (c idx)
                                      (egaf-telegram-dom-format-chat c idx active-cid))
                       :scroll-id 'tg-chat-scroll
                       :item-height 68.0
                       :editable nil
                       :on-activate (lambda (c _id _idx)
                                      (egaf-telegram-api-select-chat cl app (plist-get c :id))))
            :width 'fill :flex 1.0
            :bg sbg
            :border-width 0.0 :radius 0.0
            :virtual-items chats
            :item-height 68.0
            :overscan 5
            :render-item
            (lambda (ch _idx)
              (egaf-telegram-ui--render-chat-row app st ch active-cid))))))))))

;;;; Rich Formatted Text (Bold, Italic, Underline, Strike, Quote, Interactive Spoilers)

(defun egaf-telegram-ui--render-formatted-line (app st msg-id text line-start line-end
                                                    entities fg-color revealed-spoilers)
  "Render one line `[LINE-START..LINE-END)' of TEXT with ENTITIES."
  (let ((sub-line (substring text line-start line-end)))
    (if (string-empty-p sub-line)
        (egaf-box :width 'fill :height 6.0)
      (let ((relevant
             (cl-remove-if-not
              (lambda (ent)
                (and (< (or (plist-get ent :start) 0) line-end)
                     (> (or (plist-get ent :end) 0) line-start)))
              entities)))
        (if (null relevant)
            (egaf-text sub-line :width 'fill :size 13.5 :line-height 1.40
                       :color fg-color :wrap t)
          (let* ((pos line-start)
                 (spans nil)
                 (accent (egaf-style-get st :accent))
                 (mono (egaf-style-get st :font-mono))
                 (code-bg (egaf-color-alpha (egaf-style-get st :text) 0.10))
                 (has-quote (cl-some (lambda (e) (equal (plist-get e :kind) "quote")) relevant)))
            (dolist (ent relevant)
              (let ((s (max pos (min line-end (or (plist-get ent :start) 0))))
                    (e (max pos (min line-end (or (plist-get ent :end) 0))))
                    (kind (or (plist-get ent :kind) "plain"))
                    (extra (or (plist-get ent :extra) "")))
                (when (> e s)
                  (when (> s pos)
                    (push (substring text pos s) spans))
                  (let ((sub (substring text s e)))
                    (push
                     (pcase kind
                       ("bold"      (list :text sub :weight 'bold :color fg-color))
                       ("italic"    (list :text sub :italic t :color fg-color))
                       ("underline" (list :text sub :underline t :color fg-color))
                       ("strike"    (list :text sub :strike t :color fg-color))
                       ("code"
                        (list :text sub :font mono :size 12.8
                              :color (egaf-color-mix fg-color accent 0.72)))
                       ("pre"
                        (list :text sub :font mono :size 12.5
                              :color fg-color :bg code-bg
                              :padding '(2 6) :radius 4.0))
                       ("url"
                        (let ((url (if (string-empty-p extra) sub extra)))
                          (list :text sub :color accent :underline t
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (browse-url url)))))
                       ("bot_command"
                        (let ((cmd (if (string-empty-p extra) sub extra)))
                          (list :text sub :color accent :weight 'medium
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-telegram-api-send-or-commit
                                             (egaf-untracked (egaf-get app :client))
                                             app cmd)))))
                       ("mention"
                        (let ((handle (replace-regexp-in-string "\\`@" "" sub)))
                          (list :text sub :color accent :weight 'medium
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (if (string-match-p "\\`[0-9]+\\'" extra)
                                                (egaf-telegram-api-open-user-chat
                                                 (egaf-untracked (egaf-get app :client))
                                                 app (string-to-number extra))
                                              (egaf-telegram-api-search-chats
                                               (egaf-untracked (egaf-get app :client))
                                               app handle))))))
                       ("hashtag"
                        (let ((tag sub))
                          (list :text sub :color accent
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-set app :chat-search-open t)
                                            (egaf-telegram-api-search-in-chat
                                             (egaf-untracked (egaf-get app :client))
                                             app tag)))))
                       ("spoiler"
                        (let* ((skey (format "%s:%d" msg-id (or (plist-get ent :start) s)))
                               (rev-p (member skey revealed-spoilers)))
                          (if rev-p
                              (list :text sub
                                    :bg (egaf-color-alpha accent 0.16)
                                    :color fg-color :padding '(0 4) :radius 3.5
                                    :on-click (lambda (ev)
                                                (egaf-stop-propagation ev)
                                                (egaf-telegram-api-toggle-spoiler app skey)))
                            (list :text (make-string (max 4 (min 28 (length sub))) ?░)
                                  :bg (egaf-color-alpha fg-color 0.24)
                                  :color (egaf-color-alpha fg-color 0.52)
                                  :padding '(0 4) :radius 3.5
                                  :on-click (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (egaf-telegram-api-toggle-spoiler app skey))))))
                       (_ (list :text sub :color fg-color)))
                     spans))
                  (setq pos e))))
            (when (< pos line-end)
              (push (substring text pos line-end) spans))
            (let ((rt (apply #'egaf-rich-text
                             :width 'fill :size 13.5 :line-height 1.42 :color fg-color
                             (nreverse spans))))
              (if (not has-quote)
                  rt
                (egaf-hstack :width 'fill :padding '(4 8 4 7) :gap 7.0 :radius 6.0
                             :bg (egaf-color-alpha accent 0.12)
                  (egaf-box :width 2.5 :height 'fill :min-height 16.0 :radius 1.5
                            :flex-shrink 0.0 :bg accent)
                  (egaf-box :flex 1.0 :overflow 'hidden rt))))))))))

(defun egaf-telegram-ui--render-formatted-text (app st msg-id text entities fg-color revealed-spoilers)
  "Render message TEXT and ENTITIES preserving line breaks and rich spans."
  (if (or (null text) (string-empty-p text))
      nil
    (if (null entities)
        (egaf-text text :width 'fill :size 13.5 :line-height 1.40
                   :color fg-color :wrap t)
      (if (not (string-match-p "\n" text))
          (egaf-telegram-ui--render-formatted-line
           app st msg-id text 0 (length text) entities fg-color revealed-spoilers)
        (let ((lines nil)
              (start 0)
              (len (length text)))
          (while (<= start len)
            (let ((nl (string-match "\n" text start)))
              (if nl
                  (progn
                    (push (egaf-telegram-ui--render-formatted-line
                           app st msg-id text start nl entities fg-color revealed-spoilers)
                          lines)
                    (setq start (1+ nl)))
                (push (egaf-telegram-ui--render-formatted-line
                       app st msg-id text start len entities fg-color revealed-spoilers)
                      lines)
                (setq start (1+ len)))))
          (apply #'egaf-vstack :width 'fill :gap 2.0 (nreverse lines)))))))

(defun egaf-telegram-ui--render-meta-cluster (app st mid msg meta-col &optional check-col)
  "Render compact inline metadata cluster (`↩ N  👁 N  edited  HH:MM  ✓✓')."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (out-p (egaf-telegram-api--json-bool (plist-get msg :is_outgoing)))
         (chan-p (egaf-telegram-api--json-bool (plist-get msg :is_channel_post)))
         (rep-cnt (or (plist-get msg :reply_count) 0))
         (views (or (plist-get msg :views) 0))
         (edited (egaf-telegram-api--json-bool (plist-get msg :edited)))
         (ts (egaf-telegram-api-format-clock (plist-get msg :date)))
         (delivery (or (plist-get msg :delivery) ""))
         (ck-col (or check-col
                     (if (equal delivery "read")
                         (egaf-style-get st :accent)
                       meta-col))))
    (egaf-hstack :gap 4.5 :align 'center :flex-shrink 0.0 :no-stretch t
      (when (> rep-cnt 0)
        (egaf-hstack :id (intern (format "tg-thread-btn-%s" mid))
                     :gap 2.0 :align 'center :no-stretch t :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (egaf-telegram-api-open-thread cl app msg))
          (egaf-telegram-ui--icon-reply 11.5 meta-col (format "rc-%s" mid))
          (egaf-text (number-to-string rep-cnt) :size 11.0 :font "tabular"
                     :color meta-col :ellipsis nil)))
      (when (> views 0)
        (egaf-hstack :gap 2.5 :align 'center :no-stretch t
          (egaf-telegram-ui--icon-eye 12.0 meta-col (format "vw-%s" mid))
          (egaf-text (egaf-telegram-api-format-views views) :size 11.0 :font "tabular"
                     :color meta-col :ellipsis nil)))
      (when edited
        (egaf-text "edited" :size 10.5 :color meta-col :ellipsis nil))
      (unless (string-empty-p ts)
        (egaf-text ts :size 11.0 :font "tabular" :color meta-col :ellipsis nil))
      (when (and out-p (not chan-p))
        (if (equal delivery "pending")
            (egaf-icon 'clock :size 11.0 :color meta-col)
          (egaf-telegram-ui--icon-checks delivery ck-col (format "chk-m-%s" mid)))))))

;;;; Media Payloads: Album, Photo, Video, GIF, VideoNote, Voice, Doc, Poll, Contact, Location, Dice, Call

(defun egaf-telegram-ui--render-album-tile (app st cl msg items idx w h radius
                                                revealed-spoilers &optional extra-count)
  "Render one clickable mosaic tile IDX (using lightweight `:thumb'!) in Album."
  (let* ((it (nth idx items))
         (path (and it (egaf-telegram-ui--item-thumb-path it)))
         (is-vid (member (plist-get it :kind) '("video" "animation")))
         (dl-meta (and it (egaf-telegram-ui--item-dl-progress it)))
         (dl-active (nth 0 dl-meta))
         (dl-pct (or (nth 2 dl-meta) 0.0))
         (sp-key (format "media:%s:%d" (plist-get msg :id) idx))
         (spoiler-p (and (egaf-telegram-api--json-bool (plist-get it :has_spoiler))
                         (not (member sp-key revealed-spoilers)))))
    (egaf-zstack
     :key (format "alb-%s-%d" (plist-get msg :id) idx)
     :id (intern (format "tg-album-%s-%d" (plist-get msg :id) idx))
     :width w :height h :radius radius :clip t
     :bg (egaf-style-get st :surface-2)
     :cursor 'hand
     :on-click (lambda (ev)
                 (egaf-stop-propagation ev)
                 (if spoiler-p
                     (egaf-telegram-api-toggle-spoiler app sp-key)
                   (egaf-telegram-api-open-media-viewer cl app msg idx)))
     (if path
         (egaf-image path :width w :height h :radius radius :fit 'cover
                     :blur (when spoiler-p 20.0))
       (egaf-box :width w :height h :align 'center :justify 'center
         (egaf-icon (if is-vid 'play 'download) :size 20.0
                    :color (egaf-style-get st :accent))))
     (cond
      (spoiler-p
       (egaf-box :padding '(4 10) :radius 999.0 :bg "#00000099"
                 :align 'center :justify 'center
         (egaf-text "SPOILER" :size 10.5 :weight 'bold :color "#FFFFFF" :ellipsis nil)))
      (dl-active
       (egaf-ui-progress-ring dl-pct :size 38.0 :thickness 2.8
                              :bg "#00000099" :color "#FFFFFF"
                              :inner-color "#FFFFFF" :icon 'download :style st))
      (is-vid
       (egaf-box :width 38.0 :height 38.0 :radius 999.0
                 :bg "#00000088" :align 'center :justify 'center
         (egaf-icon 'play :size 15.0 :color "#FFFFFF"))))
     (when (and extra-count (> extra-count 0))
       (egaf-box :width w :height h :bg "#00000088"
                 :align 'center :justify 'center
         (egaf-text (format "+%d" extra-count) :size 20.0 :weight 'bold
                    :color "#FFFFFF" :ellipsis nil))))))

(defun egaf-telegram-ui--render-album-mosaic (app st msg cnt mosaic-w has-caption revealed-spoilers)
  "Render `1x2', `1+2', `2x2', or `2+3' Telegram Media Album mosaic grid."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (items (plist-get cnt :items))
         (n (length items))
         (g 2.0)
         (half-w (/ (- mosaic-w g) 2.0))
         (third-w (/ (- mosaic-w (* 2.0 g)) 3.0))
         (bot-r (if has-caption 2.0 12.0)))
    (cond
     ((= n 2)
      (egaf-hstack :width mosaic-w :gap g
        (egaf-telegram-ui--render-album-tile
         app st cl msg items 0 half-w 168.0 (list 12.0 2.0 2.0 bot-r) revealed-spoilers)
        (egaf-telegram-ui--render-album-tile
         app st cl msg items 1 half-w 168.0 (list 2.0 12.0 bot-r 2.0) revealed-spoilers)))
     ((= n 3)
      (let ((big-w (round (* mosaic-w 0.64)))
            (sm-w (- mosaic-w g (round (* mosaic-w 0.64)))))
        (egaf-hstack :width mosaic-w :gap g
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 0 (float big-w) 238.0 (list 12.0 2.0 2.0 bot-r) revealed-spoilers)
          (egaf-vstack :width (float sm-w) :gap g
            (egaf-telegram-ui--render-album-tile
             app st cl msg items 1 (float sm-w) 118.0 '(2.0 12.0 2.0 2.0) revealed-spoilers)
            (egaf-telegram-ui--render-album-tile
             app st cl msg items 2 (float sm-w) 118.0 (list 2.0 2.0 bot-r 2.0) revealed-spoilers)))))
     ((= n 4)
      (egaf-vstack :width mosaic-w :gap g
        (egaf-hstack :width mosaic-w :gap g
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 0 half-w 136.0 '(12.0 2.0 2.0 2.0) revealed-spoilers)
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 1 half-w 136.0 '(2.0 12.0 2.0 2.0) revealed-spoilers))
        (egaf-hstack :width mosaic-w :gap g
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 2 half-w 136.0 (list 2.0 2.0 2.0 bot-r) revealed-spoilers)
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 3 half-w 136.0 (list 2.0 2.0 bot-r 2.0) revealed-spoilers))))
     (t
      (egaf-vstack :width mosaic-w :gap g
        (egaf-hstack :width mosaic-w :gap g
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 0 half-w 138.0 '(12.0 2.0 2.0 2.0) revealed-spoilers)
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 1 half-w 138.0 '(2.0 12.0 2.0 2.0) revealed-spoilers))
        (egaf-hstack :width mosaic-w :gap g
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 2 third-w 106.0 (list 2.0 2.0 2.0 bot-r) revealed-spoilers)
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 3 third-w 106.0 '(2.0 2.0 2.0 2.0) revealed-spoilers)
          (egaf-telegram-ui--render-album-tile
           app st cl msg items 4 third-w 106.0 (list 2.0 2.0 bot-r 2.0) revealed-spoilers
           (when (> n 5) (- n 5)))))))))

(defun egaf-telegram-ui--render-photo-or-video-payload (app st msg cnt max-w has-caption revealed-spoilers)
  "Render Photo, Video, or GIF bubble card (`:thumb' + Fullscreen click)."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (kind (plist-get cnt :kind))
         (is-video (member kind '("video" "animation")))
         (is-gif (equal kind "animation"))
         (img-path (egaf-telegram-ui--item-thumb-path cnt))
         (orig-w (max 120.0 (float (or (plist-get cnt :width) 360))))
         (orig-h (max 90.0 (float (or (plist-get cnt :height) 240))))
         (disp-w (min max-w 380.0))
         (disp-h (max 120.0 (min 300.0 (* disp-w (/ orig-h orig-w)))))
         (rad (if has-caption '(12.0 12.0 2.0 2.0) 12.0))
         (dur (or (plist-get cnt :duration) 0))
         (dl-meta (egaf-telegram-ui--item-dl-progress cnt))
         (dl-active (nth 0 dl-meta))
         (dl-pct (or (nth 2 dl-meta) 0.0))
         (dl-size (egaf-telegram-api-format-bytes (nth 3 dl-meta)))
         (sp-key (format "media:%s:0" mid))
         (spoiler-p (and (egaf-telegram-api--json-bool (plist-get cnt :has_spoiler))
                         (not (member sp-key revealed-spoilers)))))
    (egaf-zstack
     :id (intern (format "tg-media-%s" mid))
     :width disp-w :height disp-h :radius rad :clip t
     :bg (egaf-style-get st :surface-2)
     :cursor 'hand
     :on-click (lambda (ev)
                 (egaf-stop-propagation ev)
                 (if spoiler-p
                     (egaf-telegram-api-toggle-spoiler app sp-key)
                   (egaf-telegram-api-open-media-viewer cl app msg 0)))
     (if img-path
         (egaf-image img-path :width disp-w :height disp-h :radius rad :fit 'cover
                     :blur (when spoiler-p 22.0))
       (egaf-vstack :width disp-w :height disp-h :gap 6.0
                    :align 'center :justify 'center
         (egaf-icon (if is-video 'play 'download) :size 24.0
                    :color (egaf-style-get st :accent))
         (egaf-text (if is-video "Open Fullscreen Video Player" "Open Fullscreen Photo")
                    :size 11.5 :color (egaf-style-get st :text-secondary) :ellipsis nil)))
     (cond
      (spoiler-p
       (egaf-box :height 28.0 :padding '(0 12) :radius 999.0 :bg "#000000A6"
                 :align 'center :justify 'center
         (egaf-text "✦ SPOILER · Click to reveal" :size 11.5 :weight 'bold
                    :color "#FFFFFF" :ellipsis nil)))
      (dl-active
       (egaf-vstack :gap 4.0 :align 'center
         (egaf-ui-progress-ring dl-pct :size 46.0 :thickness 3.0
                                :bg "#000000A0" :color "#FFFFFF"
                                :inner-color "#FFFFFF"
                                :label (format "%d%%" (round (* dl-pct 100)))
                                :style st)))
      (is-video
       (egaf-box :width 48.0 :height 48.0 :radius 999.0
                 :bg "#00000094" :align 'center :justify 'center
         (egaf-icon 'play :size 19.0 :color "#FFFFFF"))))
     (when is-video
       (egaf-box :position 'absolute :left 8.0 :top 8.0
                 :height 20.0 :padding '(0 8) :radius 999.0
                 :bg "#00000090" :align 'center :justify 'center
         (egaf-text (string-join
                     (delq nil (list (if is-gif "GIF" nil)
                                     (when (> dur 0) (egaf-telegram-api-format-duration dur))
                                     (unless (string-empty-p dl-size) dl-size)))
                     " · ")
                    :size 10.5 :font "tabular" :weight 'semibold
                    :color "#FFFFFF" :ellipsis nil)))
     (unless has-caption
       (egaf-box :position 'absolute :right 8.0 :bottom 8.0
                 :height 20.0 :padding '(0 7) :radius 999.0
                 :bg "#00000088" :align 'center :justify 'center
         (egaf-telegram-ui--render-meta-cluster app st mid msg "#FFFFFF" "#FFFFFF"))))))

(defun egaf-telegram-ui--render-video-note-payload (app st msg cnt)
  "Render circular `204x204' Telegram Round Video Message (`messageVideoNote')."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (img-path (egaf-telegram-ui--item-thumb-path cnt))
         (dur (or (plist-get cnt :duration) 0))
         (dl-meta (egaf-telegram-ui--item-dl-progress cnt))
         (dl-active (nth 0 dl-meta))
         (dl-pct (or (nth 2 dl-meta) 0.0))
         (ac (egaf-telegram-ui--accent-col app st)))
    (egaf-hstack
     :no-stretch t :gap 8.0 :align 'end
     (egaf-zstack
      :id (intern (format "tg-vnote-%s" mid))
      :width 204.0 :height 204.0 :radius 999.0 :clip t
      :bg (egaf-style-get st :surface-2)
      :ring (list 2.0 ac)
      :cursor 'hand
      :on-click (lambda (ev)
                  (egaf-stop-propagation ev)
                  (egaf-telegram-api-open-media-viewer cl app msg 0))
      (if img-path
          (egaf-image img-path :width 204.0 :height 204.0 :radius 999.0 :fit 'cover)
        (egaf-box :width 204.0 :height 204.0 :radius 999.0 :align 'center :justify 'center
          (egaf-icon 'play :size 28.0 :color ac)))
      (if dl-active
          (egaf-ui-progress-ring dl-pct :size 44.0 :thickness 3.0
                                 :bg "#00000099" :color "#FFFFFF"
                                 :inner-color "#FFFFFF" :icon 'download :style st)
        (egaf-box :width 44.0 :height 44.0 :radius 999.0
                  :bg "#00000084" :align 'center :justify 'center
          (egaf-icon 'play :size 18.0 :color "#FFFFFF")))
      (when (> dur 0)
        (egaf-box :position 'absolute :left 72.0 :bottom 10.0
                  :width 60.0 :height 19.0 :radius 999.0
                  :bg "#0000008C" :align 'center :justify 'center
          (egaf-text (egaf-telegram-api-format-duration dur)
                     :size 10.5 :font "tabular" :color "#FFFFFF" :ellipsis nil))))
     (egaf-box :height 20.0 :padding '(0 7) :radius 999.0
               :bg "#00000080" :align 'center :justify 'center :flex-shrink 0.0
       (egaf-telegram-ui--render-meta-cluster app st mid msg "#FFFFFF" "#FFFFFF")))))

(defun egaf-telegram-ui--render-voice-payload (app st msg cnt max-inner-w
                                                   voice-active-p voice-playing voice-pos voice-spd
                                                   &optional fg-col meta-col out-p)
  "Render Voice Note / Audio card with circular play & 36-bar waveform."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (dur (max 1.0 (float (or (plist-get cnt :duration) 15))))
         (pos (if voice-active-p (float (or voice-pos 0.0)) 0.0))
         (spd (float (or voice-spd 1.0)))
         (raw-wf (or (plist-get cnt :waveform)
                     '(8 14 22 18 27 20 12 24 30 16 11 19 25 14 9 16)))
         (norm-bins (mapcar (lambda (v) (/ (float (max 2 (min 32 (or v 8)))) 32.0)) raw-wf))
         (is-audio (equal (plist-get cnt :kind) "audio"))
         (dark-p (egaf-telegram-ui--dark-p app st))
         (accent (if (and out-p dark-p) "#67B2F8" (egaf-telegram-ui--accent-col app st)))
         (fg (or fg-col (egaf-telegram-ui--text-col app st)))
         (mcol (or meta-col (egaf-telegram-ui--muted-col app st))))
    (egaf-hstack
     :width (min max-inner-w 284.0) :gap 10.0 :align 'center :overflow 'hidden
     (egaf-box :id (intern (format "tg-voice-play-%s" mid))
               :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
               :bg accent :align 'center :justify 'center :cursor 'hand
               :on-click (lambda (ev)
                           (egaf-stop-propagation ev)
                           (egaf-telegram-api-download-or-open cl app msg))
       (egaf-icon (if (and voice-active-p voice-playing) 'pause 'play)
                  :size 15.0 :color "#FFFFFF"))
     (egaf-vstack :flex 1.0 :gap 4.0 :overflow 'hidden
       (if is-audio
           (egaf-text (format "%s%s"
                              (let ((p (or (plist-get cnt :performer) "")))
                                (if (string-empty-p p) "" (concat p " · ")))
                              (or (plist-get cnt :title) "Audio"))
                      :size 12.5 :weight 'semibold :color fg
                      :max-lines 1 :ellipsis t)
         (egaf-ui-waveform
          :key (format "wf-%s" mid)
          :id (intern (format "tg-wf-%s" mid))
          :bins norm-bins
          :value pos :max dur
          :height 24.0 :bar-gap 2.0
          :active-color accent
          :inactive-color (egaf-color-alpha accent 0.32)
          :on-seek (lambda (sec)
                     (unless voice-active-p
                       (egaf-telegram-api-toggle-voice cl app msg))
                     (egaf-telegram-api-seek-voice cl app (/ (float sec) dur)))))
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-text (if voice-active-p
                        (format "%s / %s"
                                (egaf-telegram-api-format-duration pos)
                                (egaf-telegram-api-format-duration dur))
                      (egaf-telegram-api-format-duration dur))
                    :size 11.0 :font "tabular"
                    :color mcol :ellipsis nil)
         (when voice-active-p
           (egaf-box :id (intern (format "tg-voice-spd-%s" mid))
                     :height 18.0 :padding '(0 6) :radius 999.0
                     :bg (egaf-color-alpha accent 0.20)
                     :align 'center :justify 'center :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (egaf-telegram-api-cycle-voice-speed cl app))
             (egaf-text (format "%.2gx" spd) :size 10.0 :weight 'bold :font "tabular"
                        :color accent :ellipsis nil))))))))

(defun egaf-telegram-ui--render-document-payload (app st msg cnt max-inner-w
                                                      &optional fg-col meta-col out-p)
  "Render high-contrast Document / File card with circular download ring."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (fname (or (plist-get cnt :file_name) "Attachment"))
         (ext (upcase (or (file-name-extension fname) "FILE")))
         (dl-meta (egaf-telegram-ui--item-dl-progress cnt))
         (dl-active (nth 0 dl-meta))
         (completed (nth 1 dl-meta))
         (pct (or (nth 2 dl-meta) 0.0))
         (size-str (egaf-telegram-api-format-bytes (nth 3 dl-meta)))
         (dark-p (egaf-telegram-ui--dark-p app st))
         (accent (if (and out-p dark-p) "#4B8BD0" (egaf-telegram-ui--accent-col app st)))
         (fg (or fg-col (egaf-telegram-ui--text-col app st)))
         (mcol (or meta-col (egaf-telegram-ui--muted-col app st)))
         (card-bg (if (and out-p dark-p)
                      "#FFFFFF12"
                    (egaf-color-alpha fg 0.05))))
    (egaf-hstack
     :id (intern (format "tg-doc-%s" mid))
     :width (min max-inner-w 290.0) :padding '(6 9) :gap 10.0 :align 'center
     :radius 10.0 :bg card-bg :overflow 'hidden
     :cursor 'hand
     :on-click (lambda (ev)
                 (egaf-stop-propagation ev)
                 (egaf-telegram-api-download-or-open cl app msg))
     (if dl-active
         (egaf-ui-progress-ring pct :size 38.0 :thickness 2.8 :icon 'download
                                :color accent :style st)
       (egaf-box :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
                 :bg accent :align 'center :justify 'center
         (if completed
             (egaf-text (substring ext 0 (min 4 (length ext)))
                        :size 10.0 :weight 'bold :color "#FFFFFF" :ellipsis nil)
           (egaf-icon 'download :size 16.0 :color "#FFFFFF"))))
     (egaf-vstack :flex 1.0 :gap 2.5 :overflow 'hidden
       (egaf-text fname :size 12.8 :weight 'semibold
                  :color fg :max-lines 1 :ellipsis t)
       (egaf-text (string-join
                   (delq nil (list (unless (string-empty-p size-str) size-str)
                                   (cond (dl-active (format "%d%%" (round (* pct 100))))
                                         (completed "Open")
                                         (t "Download"))))
                   " · ")
                  :size 11.2 :color mcol
                  :max-lines 1 :ellipsis t)))))

(defun egaf-telegram-ui--render-poll-payload (app st msg cnt max-inner-w
                                                  &optional fg-col meta-col)
  "Render interactive Telegram Poll card with live vote percentage bars."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (question (or (plist-get cnt :question) "Poll"))
         (total (or (plist-get cnt :total_voters) 0))
         (anon (egaf-telegram-api--json-bool (plist-get cnt :is_anonymous)))
         (closed (egaf-telegram-api--json-bool (plist-get cnt :is_closed)))
         (options (plist-get cnt :options))
         (accent (egaf-telegram-ui--accent-col app st))
         (fg (or fg-col (egaf-telegram-ui--text-col app st)))
         (mcol (or meta-col (egaf-telegram-ui--muted-col app st))))
    (egaf-vstack
     :width (min max-inner-w 340.0) :gap 7.0 :overflow 'hidden
     (egaf-text question :width 'fill :size 13.5 :weight 'bold
                :color fg :wrap t)
     (egaf-text (concat (if anon "Anonymous Poll" "Public Poll")
                        (if closed " · Closed" ""))
                :size 11.0 :color mcol :ellipsis nil)
     (egaf-vstack :width 'fill :gap 6.0
       (mapcar
        (lambda (opt)
          (let* ((oidx (or (plist-get opt :index) 0))
                 (otxt (or (plist-get opt :text) ""))
                 (pct (or (plist-get opt :vote_percentage) 0))
                 (chosen (egaf-telegram-api--json-bool (plist-get opt :is_chosen))))
            (egaf-vstack
             :key (format "poll-%s-%d" mid oidx)
             :id (intern (format "tg-poll-%s-%d" mid oidx))
             :width 'fill :padding '(6 8) :gap 5.0 :radius 8.0
             :bg (if chosen
                     (egaf-color-alpha accent 0.16)
                   (egaf-color-alpha fg 0.045))
             :cursor (if closed 'default 'hand)
             :on-click (unless closed
                         (lambda (ev)
                           (egaf-stop-propagation ev)
                           (egaf-telegram-api-vote-poll cl app msg oidx)))
             (egaf-hstack :width 'fill :gap 6.0 :align 'center :overflow 'hidden
               (when chosen
                 (egaf-icon 'check :size 12.0 :flex-shrink 0.0 :color accent))
               (egaf-text otxt :flex 1.0 :size 12.5 :weight (if chosen 'semibold 'normal)
                          :color fg :max-lines 2 :ellipsis t)
               (egaf-text (format "%d%%" pct) :size 11.5 :weight 'bold :font "tabular"
                          :flex-shrink 0.0 :color accent :ellipsis nil))
             (egaf-ui-progress (/ (float pct) 100.0) :height 4.5 :color accent :style st))))
        options))
     (egaf-text (format "%d votes" total) :size 11.0 :font "tabular"
                :color mcol :ellipsis nil))))

(defun egaf-telegram-ui--render-contact-payload (app st cnt max-inner-w fg mcol)
  "Render Telegram Contact Card (`messageContact') with 1-click Message action."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (uid (or (plist-get cnt :user_id) 0))
         (name (or (plist-get cnt :full_name) "Contact"))
         (phone (or (plist-get cnt :phone_number) "")))
    (egaf-hstack
     :width (min max-inner-w 270.0) :padding '(6 8) :gap 10.0 :radius 10.0
     :bg (egaf-color-alpha fg 0.05) :align 'center :overflow 'hidden
     (egaf-telegram-ui--avatar uid name "" 40.0 st)
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-text name :size 13.0 :weight 'bold :color fg :max-lines 1 :ellipsis t)
       (unless (string-empty-p phone)
         (egaf-text phone :size 11.5 :font "tabular" :color mcol :max-lines 1 :ellipsis t)))
     (when (> uid 0)
       (egaf-ui-button "Message" :size 'xs :variant 'secondary
                       :on-click (lambda (ev)
                                   (egaf-stop-propagation ev)
                                   (egaf-telegram-api-open-user-chat cl app uid)))))))

(defun egaf-telegram-ui--render-location-payload (st cnt max-inner-w fg mcol ac)
  "Render Telegram Location / Venue card (`messageLocation' / `messageVenue')."
  (let* ((lat (float (or (plist-get cnt :latitude) 0.0)))
         (lon (float (or (plist-get cnt :longitude) 0.0)))
         (vtitle (or (plist-get cnt :venue_title) ""))
         (vaddr (or (plist-get cnt :venue_address) ""))
         (url (format "https://www.openstreetmap.org/?mlat=%.6f&mlon=%.6f#map=16/%.6f/%.6f"
                      lat lon lat lon)))
    (egaf-hstack
     :width (min max-inner-w 280.0) :padding '(7 9) :gap 10.0 :radius 10.0
     :bg (egaf-color-alpha (or ac (egaf-style-get st :accent)) 0.12)
     :align 'center :cursor 'hand :overflow 'hidden
     :on-click (lambda (ev)
                 (egaf-stop-propagation ev)
                 (browse-url url))
     (egaf-box :width 38.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
               :bg (or ac (egaf-style-get st :accent))
               :align 'center :justify 'center
       (egaf-text "📍" :size 16.0 :ellipsis nil))
     (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
       (egaf-text (if (string-empty-p vtitle) "Shared Location" vtitle)
                  :size 12.8 :weight 'bold :color fg :max-lines 1 :ellipsis t)
       (egaf-text (if (string-empty-p vaddr)
                      (format "%.5f, %.5f" lat lon)
                    vaddr)
                  :size 11.2 :font "tabular" :color mcol :max-lines 1 :ellipsis t)))))

(defun egaf-telegram-ui--render-dice-payload (cnt fg mcol)
  "Render Telegram Animated Dice / Dart / Basketball card (`messageDice')."
  (let ((em (or (plist-get cnt :emoji) "🎲"))
        (val (or (plist-get cnt :value) 0)))
    (egaf-hstack :gap 10.0 :padding '(4 6) :align 'center :no-stretch t
      (egaf-text em :size 36.0 :ellipsis nil)
      (when (> val 0)
        (egaf-vstack :gap 1.5
          (egaf-text (format "Result: %d" val) :size 13.0 :weight 'bold
                     :font "tabular" :color fg :ellipsis nil)
          (egaf-text "Telegram Random Roll" :size 10.5 :color mcol :ellipsis nil))))))

(defun egaf-telegram-ui--render-call-payload (msg cnt fg mcol)
  "Render Voice / Video Call bubble card (`messageCall')."
  (let* ((out-p (egaf-telegram-api--json-bool (plist-get msg :is_outgoing)))
         (missed (egaf-telegram-api--json-bool (plist-get cnt :is_missed)))
         (vid-p (egaf-telegram-api--json-bool (plist-get cnt :is_video)))
         (dur (or (plist-get cnt :duration) 0))
         (accent (if missed "#EF4444" "#3B82F6")))
    (egaf-hstack :width 218.0 :padding '(4 6) :gap 10.0 :align 'center
      (egaf-box :width 36.0 :height 36.0 :radius 999.0 :flex-shrink 0.0
                :bg (egaf-color-alpha accent 0.18)
                :align 'center :justify 'center
        (egaf-telegram-ui--icon-phone 17.5 accent))
      (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
        (egaf-text (concat (cond (missed "Missed ")
                                 (out-p "Outgoing ")
                                 (t "Incoming "))
                           (if vid-p "Video Call" "Call"))
                   :size 12.8 :weight 'bold :color (if missed "#EF4444" fg)
                   :max-lines 1 :ellipsis t)
        (egaf-text (if (> dur 0)
                       (egaf-telegram-api-format-duration dur)
                     "Tap to open chat")
                   :size 11.2 :font "tabular" :color mcol :ellipsis nil)))))

(defun egaf-telegram-ui--render-inline-keyboard (app st msg rows width)
  "Render Telegram Bot Inline Keyboard (`reply_markup') rows beneath MSG."
  (when (consp rows)
    (let* ((cl (egaf-untracked (egaf-get app :client)))
           (mid (plist-get msg :id))
           (dark-p (egaf-telegram-ui--dark-p app st))
           (btn-bg (if dark-p "#262C36E6" "#DCE5F2E6"))
           (btn-hov (if dark-p "#303846" "#CFDCEB"))
           (fg (if dark-p "#F1F5F9" "#0F172A")))
      (egaf-vstack :width width :gap 3.0
        (cl-loop
         for row in rows
         for r-idx from 0
         collect
         (egaf-hstack :key (format "ik-r-%s-%d" mid r-idx) :width 'fill :gap 3.0
           (cl-loop
            for btn in row
            for b-idx from 0
            for btxt = (or (plist-get btn :text) "Button")
            for is-url = (equal (plist-get btn :kind) "url")
            collect
            (let ((b btn))
              (egaf-zstack
               :key (format "ik-b-%s-%d-%d" mid r-idx b-idx)
               :id (intern (format "tg-ik-%s-%d-%d" mid r-idx b-idx))
               :flex 1.0 :height 32.0 :padding '(0 8) :radius 7.0
               :bg btn-bg
               :hover (list :bg btn-hov)
               :align 'center :justify 'center :cursor 'hand :overflow 'hidden
               :on-click (lambda (ev)
                           (egaf-stop-propagation ev)
                           (egaf-telegram-api-press-inline-button cl app msg b))
               (egaf-text btxt :size 12.2 :weight 'semibold :color fg
                          :align 'center :max-lines 1 :ellipsis t)
               (when is-url
                 (egaf-text "↗" :position 'absolute :right 5.0 :top 3.0
                            :size 9.5 :color (egaf-color-alpha fg 0.7)
                            :ellipsis nil)))))))))))

;;;; Message Context Menu, Reply Quote & Memoized Message Bubble Renderer

(defun egaf-telegram-ui--message-context-menu (app ev msg)
  "Open Telegram Desktop + Telega message context menu at pointer event EV."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (cid (plist-get msg :chat_id))
         (mid (plist-get msg :id))
         (cnt (plist-get msg :content))
         (kind (or (plist-get cnt :kind) "text"))
         (out-p (egaf-telegram-api--json-bool (plist-get msg :is_outgoing)))
         (pinned-p (egaf-telegram-api--json-bool (plist-get msg :is_pinned)))
         (rep-cnt (or (plist-get msg :reply_count) 0))
         (marked (memql mid (egaf-untracked (egaf-get app :marked-msg-ids))))
         (txt (or (plist-get cnt :text) (plist-get msg :preview) "")))
    (egaf-set app :selected-msg-id mid)
    (egaf-ui-popup-menu
     app ev
     (delq
      nil
      (list
       (list "Reply"
             (lambda ()
               (egaf-batch
                 (egaf-set app :editing-msg nil)
                 (egaf-set app :reply-to msg))
               (egaf-focus app 'tg-composer-input))
             :icon 'arrow-right :shortcut "r")
       (when (> rep-cnt 0)
         (list (format "View %d Replies / Thread" rep-cnt)
               (lambda () (egaf-telegram-api-open-thread cl app msg))
               :icon 'list))
       (list "React 👍"
             (lambda () (egaf-telegram-api-toggle-reaction cl app msg "👍"))
             :icon 'heart)
       (list "React ❤️"
             (lambda () (egaf-telegram-api-toggle-reaction cl app msg "❤️"))
             :icon 'heart)
       (list "React 🔥"
             (lambda () (egaf-telegram-api-toggle-reaction cl app msg "🔥"))
             :icon 'flame)
       (list "React 🎉"
             (lambda () (egaf-telegram-api-toggle-reaction cl app msg "🎉"))
             :icon 'sparkles)
       (list "Save to Saved Messages"
             (lambda () (egaf-telegram-api-save-to-saved-messages cl app msg))
             :icon 'star :shortcut "B")
       (list "Copy Text"
             (lambda ()
               (kill-new txt)
               (egaf-telegram-api-notify app "Copied message text" 'success 1.5))
             :icon 'list :shortcut "w")
       (list "Copy Message Link"
             (lambda () (egaf-telegram-api-copy-message-link cl app msg))
             :icon 'info :shortcut "L")
       (when (member kind '("photo" "video" "animation" "video_note" "album"))
         (list "Open Fullscreen Media Viewer"
               (lambda () (egaf-telegram-api-open-media-viewer cl app msg 0))
               :icon 'play))
       (when (and out-p (equal kind "text"))
         (list "Edit Message"
               (lambda ()
                 (egaf-batch
                   (egaf-set app :reply-to nil)
                   (egaf-set app :editing-msg msg)
                   (egaf-set app :draft txt))
                 (egaf-focus app 'tg-composer-input))
               :icon 'sliders :shortcut "e"))
       (list "Forward Message…"
             (lambda () (egaf-set app :forward-msg msg))
             :icon 'chevron-right :shortcut "f")
       (list (if marked "Unselect Message" "Select Message")
             (lambda () (egaf-telegram-api-toggle-mark-message app mid))
             :icon 'check :shortcut "m")
       (list (if pinned-p "Unpin Message" "Pin Message")
             (lambda ()
               (egaf-telegram-api-call
                cl "pin_message"
                (list :chat_id cid :message_id mid :unpin (if pinned-p t :false))
                (lambda (ok _d _e)
                  (when ok
                    (egaf-set app :pinned-message (if pinned-p nil msg))))))
             :icon 'star)
       (list "Insert Org Link (tg:)"
             (lambda () (egaf-telegram-org-insert-link msg))
             :icon 'info :shortcut "O")
       'separator
       (list "Delete Message"
             (lambda ()
               (egaf-ui-confirm
                app
                :title "Delete this message?"
                :subtitle "This will delete the message from the conversation."
                :confirm-label "Delete"
                :danger t
                :on-confirm (lambda ()
                              (egaf-telegram-api-delete-message cl app msg))))
             :icon 'trash :danger t))))))

(defun egaf-telegram-ui--render-reply-quote (app st mid rep &optional out-p)
  "Render high-contrast Reply Quote block (frost inside blue OUT-P bubble)."
  (let* ((rmid (plist-get rep :message_id))
         (rpeer (or (plist-get rep :peer_id) (plist-get rep :chat_id) 0))
         (dark-p (egaf-telegram-ui--dark-p app st))
         (pcol (egaf-telegram-api-peer-color rpeer (not dark-p)))
         (bar-col (if (and out-p dark-p) "#8DD0FF" pcol))
         (author-col (if (and out-p dark-p) "#B8E4FF" pcol))
         (txt-col (cond ((and out-p dark-p) "#EAF4FE")
                        (dark-p "#E4E8EF")
                        (t "#374151")))
         (qbg (if (and out-p dark-p)
                  "#FFFFFF1A"
                (egaf-color-alpha pcol 0.15)))
         (rauthor (or (plist-get rep :author) "Reply"))
         (rfwd (or (plist-get rep :forward_from) ""))
         (rthumb (or (plist-get rep :thumb) ""))
         (has-th (egaf-telegram-api-file-exists-p rthumb)))
    (egaf-hstack
     :id (intern (format "tg-rep-jump-%s" mid))
     :width 'fill :padding '(5 9 5 7) :gap 8.0 :radius 6.0
     :bg qbg
     :cursor 'hand :overflow 'hidden
     :on-click (lambda (ev)
                 (egaf-stop-propagation ev)
                 (when rmid
                   (egaf-telegram-api-flash-message app rmid)))
     (egaf-box :width 2.5 :height (if has-th 34.0 28.0) :radius 2.0 :flex-shrink 0.0
               :bg bar-col)
     (when has-th
       (egaf-image rthumb :width 34.0 :height 34.0 :radius 4.0 :fit 'cover :flex-shrink 0.0))
     (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
       (egaf-hstack :gap 4.0 :align 'center :overflow 'hidden
         (egaf-text rauthor :size 12.0 :weight 'bold :color author-col
                    :max-lines 1 :ellipsis t)
         (unless (string-empty-p rfwd)
           (egaf-hstack :gap 3.0 :align 'center :overflow 'hidden
             (egaf-telegram-ui--icon-forward 11.0 author-col (format "rfw-%s" mid))
             (egaf-text rfwd :size 12.0 :weight 'bold :color author-col
                        :max-lines 1 :ellipsis t))))
       (egaf-text (or (plist-get rep :text) "")
                  :size 12.0 :color txt-col
                  :max-lines 1 :ellipsis t)))))

(defun egaf-telegram-ui--bubble-radii (align-right first-in-run last-in-run)
  "Return 4-corner radius list `(TL TR BR BL)' for consecutive run position."
  (if align-right
      (list 15.0
            (if first-in-run 15.0 5.0)
            (if last-in-run 4.0 5.0)
            15.0)
    (list (if first-in-run 15.0 5.0)
          15.0
          15.0
          (if last-in-run 4.0 5.0))))

(defun egaf-telegram-ui--render-reactions-row (app st cl msg reactions fg)
  "Render compact Telegram emoji reaction pills row."
  (when reactions
    (let ((mid (plist-get msg :id)))
      (egaf-hstack :gap 5.0 :wrap t :align 'center :no-stretch t
        (mapcar
         (lambda (rx)
           (let* ((em (plist-get rx :emoji))
                  (rcnt (or (plist-get rx :count) 1))
                  (chosen (egaf-telegram-api--json-bool (plist-get rx :chosen))))
             (egaf-hstack
              :key (format "rx-%s-%s" mid em)
              :id (intern (format "tg-rx-%s-%s" mid em))
              :height 22.0 :padding '(0 7) :gap 4.0 :radius 999.0 :no-stretch t
              :align 'center :cursor 'hand
              :bg (if chosen
                      (egaf-color-alpha (egaf-style-get st :accent) 0.24)
                    (egaf-color-alpha (egaf-style-get st :text) 0.08))
              :on-click (lambda (ev)
                          (egaf-stop-propagation ev)
                          (egaf-telegram-api-toggle-reaction cl app msg em))
              (egaf-text em :size 11.5 :ellipsis nil)
              (egaf-text (number-to-string rcnt) :size 10.5 :weight 'semibold
                         :font "tabular"
                         :color (if chosen (egaf-style-get st :accent) fg)
                         :ellipsis nil))))
         reactions)))))

(defun egaf-telegram-ui--build-message-bubble (app st msg chat-kind me pane-w
                                                   first-in-run last-in-run
                                                   flash-p select-mode-p marked-p
                                                   revealed-spoilers
                                                   voice-active-p voice-playing voice-pos voice-spd)
  "Construct VNode subtree for message MSG (memoized by bubble cache)."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (mid (plist-get msg :id))
         (cnt (plist-get msg :content))
         (kind (or (plist-get cnt :kind) "text")))
    (if (equal kind "service")
        (egaf-hstack :key (format "svc-%s" mid) :width 'fill :padding '(6 16)
                     :justify 'center
          (egaf-box :padding '(3 12) :radius 999.0
                    :bg (egaf-color-alpha (egaf-style-get st :surface) 0.78)
            (egaf-text (or (plist-get cnt :text) (plist-get msg :preview) "")
                       :size 11.5 :color (egaf-style-get st :text-muted)
                       :max-lines 1 :ellipsis t)))
      (let* ((out-p (egaf-telegram-api--json-bool (plist-get msg :is_outgoing)))
             (chan-p (egaf-telegram-api--json-bool (plist-get msg :is_channel_post)))
             (group-p (member chat-kind '("group" "supergroup")))
             (wide-left-p (and (>= pane-w 720.0) (or group-p chan-p)))
             (align-right (and out-p (not chan-p) (not wide-left-p)))
             (show-av-col (and (not chan-p) group-p (or (not out-p) wide-left-p)))
             (av-path (if (and out-p me)
                          (or (plist-get me :avatar) (plist-get msg :sender_avatar))
                        (plist-get msg :sender_avatar)))
             (av-title (if (and out-p me)
                           (or (plist-get me :name) "Me")
                         (or (plist-get msg :sender_name) "Peer")))
             (max-bw (min (if chan-p 540.0 496.0)
                          (max 210.0 (* pane-w (if (< pane-w 560.0) 0.84 0.68)))))
             (sticker-p (member kind '("sticker" "animated_emoji")))
             (vnote-p (equal kind "video_note"))
             (edge-media-p (member kind '("album" "photo" "video" "animation")))
             (body-txt (or (plist-get cnt :text) ""))
             (has-cap (not (string-empty-p body-txt)))
             (entities (plist-get cnt :entities))
             (fwd-from (or (plist-get msg :forward_from) ""))
             (rep (plist-get msg :reply_to))
             (lp (plist-get cnt :link_preview))
             (reactions (plist-get msg :reactions))
             (inline-kb (plist-get msg :reply_markup))
             (show-name (and first-in-run (not out-p) (not chan-p) group-p
                             (not sticker-p) (not vnote-p)
                             (not (string-empty-p (or (plist-get msg :sender_name) "")))))
             (sender-id (or (plist-get msg :sender_id) 0))
             (sender-name (or (plist-get msg :sender_name) ""))
             (sender-rank (or (plist-get msg :sender_rank) ""))
             (dark-p (egaf-telegram-ui--dark-p app st))
             (ac (egaf-telegram-ui--accent-col app st))
             (sender-col (egaf-telegram-api-peer-color sender-id (not dark-p)))
             (bg (cond
                  ((or sticker-p vnote-p) nil)
                  (out-p (egaf-telegram-ui--outgoing-bubble-bg app st))
                  (t (egaf-telegram-ui--incoming-bubble-bg app st))))
             (fg (cond ((and out-p dark-p) "#F4F8FC")
                       (dark-p (egaf-telegram-ui--text-col app st))
                       (t "#0F172A")))
             (meta-col (cond ((and out-p dark-p) "#96BCE0")
                             (out-p "#4D7094")
                             (t (egaf-telegram-ui--muted-col app st))))
             (chk-col (if (and out-p dark-p) "#72BCFF" ac))
             (sans (egaf-style-get st :font-sans))
             (rep-cnt (or (plist-get msg :reply_count) 0))
             (views (or (plist-get msg :views) 0))
             (edited (egaf-telegram-api--json-bool (plist-get msg :edited)))
             (meta-px (+ 34.0
                         (if (and out-p (not chan-p)) 19.0 0.0)
                         (if edited 36.0 0.0)
                         (if (> rep-cnt 0) 28.0 0.0)
                         (if (> views 0) 36.0 0.0)))
             (text-1line-p (and (not (string-match-p "\n" body-txt))
                                (<= (length body-txt) 80)))
             (body-px (if text-1line-p
                          (egaf-telegram-ui--measure-px body-txt 13.5 'normal sans)
                        max-bw))
             (name-px (if show-name
                          (+ (egaf-telegram-ui--measure-px sender-name 12.5 'bold sans)
                             (if (string-empty-p sender-rank)
                                 0.0
                               (+ 28.0 (egaf-telegram-ui--measure-px sender-rank 10.5 'medium sans))))
                        0.0))
             (fwd-px (if (not (string-empty-p fwd-from))
                         (+ 96.0 (egaf-telegram-ui--measure-px fwd-from 11.5 'semibold sans))
                       0.0))
             (quote-px
              (if (consp rep)
                  (let* ((ra (or (plist-get rep :author) ""))
                         (rf (or (plist-get rep :forward_from) ""))
                         (rt (or (plist-get rep :text) ""))
                         (th-p (egaf-telegram-api-file-exists-p (plist-get rep :thumb)))
                         (top-w (+ (egaf-telegram-ui--measure-px ra 12.0 'bold sans)
                                   (if (string-empty-p rf)
                                       0.0
                                     (+ 18.0 (egaf-telegram-ui--measure-px rf 12.0 'bold sans)))))
                         (bot-w (egaf-telegram-ui--measure-px
                                 (substring rt 0 (min 56 (length rt))) 12.0 'normal sans)))
                    (+ 42.0 (if th-p 44.0 0.0) (max top-w bot-w)))
                0.0))
             (inner-max (- max-bw 23.0))
             (inline-fit-p
              (and (equal kind "text")
                   text-1line-p
                   (null lp)
                   (null reactions)
                   (null inline-kb)
                   (<= (+ body-px meta-px 12.0) inner-max)))
             (hug-bw
              (when (equal kind "text")
                (min max-bw
                     (if (and inline-fit-p (null lp))
                         (max 86.0 (+ 24.0 (max name-px fwd-px quote-px (+ body-px meta-px 12.0))))
                       max-bw))))
             (radii (if (or sticker-p vnote-p) 0.0
                      (egaf-telegram-ui--bubble-radii align-right first-in-run last-in-run)))
             (mosaic-w (min (- max-bw 4.0) 436.0))
             (album-inline-cap-p
              (and edge-media-p has-cap text-1line-p (null reactions)
                   (<= (+ body-px meta-px 14.0) (- mosaic-w 20.0))))
             (select-click-fn
              (when select-mode-p
                (lambda (_e)
                  (egaf-telegram-api-toggle-mark-message app mid))))
             (dbl-reply-fn
              (lambda (ev)
                (egaf-stop-propagation ev)
                (unless select-mode-p
                  (egaf-batch
                    (egaf-set app :editing-msg nil)
                    (egaf-set app :reply-to msg))
                  (egaf-focus app 'tg-composer-input))))
             (ctx-menu-fn
              (lambda (ev)
                (egaf-stop-propagation ev)
                (egaf-telegram-ui--message-context-menu app ev msg)))
             (bubble-node
              (cond
               (vnote-p
                (egaf-telegram-ui--render-video-note-payload app st msg cnt))
               (sticker-p
                (egaf-hstack
                 :no-stretch t :gap 6.0 :align 'end
                 :cursor (if select-mode-p 'hand 'default)
                 :on-click select-click-fn
                 :on-double-click dbl-reply-fn
                 :on-context-menu ctx-menu-fn
                 (let ((spath (egaf-telegram-ui--item-thumb-path cnt))
                       (sz (if (equal kind "animated_emoji") 120.0 156.0)))
                   (if spath
                       (egaf-image spath :width sz :height sz :fit 'contain)
                     (egaf-box :width 96.0 :height 96.0 :radius 16.0
                               :bg (egaf-telegram-ui--incoming-bubble-bg app st)
                               :align 'center :justify 'center
                       (egaf-text (or (plist-get cnt :emoji) "✨") :size 48.0 :ellipsis nil))))
                 (egaf-box :height 20.0 :padding '(0 7) :radius 999.0
                           :bg "#00000080" :align 'center :justify 'center :flex-shrink 0.0
                   (egaf-telegram-ui--render-meta-cluster app st mid msg "#FFFFFF" "#FFFFFF"))))
               ((and inline-fit-p (null entities) (null rep) (not show-name) (string-empty-p fwd-from))
                (egaf-hstack
                 :no-stretch t :max-width max-bw :overflow 'hidden
                 :padding '(7 11 7 12) :gap 11.0 :align 'end
                 :bg bg :radius radii
                 :cursor (if select-mode-p 'hand 'default)
                 :on-click select-click-fn
                 :on-double-click dbl-reply-fn
                 :on-context-menu ctx-menu-fn
                 (egaf-text body-txt :size 13.5 :color fg :ellipsis nil)
                 (egaf-telegram-ui--render-meta-cluster app st mid msg meta-col chk-col)))
               (t
                (egaf-vstack
                 :no-stretch t
                 :width hug-bw
                 :max-width max-bw
                 :overflow 'hidden
                 :padding (if edge-media-p '(2 2 2 2) '(7 11 6 12))
                 :gap (if edge-media-p 0.0 4.0)
                 :bg bg :radius radii
                 :cursor (if select-mode-p 'hand 'default)
                 :on-click select-click-fn
                 :on-double-click dbl-reply-fn
                 :on-context-menu ctx-menu-fn
                 (when (and show-name (not edge-media-p))
                   (if (string-empty-p sender-rank)
                       (egaf-text sender-name :size 12.5 :weight 'bold
                                  :color sender-col :max-lines 1 :ellipsis t)
                     (egaf-hstack :width 'fill :gap 8.0 :align 'center :justify 'between :overflow 'hidden
                       (egaf-text sender-name :size 12.5 :weight 'bold
                                  :color sender-col :max-lines 1 :ellipsis t)
                       (egaf-box :height 17.0 :padding '(0 7) :radius 999.0 :flex-shrink 0.0
                                 :bg (if dark-p "#2A3E33" "#DCFCE7")
                                 :align 'center :justify 'center
                         (egaf-text sender-rank :size 10.5 :weight 'medium
                                    :color (if dark-p "#7DE0A6" "#15803D") :ellipsis nil)))))
                 (when (and (not (string-empty-p fwd-from)) (not edge-media-p))
                   (let ((fcol (if (and out-p dark-p) "#A6DCFF" ac)))
                     (egaf-hstack :gap 4.0 :align 'center :no-stretch t :overflow 'hidden
                       (egaf-text "Forwarded from" :size 11.5 :color fcol
                                  :flex-shrink 0.0 :ellipsis nil)
                       (egaf-text fwd-from :size 11.5 :weight 'semibold
                                  :color fcol :max-lines 1 :ellipsis t))))
                 (when (and (consp rep) (not edge-media-p))
                   (egaf-telegram-ui--render-reply-quote app st mid rep out-p))
                 (pcase kind
                   ("album"
                    (egaf-zstack :width mosaic-w
                      (egaf-telegram-ui--render-album-mosaic
                       app st msg cnt mosaic-w has-cap revealed-spoilers)
                      (unless has-cap
                        (egaf-box :position 'absolute :right 8.0 :bottom 8.0
                                  :height 20.0 :padding '(0 7) :radius 999.0
                                  :bg "#00000088" :align 'center :justify 'center
                          (egaf-telegram-ui--render-meta-cluster app st mid msg "#FFFFFF" "#FFFFFF")))))
                   ((or "photo" "video" "animation")
                    (egaf-telegram-ui--render-photo-or-video-payload
                     app st msg cnt (- max-bw 4.0) has-cap revealed-spoilers))
                   ((or "voice" "audio")
                    (egaf-telegram-ui--render-voice-payload
                     app st msg cnt (- max-bw 24.0)
                     voice-active-p voice-playing voice-pos voice-spd
                     fg meta-col out-p))
                   ("document"
                    (egaf-telegram-ui--render-document-payload
                     app st msg cnt (- max-bw 24.0) fg meta-col out-p))
                   ("poll"
                    (egaf-telegram-ui--render-poll-payload
                     app st msg cnt (- max-bw 24.0) fg meta-col))
                   ("contact"
                    (egaf-telegram-ui--render-contact-payload
                     app st cnt (- max-bw 24.0) fg meta-col))
                   ("location"
                    (egaf-telegram-ui--render-location-payload
                     st cnt (- max-bw 24.0) fg meta-col ac))
                   ("dice"
                    (egaf-telegram-ui--render-dice-payload cnt fg meta-col))
                   ("call"
                    (egaf-telegram-ui--render-call-payload msg cnt fg meta-col)))
                 (cond
                  (inline-fit-p
                   (egaf-hstack :width 'fill :gap 10.0 :align 'end :justify 'between :overflow 'hidden
                     (if entities
                         (egaf-box :flex 1.0 :overflow 'hidden
                           (egaf-telegram-ui--render-formatted-line
                            app st mid body-txt 0 (length body-txt) entities fg revealed-spoilers))
                       (egaf-text body-txt :size 13.5 :color fg :ellipsis nil))
                     (egaf-telegram-ui--render-meta-cluster app st mid msg meta-col chk-col)))
                  (album-inline-cap-p
                   (egaf-hstack :width mosaic-w :padding '(7 10 6 10) :gap 10.0
                                :align 'end :justify 'between :overflow 'hidden
                     (if entities
                         (egaf-box :flex 1.0 :overflow 'hidden
                           (egaf-telegram-ui--render-formatted-line
                            app st mid body-txt 0 (length body-txt) entities fg revealed-spoilers))
                       (egaf-text body-txt :size 13.5 :color fg :max-lines 1 :ellipsis t))
                     (egaf-telegram-ui--render-meta-cluster app st mid msg meta-col chk-col)))
                  ((or has-cap (not edge-media-p))
                   (egaf-vstack
                    :width (if edge-media-p mosaic-w 'fill)
                    :padding (if edge-media-p '(6 10 5 10) 0.0)
                    :gap 4.0 :overflow 'hidden
                    (when (and has-cap (not (equal kind "poll")))
                      (egaf-telegram-ui--render-formatted-text
                       app st mid body-txt entities fg revealed-spoilers))
                    (when (and (consp lp) (not (string-empty-p (or (plist-get lp :title) ""))))
                      (let* ((url (or (plist-get lp :url) ""))
                             (lp-th-obj (plist-get lp :thumb))
                             (lp-th-path (and (consp lp-th-obj) (plist-get lp-th-obj :path)))
                             (has-lp-img (egaf-telegram-api-file-exists-p lp-th-path))
                             (nat-lp (and has-lp-img (egaf--image-natural-size lp-th-path)))
                             (lp-nw (float (or (car-safe nat-lp) (plist-get lp :thumb_w) 0)))
                             (lp-nh (float (or (cdr-safe nat-lp) (plist-get lp :thumb_h) 0)))
                             (large-lp-p
                              (and has-lp-img
                                   (> lp-nw 0.0) (> lp-nh 0.0)
                                   (or (egaf-telegram-api--json-bool (plist-get lp :large_media))
                                       (and (>= lp-nw 400.0) (>= (/ lp-nw lp-nh) 1.35)))))
                             (card-inner-w (max 160.0 (- max-bw 48.0)))
                             (banner-h (when large-lp-p
                                         (max 96.0 (min 240.0 (* card-inner-w (/ lp-nh lp-nw))))))
                             (lbar (if (and out-p dark-p) "#8DD0FF" ac))
                             (lbg (if (and out-p dark-p)
                                      "#FFFFFF14"
                                    (egaf-color-alpha ac 0.11))))
                        (egaf-hstack
                         :width 'fill :padding '(6 9) :gap 8.0 :radius 7.0
                         :bg lbg
                         :cursor (unless (string-empty-p url) 'hand) :overflow 'hidden
                         :on-click (unless (string-empty-p url)
                                     (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (browse-url url)))
                         (egaf-box :width 2.5 :height 'fill :min-height 40.0 :radius 2.0 :flex-shrink 0.0
                                   :bg lbar)
                         (egaf-vstack :flex 1.0 :gap 3.0 :overflow 'hidden
                           (egaf-hstack :width 'fill :gap 10.0 :align 'start :overflow 'hidden
                             (egaf-vstack :flex 1.0 :gap 2.5 :overflow 'hidden
                               (unless (string-empty-p (or (plist-get lp :site_name) ""))
                                 (egaf-text (plist-get lp :site_name) :size 11.2 :weight 'bold
                                            :color lbar :max-lines 1 :ellipsis t))
                               (egaf-text (plist-get lp :title) :size 12.5 :weight 'semibold
                                          :color fg :max-lines 2 :ellipsis t)
                               (unless (string-empty-p (or (plist-get lp :description) ""))
                                 (egaf-text (plist-get lp :description) :size 11.8 :line-height 1.35
                                            :color (if (and out-p dark-p) "#DAE9F8" fg)
                                            :max-lines 3 :ellipsis t)))
                             (when (and has-lp-img (not large-lp-p))
                               (egaf-image lp-th-path :width 54.0 :height 54.0
                                           :radius 6.0 :fit 'cover :flex-shrink 0.0)))
                           (when (and has-lp-img large-lp-p)
                             (egaf-image lp-th-path :width 'fill :height banner-h
                                         :radius 6.0 :fit 'contain))))))
                    (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center :justify 'between
                      (or (egaf-telegram-ui--render-reactions-row app st cl msg reactions fg)
                          (egaf-spacer))
                      (egaf-telegram-ui--render-meta-cluster app st mid msg meta-col chk-col))))))))))
        (egaf-hstack
         :key (format "msg-%s" mid)
         :id (intern (format "tg-msg-%s" mid))
         :width 'fill
         :padding (list (if first-in-run 7.0 1.5) 18.0 1.5 16.0)
         :gap 9.0
         :align 'end
         :justify (if align-right 'end 'start)
         :cursor (if select-mode-p 'hand 'default)
         :bg (cond (marked-p (egaf-color-alpha ac 0.12))
                   (flash-p  (egaf-color-alpha ac 0.16)))
         :on-click select-click-fn
         :on-double-click dbl-reply-fn
         :on-context-menu ctx-menu-fn
         (when select-mode-p
           (egaf-box :width 20.0 :height 20.0 :radius 999.0 :flex-shrink 0.0
                     :bg (if marked-p ac 'transparent)
                     :border (if marked-p ac (egaf-telegram-ui--muted-col app st))
                     :border-width 1.5
                     :align 'center :justify 'center :cursor 'hand
                     :on-click (lambda (ev)
                                 (egaf-stop-propagation ev)
                                 (egaf-telegram-api-toggle-mark-message app mid))
             (when marked-p
               (egaf-icon 'check :size 11.0 :color "#FFFFFF"))))
         (when show-av-col
           (if last-in-run
               (egaf-telegram-ui--avatar
                sender-id av-title av-path 34.0 st nil nil
                (lambda (ev)
                  (egaf-stop-propagation ev)
                  (when (> sender-id 0)
                    (egaf-telegram-api-open-user-chat cl app sender-id)))
                (format "av-m-%s" mid))
             (egaf-box :width 34.0 :height 1.0 :flex-shrink 0.0)))
         (if (null inline-kb)
             bubble-node
           (egaf-vstack :no-stretch t :gap 3.0
             bubble-node
             (egaf-telegram-ui--render-inline-keyboard
              app st msg inline-kb (or hug-bw max-bw)))))))))

(defun egaf-telegram-ui--render-message-cached (app st msg chat-kind me pane-w
                                                    first-in-run last-in-run
                                                    flash-p select-mode-p marked-p
                                                    revealed-spoilers
                                                    voice-active-p voice-playing voice-pos voice-spd
                                                    theme font-preset)
  "Return O(1) memoized VNode subtree for MSG, preserving `eq' identity."
  (let* ((mid (plist-get msg :id))
         (msg-spoilers (when revealed-spoilers
                         (let ((p1 (format "%s:" mid))
                               (p2 (format "media:%s:" mid)))
                           (cl-remove-if-not
                            (lambda (s)
                              (or (string-prefix-p p1 s) (string-prefix-p p2 s)))
                            revealed-spoilers))))
         (voice-sig (when voice-active-p
                      (list voice-playing (round (* (or voice-pos 0.0) 5.0)) voice-spd)))
         (cache-key (list msg chat-kind first-in-run last-in-run
                          flash-p select-mode-p marked-p msg-spoilers voice-sig
                          theme font-preset (round (/ (float pane-w) 4.0))))
         (hit (gethash cache-key egaf-telegram-ui--bubble-cache)))
    (or hit
        (let ((built (egaf-telegram-ui--build-message-bubble
                      app st msg chat-kind me pane-w
                      first-in-run last-in-run
                      flash-p select-mode-p marked-p
                      msg-spoilers
                      voice-active-p voice-playing voice-pos voice-spd)))
          (when (> (hash-table-count egaf-telegram-ui--bubble-cache) 600)
            (clrhash egaf-telegram-ui--bubble-cache))
          (puthash cache-key built egaf-telegram-ui--bubble-cache)
          built))))

;;;; Isolated Conversation Header, Voice Pill, Timeline & Composer Components

(egaf-defcomponent egaf-telegram-ui--voice-pill-comp (&key st)
  "Isolated header voice playback pill so 5 Hz ticks never rebuild header."
  (let* ((app (egaf-use-app))
         (v-msg (egaf-get app :voice-msg)))
    (if (null v-msg)
        (egaf-box :width 0.0 :height 0.0)
      (let ((cl (egaf-untracked (egaf-get app :client)))
            (v-playing (egaf-get app :voice-playing))
            (v-pos (egaf-get app :voice-pos))
            (ic-col (egaf-style-get st :text-muted)))
        (egaf-hstack :height 28.0 :padding '(0 8) :gap 6.0 :radius 999.0
                     :flex-shrink 0.0 :align 'center
                     :bg (egaf-color-alpha (egaf-style-get st :accent) 0.14)
          (egaf-box :width 20.0 :height 20.0 :radius 999.0
                    :bg (egaf-style-get st :accent)
                    :align 'center :justify 'center :cursor 'hand
                    :on-click (lambda (_e) (egaf-telegram-api-toggle-voice cl app v-msg))
            (egaf-icon (if v-playing 'pause 'play) :size 10.0 :color "#FFFFFF"))
          (egaf-text (format "Voice · %s" (egaf-telegram-api-format-duration v-pos))
                     :size 11.0 :font "tabular" :color (egaf-style-get st :accent)
                     :ellipsis nil)
          (egaf-box :width 18.0 :height 18.0 :radius 999.0 :cursor 'hand
                    :align 'center :justify 'center
                    :on-click (lambda (_e) (egaf-telegram-api-stop-voice cl app))
            (egaf-icon 'close :size 9.5 :color ic-col)))))))

(egaf-defcomponent egaf-telegram-ui--conv-header-comp (&key st narrow-p)
  "Isolated `56px' Conversation Header, Topics, Search, Pinned & Batch Bar."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (chat (egaf-get app :active-chat))
         (cid (plist-get chat :id))
         (title (or (plist-get chat :title) "Telegram"))
         (typing (or (plist-get chat :typing) ""))
         (subtitle (if (not (string-empty-p typing))
                       typing
                     (or (plist-get chat :subtitle) "")))
         (is-online (egaf-telegram-api--json-bool (plist-get chat :is_online)))
         (is-verified (egaf-telegram-api--json-bool (plist-get chat :is_verified)))
         (auto-read (egaf-get app :auto-read))
         (info-open (egaf-get app :info-open))
         (search-open (egaf-get app :chat-search-open))
         (pinned-msg (egaf-get app :pinned-message))
         (pinned-hidden (egaf-get app :pinned-hidden))
         (topics (egaf-get app :topics))
         (active-tid (or (egaf-get app :active-topic-id) 0))
         (marked-ids (egaf-get app :marked-msg-ids))
         (ic-col (egaf-style-get st :text-muted))
         (ac (egaf-telegram-ui--accent-col app st)))
    (egaf-vstack :width 'fill
      ;; 1. Clean 56px Header Bar (or Multi-Select Batch Action Bar!)
      (if (consp marked-ids)
          (egaf-hstack
           :id 'tg-batch-bar :width 'fill :height 56.0 :padding '(0 14) :gap 8.0
           :align 'center :justify 'between
           :bg (egaf-telegram-ui--chrome-bg app st)
           :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
           (egaf-text (format "%d selected" (length marked-ids))
                      :size 13.8 :weight 'bold :color ac :ellipsis nil)
           (egaf-hstack :gap 6.0 :align 'center
             (egaf-ui-button "Forward" :size 'xs :variant 'primary
                             :on-click (lambda (_e) (egaf-set app :forward-msg :batch)))
             (egaf-ui-button "Save" :size 'xs :variant 'secondary
                             :on-click (lambda (_e)
                                         (egaf-telegram-api-save-to-saved-messages cl app nil)))
             (egaf-ui-button "Copy" :size 'xs :variant 'secondary
                             :on-click (lambda (_e) (egaf-telegram-api-batch-copy-marked app)))
             (egaf-ui-button "Delete" :size 'xs :variant 'danger
                             :on-click (lambda (_e)
                                         (egaf-telegram-api-batch-delete-marked cl app)))
             (egaf-ui-button "Cancel" :size 'xs :variant 'ghost
                             :on-click (lambda (_e) (egaf-set app :marked-msg-ids nil)))))
        (egaf-hstack
         :id 'tg-conv-header :width 'fill :height 56.0 :padding '(0 10 0 18) :gap 10.0
         :align 'center :overflow 'hidden
         :bg (egaf-telegram-ui--chrome-bg app st)
         :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
         (when narrow-p
           (egaf-ui-icon-button
            'chevron-left :id 'tg-btn-back-chats :size 32.0 :variant 'ghost
            :tooltip "Back to Chat List (ESC)"
            :on-click (lambda (_e) (egaf-set app :mobile-pane 'chats))))
         (egaf-vstack
          :id 'tg-btn-header-profile
          :flex 1.0 :gap 2.0 :overflow 'hidden :cursor 'hand
          :on-click (lambda (_e)
                      (let ((next (not (egaf-untracked (egaf-get app :info-open)))))
                        (egaf-set app :info-open next)
                        (when next
                          (egaf-telegram-api-load-chat-info cl app cid))))
          (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
            (egaf-text title :size 14.5 :weight 'bold
                       :color (egaf-telegram-ui--text-col app st) :max-lines 1 :ellipsis t)
            (when is-verified
              (egaf-box :width 15.0 :height 15.0 :radius 999.0 :flex-shrink 0.0
                        :bg ac :align 'center :justify 'center
                (egaf-icon 'check :size 9.5 :color "#FFFFFF")))
            (unless auto-read
              (egaf-ui-badge "Ghost" :variant 'neutral :size 'xs :style st)))
          (unless (string-empty-p subtitle)
            (egaf-text subtitle :size 12.0
                       :color (if (or (not (string-empty-p typing)) is-online)
                                  ac
                                (egaf-telegram-ui--muted-col app st))
                       :max-lines 1 :ellipsis t)))
         (unless narrow-p
           (egaf-telegram-ui--voice-pill-comp :key 'tg-voice-pill :st st))
         (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
           (egaf-box
            :id 'tg-btn-chat-search :width 36.0 :height 36.0 :radius 8.0
            :align 'center :justify 'center :cursor 'hand
            :tooltip "Search messages (C-c s)"
            :bg (when search-open (egaf-style-get st :surface-2))
            :hover (list :bg (egaf-style-get st :surface-hover))
            :on-click (lambda (_e)
                        (let ((next (not (egaf-untracked (egaf-get app :chat-search-open)))))
                          (egaf-set app :chat-search-open next)
                          (when next (egaf-focus app 'tg-in-chat-search))))
            (egaf-icon 'search :size 17.0
                       :color (if search-open (egaf-style-get st :accent) ic-col)))
           (egaf-box
            :id 'tg-btn-info :width 36.0 :height 36.0 :radius 8.0
            :align 'center :justify 'center :cursor 'hand
            :tooltip "Toggle Chat Info (i)"
            :bg (when info-open (egaf-style-get st :surface-2))
            :hover (list :bg (egaf-style-get st :surface-hover))
            :on-click (lambda (_e)
                        (let ((next (not (egaf-untracked (egaf-get app :info-open)))))
                          (egaf-set app :info-open next)
                          (egaf-telegram-api-save-settings app)
                          (when next (egaf-telegram-api-load-chat-info cl app cid))))
            (egaf-telegram-ui--icon-sidebar
             18.5 (if info-open (egaf-style-get st :accent) ic-col) 'tg-hdr-sb))
           (egaf-box
            :id 'tg-btn-chat-more :width 36.0 :height 36.0 :radius 8.0
            :align 'center :justify 'center :cursor 'hand
            :tooltip "Chat menu"
            :hover (list :bg (egaf-style-get st :surface-hover))
            :on-click
            (lambda (ev)
              (egaf-ui-popup-menu
               app ev
               (list
                (list "Open Shared Media Gallery"
                      (lambda ()
                        (when-let* ((mm (cl-find-if
                                         (lambda (m)
                                           (member (plist-get (plist-get m :content) :kind)
                                                   '("photo" "video" "animation" "video_note" "album")))
                                         (reverse (egaf-untracked (egaf-get app :messages))))))
                          (egaf-telegram-api-open-media-viewer cl app mm 0)))
                      :icon 'play)
                (list (if auto-read "Enable Stealth Ghost Read" "Enable Auto-Read Receipts")
                      (lambda ()
                        (egaf-update app :auto-read #'not)
                        (egaf-telegram-api-save-settings app))
                      :icon 'info :shortcut "G")
                (list "Mark All Messages Read"
                      (lambda ()
                        (egaf-telegram-api-call
                         cl "mark_read" (list :chat_id cid)
                         (lambda (_ok _d _e)
                           (egaf-set app :last-read-inbox-id 0)
                           (egaf-telegram-api-notify app "Marked as read" 'success 1.5))))
                      :icon 'check :shortcut "R")
                (list "Open Chat in Emacs Buffer"
                      (lambda () (egaf-telegram-chat-buffer))
                      :icon 'list :shortcut "E")
                (list "Insert Org tg: Link"
                      (lambda () (egaf-telegram-org-insert-link))
                      :icon 'info :shortcut "O")
                'separator
                (list "Preferences & Proxy Settings"
                      (lambda () (egaf-set app :settings-modal-open t))
                      :icon 'sliders :shortcut "S"))))
            (egaf-telegram-ui--icon-more-vert 18.5 ic-col 'tg-hdr-more)))))
      ;; 2. Forum Topics Strip
      (when (consp topics)
        (egaf-hstack
         :id 'tg-topics-bar :width 'fill :padding '(5 14) :gap 6.0 :wrap t :align 'center
         :bg (egaf-style-get st :surface-chrome)
         :border-bottom (egaf-style-get st :border-subtle) :border-width 1.0
         (egaf-ui-button "All Topics" :id 'tg-topic-0 :size 'xs
                         :variant (if (= active-tid 0) 'secondary 'ghost)
                         :active (= active-tid 0)
                         :on-click (lambda (_e) (egaf-telegram-api-select-chat cl app cid 0)))
         (mapcar
          (lambda (tp)
            (let ((tid (plist-get tp :id))
                  (tname (concat "# " (or (plist-get tp :name) "Topic")))
                  (tunread (or (plist-get tp :unread_count) 0)))
              (egaf-ui-button tname
                              :id (intern (format "tg-topic-%s" tid))
                              :size 'xs
                              :variant (if (= active-tid tid) 'secondary 'ghost)
                              :active (= active-tid tid)
                              :badge (when (> tunread 0) tunread)
                              :on-click (lambda (_e)
                                          (egaf-telegram-api-select-chat cl app cid tid)))))
          topics)))
      ;; 3. In-Chat Search Bar
      (when search-open
        (let* ((hits (egaf-get app :chat-search-hits))
               (hcnt (length hits))
               (hidx (or (egaf-get app :chat-search-idx) 0)))
          (egaf-hstack
           :id 'tg-in-chat-search-row :width 'fill :height 40.0 :padding '(0 14) :gap 8.0
           :align 'center
           :bg (egaf-style-get st :surface-chrome)
           :border-bottom (egaf-style-get st :border-subtle) :border-width 1.0
           (egaf-ui-search-bar
            :id 'tg-in-chat-search-bar :input-id 'tg-in-chat-search
            :bind :chat-search-query :flex 1.0 :height 28.0
            :placeholder "Find messages in this chat…"
            :keycap nil :debounce 0.15
            :on-change (lambda (q) (egaf-telegram-api-search-in-chat cl app q)))
           (egaf-text (if (> hcnt 0) (format "%d / %d" (1+ hidx) hcnt) "0 results")
                      :size 11.5 :font "tabular" :flex-shrink 0.0
                      :color ic-col :ellipsis nil)
           (egaf-ui-icon-button
            'chevron-up :size 26.0 :variant 'ghost
            :on-click (lambda (_e)
                        (when (> hcnt 0)
                          (let* ((nxt (mod (1+ hidx) hcnt))
                                 (mid (plist-get (nth nxt hits) :id)))
                            (egaf-set app :chat-search-idx nxt)
                            (egaf-telegram-api-flash-message app mid)))))
           (egaf-ui-icon-button
            'close :size 26.0 :variant 'ghost
            :on-click (lambda (_e) (egaf-set app :chat-search-open nil))))))
      ;; 4. Pinned Message Banner
      (when (and (consp pinned-msg) (not pinned-hidden))
        (let ((pmid (plist-get pinned-msg :id)))
          (egaf-hstack
           :id 'tg-pinned-banner :width 'fill :height 42.0 :padding '(0 14) :gap 10.0
           :align 'center :overflow 'hidden
           :bg (egaf-telegram-ui--chrome-bg app st)
           :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
           :cursor 'hand
           :on-click (lambda (_e)
                       (when pmid
                         (egaf-telegram-api-flash-message app pmid)))
           (egaf-vstack :gap 2.5 :flex-shrink 0.0 :align 'center
             (egaf-box :width 2.5 :height 13.0 :radius 1.5 :bg ac)
             (egaf-box :width 2.5 :height 11.0 :radius 1.5 :bg (egaf-color-alpha ac 0.35)))
           (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
             (egaf-text "Pinned message" :size 11.5 :weight 'bold
                        :color ac :ellipsis nil)
             (egaf-text (or (plist-get pinned-msg :preview) "")
                        :size 12.5 :color (egaf-telegram-ui--text-col app st)
                        :max-lines 1 :ellipsis t))
           (egaf-box
            :width 26.0 :height 26.0 :radius 6.0 :flex-shrink 0.0
            :align 'center :justify 'center :cursor 'hand
            :tooltip "Hide pinned banner"
            :hover (list :bg (egaf-telegram-ui--hover-bg app st))
            :on-click (lambda (ev)
                        (egaf-stop-propagation ev)
                        (egaf-set app :pinned-hidden t))
            (egaf-telegram-ui--icon-pin 14.5 ic-col 'tg-pin-ban-ic))))))))

(egaf-defcomponent egaf-telegram-ui--timeline-comp (&key st pane-w)
  "Isolated Message Stream with O(1) per-bubble memoization & floating `↓' FAB."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (chat (egaf-get app :active-chat))
         (chat-kind (or (plist-get chat :kind) "private"))
         (me (egaf-get app :me))
         (theme (egaf-get app :theme 'emacs))
         (font-preset (egaf-get app :font-preset 'system))
         (all-msgs (egaf-get app :messages))
         (msg-limit (max 16 (or (egaf-get app :msg-limit) 60)))
         (total-msgs (length all-msgs))
         (hidden-local (> total-msgs msg-limit))
         (msgs (if hidden-local (last all-msgs msg-limit) all-msgs))
         (lread-id (or (egaf-get app :last-read-inbox-id) 0))
         (has-older (egaf-get app :has-older))
         (older-loading (egaf-get app :older-loading))
         (flash-mid (egaf-get app :flash-msg-id))
         (marked-ids (egaf-get app :marked-msg-ids))
         (select-mode-p (consp marked-ids))
         (revealed-spoilers (egaf-get app :revealed-spoilers))
         (scrolled-up (egaf-get app :scrolled-up))
         (v-msg (egaf-get app :voice-msg))
         (v-mid (and v-msg (plist-get v-msg :id)))
         (v-playing (when v-mid (egaf-get app :voice-playing)))
         (v-pos (when v-mid (egaf-get app :voice-pos)))
         (v-spd (when v-mid (egaf-get app :voice-speed)))
         (group-p (member chat-kind '("group" "supergroup")))
         (chan-p (equal chat-kind "channel"))
         (wide-left-p (and (>= pane-w 720.0) (or group-p chan-p)))
         (vec (vconcat msgs))
         (n (length vec))
         (unread-inserted nil)
         (timeline-nodes nil))
    (cl-loop
     for i from 0 below n
     for m = (aref vec i)
     for mid = (plist-get m :id)
     for prev-m = (and (> i 0) (aref vec (1- i)))
     for next-m = (and (< (1+ i) n) (aref vec (1+ i)))
     for d = (or (plist-get m :date) 0)
     for prev-d = (or (and prev-m (plist-get prev-m :date)) 0)
     for next-d = (or (and next-m (plist-get next-m :date)) 0)
     for tmeta = (egaf-telegram-api-time-meta d)
     for day-k = (nth 0 tmeta)
     for day-pill = (nth 1 tmeta)
     for prev-day-k = (if (> prev-d 0) (nth 0 (egaf-telegram-api-time-meta prev-d)) "")
     for next-day-k = (if (> next-d 0) (nth 0 (egaf-telegram-api-time-meta next-d)) "")
     for new-day-p = (and (not (string-empty-p day-k)) (not (string= day-k prev-day-k)))
     for next-new-day-p = (and next-m (not (string-empty-p next-day-k)) (not (string= day-k next-day-k)))
     for is-svc = (equal (plist-get (plist-get m :content) :kind) "service")
     for prev-svc = (and prev-m (equal (plist-get (plist-get prev-m :content) :kind) "service"))
     for next-svc = (and next-m (equal (plist-get (plist-get next-m :content) :kind) "service"))
     for need-unread-bar = (and (not unread-inserted)
                                (> lread-id 0)
                                (> (or mid 0) lread-id)
                                (not (egaf-telegram-api--json-bool (plist-get m :is_outgoing))))
     do
     (when new-day-p
       (push
        (egaf-hstack :key (format "day-%s-%s" day-k mid)
                     :width (if wide-left-p 548.0 'fill)
                     :padding '(10 0 6 0) :justify 'center
          (egaf-box :padding '(4 12) :radius 999.0
                    :bg (egaf-telegram-ui--incoming-bubble-bg app st)
            (egaf-text day-pill
                       :size 11.5 :weight 'bold
                       :color (egaf-telegram-ui--text-col app st) :ellipsis nil)))
        timeline-nodes))
     (when need-unread-bar
       (setq unread-inserted t)
       (push
        (egaf-box :key (format "unread-bar-%s" mid)
                  :id 'tg-unread-divider
                  :width 'fill :height 28.0 :margin '(6 0 4 0)
                  :bg (egaf-telegram-ui--incoming-bubble-bg app st)
                  :align 'center :justify 'center
          (egaf-text "Unread messages" :size 12.0 :weight 'semibold
                     :color (egaf-telegram-ui--accent-col app st) :ellipsis nil))
        timeline-nodes))
     (let* ((sid (plist-get m :sender_id))
            (out-p (egaf-telegram-api--json-bool (plist-get m :is_outgoing)))
            (first-in-run
             (or is-svc new-day-p need-unread-bar (null prev-m) prev-svc
                 (not (eql sid (plist-get prev-m :sender_id)))
                 (not (eq out-p (egaf-telegram-api--json-bool (plist-get prev-m :is_outgoing))))
                 (> (abs (- d prev-d)) 300)))
            (next-will-unread
             (and (not unread-inserted)
                  next-m (> lread-id 0)
                  (> (or (plist-get next-m :id) 0) lread-id)
                  (not (egaf-telegram-api--json-bool (plist-get next-m :is_outgoing)))))
            (last-in-run
             (or is-svc (null next-m) next-svc next-new-day-p next-will-unread
                 (not (eql sid (plist-get next-m :sender_id)))
                 (not (eq out-p (egaf-telegram-api--json-bool (plist-get next-m :is_outgoing))))
                 (> (abs (- next-d d)) 300))))
       (push (egaf-telegram-ui--render-message-cached
              app st m chat-kind me pane-w
              first-in-run last-in-run
              (and flash-mid (eql mid flash-mid))
              select-mode-p
              (and select-mode-p (not (null (memql mid marked-ids))))
              revealed-spoilers
              (and v-mid (eql mid v-mid))
              v-playing v-pos v-spd
              theme font-preset)
             timeline-nodes)))
    (egaf-zstack :flex 1.0 :width 'fill
      (egaf-scroll :scroll-id 'tg-msg-scroll :width 'fill :height 'fill
        (egaf-vstack :width 'fill :padding '(10 0 12 0) :gap 0.0
          (when (or hidden-local has-older)
            (egaf-hstack :width (if wide-left-p 548.0 'fill)
                         :padding '(4 0 10 0) :justify 'center
              (egaf-ui-button
               (cond (older-loading "Loading history…")
                     (hidden-local (format "Show earlier messages (%d more)"
                                           (- total-msgs (length msgs))))
                     (t "Load older messages"))
               :id 'tg-btn-load-older :size 'xs :variant 'secondary :radius 999.0
               :disabled older-loading
               :on-click (lambda (_e)
                           (if hidden-local
                               (egaf-set app :msg-limit (+ msg-limit 30))
                             (egaf-telegram-api-load-older cl app))))))
          (nreverse timeline-nodes)
          (egaf-box :position 'absolute :width 0.0 :height 0.0 :pointer-events 'none
            (when (consp msgs)
              (egaf-dom-node
               :role 'collection :collection 'messages
               :title (format "Messages - %s" (or (plist-get chat :title) "Chat"))
               :items msgs
               :get-id (lambda (m i) (or (plist-get m :id) i))
               :editable t
               :on-commit (lambda (diff rollback)
                            (egaf-telegram-dom-commit-messages cl app diff rollback))
               :format-item (lambda (m idx)
                              (egaf-telegram-dom-format-message
                               m idx (egaf-untracked (egaf-get app :selected-msg-id))))
               :on-activate (lambda (m _id _idx)
                              (egaf-set app :selected-msg-id (plist-get m :id))
                              (egaf-set app :reply-to m)
                              (egaf-focus app 'tg-composer-input)))))))
      ;; Floating Bottom-Right `↓' Scroll-to-Bottom FAB Button (`Telegram.app' 1:1!)
      (when scrolled-up
        (let ((unread (or (plist-get chat :unread_count) 0))
              (ac (egaf-telegram-ui--accent-col app st)))
          (egaf-zstack
           :id 'tg-btn-scroll-bottom
           :position 'absolute :right 22.0 :bottom 18.0 :z 40
           :width 42.0 :height 42.0 :radius 999.0
           :bg (egaf-telegram-ui--chrome-bg app st)
           :border (egaf-telegram-ui--border-col app st) :border-width 1.0
           :shadow '(:blur 14.0 :dy 3.0 :color "#00000048")
           :align 'center :justify 'center :cursor 'hand
           :tooltip "Jump to latest message"
           :on-click (lambda (_e) (egaf-telegram-api-scroll-bottom app))
           (egaf-icon 'chevron-down :size 18.0 :color (egaf-telegram-ui--text-col app st))
           (when (> unread 0)
             (egaf-box :position 'absolute :left 12.0 :top -8.0
                       :min-width 19.0 :height 18.0 :padding '(0 5) :radius 999.0
                       :bg ac :align 'center :justify 'center
               (egaf-text (number-to-string unread) :size 10.0 :weight 'bold
                          :font "tabular" :color "#FFFFFF" :ellipsis nil)))))))))

(defconst egaf-telegram-ui--emoji-catalog
  '("👍" "❤️" "🔥" "🎉" "😂" "🙏" "✨" "🚀" "👀" "💯" "🤔" "👏"
    "🫡" "✅" "⚡" "🥳" "😍" "🤣" "😭" "😎" "🤝" "💡" "🎯" "🏆"
    "🙌" "💪" "🤩" "🫶" "😴" "🤯" "🫠" "😇" "🤗" "🫣" "😤" "🥹"
    "🌟" "💎" "📌" "📎" "💻" "🧠" "🛠️" "📦" "🎨" "🎵" "🎬" "📸")
  "Rich emoji palette in the composer `Emoji · Stickers · GIFs' picker.")

(defun egaf-telegram-ui--render-picker-panel (app st cl)
  "Render tabbed `Emoji · Stickers · GIFs' composer picker panel."
  (let* ((ptab (or (egaf-get app :picker-tab) 'emoji))
         (stickers (egaf-get app :picker-stickers))
         (gifs (egaf-get app :picker-gifs))
         (ac (egaf-telegram-ui--accent-col app st))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (bd (egaf-telegram-ui--border-col app st)))
    (egaf-vstack
     :id 'tg-emoji-strip :width 'fill
     :border-bottom bd :border-width 1.0
     ;; Tab Header: `Emoji' | `Stickers' | `GIFs'
     (egaf-hstack :width 'fill :height 34.0 :padding '(0 12) :gap 8.0 :align 'center
                  :border-bottom (egaf-style-get st :border-subtle) :border-width 1.0
       (mapcar
        (lambda (pair)
          (let* ((tid (car pair))
                 (lbl (cdr pair))
                 (act (eq ptab tid)))
            (egaf-box
             :key (format "pkt-%s" tid)
             :id (intern (format "tg-picker-tab-%s" tid))
             :height 24.0 :padding '(0 10) :radius 999.0 :cursor 'hand
             :bg (when act (egaf-color-alpha ac 0.18))
             :align 'center :justify 'center
             :on-click (lambda (_e)
                         (egaf-set app :picker-tab tid)
                         (when (and (memq tid '(stickers gifs))
                                    (null stickers) (null gifs))
                           (egaf-telegram-api-load-picker-media cl app)))
             (egaf-text lbl :size 11.8 :weight (if act 'bold 'medium)
                        :color (if act ac muted) :ellipsis nil))))
        '((emoji . "Emoji")
          (stickers . "Stickers")
          (gifs . "GIFs"))))
     (pcase ptab
       ('stickers
        (if (null stickers)
            (egaf-box :width 'fill :height 124.0 :align 'center :justify 'center
              (egaf-text "Loading recent & installed stickers…" :size 12.0 :color muted))
          (egaf-scroll :scroll-id 'tg-sticker-picker-sc :width 'fill :height 148.0
            (egaf-hstack :width 'fill :padding '(8 12) :gap 8.0 :wrap t
              (cl-loop
               for stk in stickers
               for sidx from 0
               for spath = (egaf-telegram-ui--item-thumb-path stk)
               collect
               (let ((s stk))
                 (egaf-box
                  :key (format "pk-stk-%d" sidx)
                  :id (intern (format "tg-pick-sticker-%d" sidx))
                  :width 58.0 :height 58.0 :radius 8.0
                  :align 'center :justify 'center :cursor 'hand
                  :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                  :on-click (lambda (_e) (egaf-telegram-api-send-sticker cl app s))
                  (if spath
                      (egaf-image spath :width 50.0 :height 50.0 :fit 'contain)
                    (egaf-text (or (plist-get s :emoji) "✨") :size 26.0 :ellipsis nil)))))))))
       ('gifs
        (if (null gifs)
            (egaf-box :width 'fill :height 124.0 :align 'center :justify 'center
              (egaf-text "No saved GIFs yet" :size 12.0 :color muted))
          (egaf-scroll :scroll-id 'tg-gif-picker-sc :width 'fill :height 148.0
            (egaf-hstack :width 'fill :padding '(8 12) :gap 8.0 :wrap t
              (cl-loop
               for gf in gifs
               for gidx from 0
               for gpath = (egaf-telegram-ui--item-thumb-path gf)
               collect
               (let ((g gf))
                 (egaf-zstack
                  :key (format "pk-gif-%d" gidx)
                  :id (intern (format "tg-pick-gif-%d" gidx))
                  :width 88.0 :height 64.0 :radius 7.0 :clip t
                  :bg (egaf-style-get st :surface-2)
                  :align 'center :justify 'center :cursor 'hand
                  :on-click (lambda (_e) (egaf-telegram-api-send-gif cl app g))
                  (if gpath
                      (egaf-image gpath :width 88.0 :height 64.0 :fit 'cover)
                    (egaf-text "GIF" :size 12.0 :weight 'bold :color fg)))))))))
       (_
        (egaf-scroll :scroll-id 'tg-emoji-picker-sc :width 'fill :height 118.0
          (egaf-hstack :width 'fill :padding '(8 12) :gap 5.0 :wrap t :align 'center
            (mapcar
             (lambda (em)
               (egaf-box
                :key (format "em-%s" em)
                :width 32.0 :height 30.0 :radius 6.0
                :align 'center :justify 'center :cursor 'hand
                :hover (list :bg (egaf-style-get st :surface-hover))
                :on-click (lambda (_e)
                            (egaf-set app :draft (concat (or (egaf-untracked (egaf-get app :draft)) "") em))
                            (egaf-focus app 'tg-composer-input))
                (egaf-text em :size 17.0 :ellipsis nil)))
             egaf-telegram-ui--emoji-catalog))))))))

(egaf-defcomponent egaf-telegram-ui--composer-comp (&key st)
  "Isolated `51px' Bottom Composer: typing touches 0 bubbles & 0 chat rows."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (can-send (egaf-get app :active-chat-can-send t))
         (is-muted (egaf-get app :active-chat-muted))
         (kind (or (egaf-get app :active-chat-kind) "private"))
         (cid (egaf-get app :active-chat-id))
         (uname (or (egaf-get app :active-chat-username) "")))
    (if (not can-send)
        (egaf-hstack
         :id 'tg-channel-footer :width 'fill :height 51.0 :padding '(0 16) :gap 12.0
         :align 'center :justify 'center
         :bg (egaf-telegram-ui--chrome-bg app st)
         :border-top (egaf-telegram-ui--border-col app st) :border-width 1.0
         (egaf-ui-button
          (if is-muted "UNMUTE" "MUTE")
          :id 'tg-btn-channel-mute :variant 'ghost :size 'sm
          :on-click (lambda (_e)
                      (egaf-telegram-api-call
                       cl "toggle_mute_chat"
                       (list :chat_id cid :mute (if is-muted :false t))
                       (lambda (_ok _d _e)
                         (when-let* ((chat (egaf-untracked (egaf-get app :active-chat))))
                           (let ((cp (copy-sequence chat)))
                             (plist-put cp :is_muted (not is-muted))
                             (egaf-batch
                               (egaf-telegram-api--sync-active-chat-meta app cp)))))))))
      (let* ((rep (egaf-get app :reply-to))
             (edit-m (egaf-get app :editing-msg))
             (emoji-open (egaf-get app :emoji-open))
             (silent-p (egaf-get app :silent-send))
             (draft-meta-sig
              (egaf-use-computed
               :draft-meta
               (lambda ()
                 (let ((d (or (egaf-get app :draft) "")))
                   (cons (not (string-empty-p (string-trim d)))
                         (min 5 (max 1 (length (split-string d "\n")))))))))
             (draft-meta (egaf-sig-get draft-meta-sig))
             (has-draft (car draft-meta))
             (line-cnt (cdr draft-meta))
             (ed-h (+ 34.0 (* (1- line-cnt) 18.0)))
             (cbg (egaf-telegram-ui--chrome-bg app st))
             (bd (egaf-telegram-ui--border-col app st))
             (fg (egaf-telegram-ui--text-col app st))
             (ac (egaf-telegram-ui--accent-col app st))
             (ic-col (egaf-telegram-ui--muted-col app st)))
        (egaf-vstack
         :id 'tg-composer-dock :width 'fill
         :bg cbg
         :border-top bd :border-width 1.0
         ;; 1. Reply / Edit Context Strip
         (when (or rep edit-m)
           (let ((target (or edit-m rep))
                 (is-ed (not (null edit-m))))
             (egaf-hstack
              :id 'tg-composer-context :width 'fill :height 38.0 :padding '(0 14) :gap 10.0
              :align 'center :overflow 'hidden
              :border-bottom (egaf-style-get st :border-subtle) :border-width 1.0
              (egaf-telegram-ui--icon-reply 16.0 ac)
              (egaf-box :width 2.5 :height 24.0 :radius 2.0 :flex-shrink 0.0 :bg ac)
              (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                (egaf-text (if is-ed
                               "Edit message"
                             (format "Reply to %s" (or (plist-get target :sender_name) "Message")))
                           :size 11.5 :weight 'bold :color ac
                           :max-lines 1 :ellipsis t)
                (egaf-text (or (plist-get target :preview) "")
                           :size 11.5 :color (egaf-style-get st :text-secondary)
                           :max-lines 1 :ellipsis t))
              (egaf-ui-icon-button
               'close :id 'tg-btn-cancel-reply :size 24.0 :variant 'ghost
               :on-click (lambda (_e)
                           (egaf-batch
                             (egaf-set app :reply-to nil)
                             (when is-ed
                               (egaf-set app :editing-msg nil)
                               (egaf-set app :draft ""))))))))
         ;; 2. Tabbed `Emoji · Stickers · GIFs' Picker Panel
         (when emoji-open
           (egaf-telegram-ui--render-picker-panel app st cl))
         ;; 3. Flush Borderless 51px Bar
         (egaf-hstack
          :width 'fill :min-height 51.0 :padding '(6 8) :gap 4.0 :align 'end
          ;; Paperclip Attachment Menu (`📎')
          (egaf-box
           :id 'tg-btn-attach :width 38.0 :height 38.0 :radius 8.0 :flex-shrink 0.0
           :align 'center :justify 'center :cursor 'hand
           :tooltip "Attach Photo, File, Clipboard Image, Poll, or Dice"
           :hover (list :bg (egaf-style-get st :surface-hover))
           :on-click
           (lambda (ev)
             (egaf-ui-popup-menu
              app ev
              (list
               (list "Send Photo or Video…"
                     (lambda ()
                       (let ((f (read-file-name "Send Telegram Photo/Video: " nil nil t)))
                         (when (and f (file-regular-p f))
                           (let ((ext (downcase (or (file-name-extension f) ""))))
                             (egaf-telegram-api-send-file
                              cl app f (egaf-untracked (egaf-get app :draft))
                              (member ext '("jpg" "jpeg" "png" "webp"))))
                           (egaf-set app :draft ""))))
                     :icon 'plus)
               (list "Send File / Document…"
                     (lambda ()
                       (let ((f (read-file-name "Send Telegram Document: " nil nil t)))
                         (when (and f (file-regular-p f))
                           (egaf-telegram-api-send-file cl app f (egaf-untracked (egaf-get app :draft)) nil)
                           (egaf-set app :draft ""))))
                     :icon 'download)
               (list "Paste Image from Clipboard"
                     (lambda () (egaf-telegram-api-paste-clipboard-image cl app))
                     :icon 'sparkles :shortcut "C-c C-v")
               (list "Create Poll…"
                     (lambda ()
                       (egaf-batch
                         (egaf-set app :poll-question "")
                         (egaf-set app :poll-opt-1 "")
                         (egaf-set app :poll-opt-2 "")
                         (egaf-set app :poll-opt-3 "")
                         (egaf-set app :poll-opt-4 "")
                         (egaf-set app :poll-modal-open t)))
                     :icon 'list)
               (list "Send Animated Dice 🎲"
                     (lambda () (egaf-telegram-api-send-dice cl app "🎲"))
                     :icon 'star)
               'separator
               (list "Edit Long Message in Emacs Buffer (C-c ')"
                     (lambda ()
                       (egaf-focus app 'tg-composer-input)
                       (egaf-dispatch-key app "C-c '"))
                     :icon 'sliders))))
           (egaf-telegram-ui--icon-paperclip 20.5 ic-col 'tg-ic-clip))
          ;; Public Supergroup `Send-As' User Avatar
          (when (and (equal kind "supergroup")
                     (not (string-empty-p uname))
                     (egaf-get app :me))
            (let ((me (egaf-get app :me)))
              (egaf-box :height 38.0 :padding '(0 2) :align 'center :justify 'center :flex-shrink 0.0
                (egaf-telegram-ui--avatar
                 (plist-get me :id) (plist-get me :name) (plist-get me :avatar)
                 28.0 st nil nil nil 'tg-send-as-av))))
          ;; Multiline Composer Input
          (egaf-box
           :flex 1.0 :override-keymap (egaf-telegram-ui--composer-override-keymap app)
           (egaf-editable
            :key 'tg-composer-ed
            :id 'tg-composer-input
            :multiline t :rows line-cnt
            :no-focus-ring t
            :width 'fill :height ed-h :padding '(8 6)
            :bind (egaf-bind app :draft)
            :placeholder (if silent-p "Write a silent message…" "Write a message...")
            :size 13.5 :color fg
            :placeholder-color ic-col
            :caret-color ac
            :bg cbg
            :border-width 0.0 :radius 0.0))
          ;; `[/]' Bot Commands Keycap
          (when (member kind '("group" "supergroup" "bot"))
            (egaf-box
             :id 'tg-btn-slash :width 36.0 :height 38.0 :radius 8.0 :flex-shrink 0.0
             :align 'center :justify 'center :cursor 'hand
             :tooltip "Bot commands (/)"
             :hover (list :bg (egaf-telegram-ui--hover-bg app st))
             :on-click (lambda (_e)
                         (egaf-focus app 'tg-composer-input)
                         (when (string-empty-p (or (egaf-untracked (egaf-get app :draft)) ""))
                           (egaf-set app :draft "/")))
             (egaf-telegram-ui--icon-slash-box
              24.0 ic-col (egaf-telegram-ui--search-bg app st) 'tg-ic-slash)))
          ;; `☺' Emoji / Sticker / GIF Picker Toggle
          (egaf-box
           :id 'tg-btn-emoji :width 38.0 :height 38.0 :radius 8.0 :flex-shrink 0.0
           :align 'center :justify 'center :cursor 'hand
           :tooltip "Emoji, Stickers & GIFs"
           :bg (when emoji-open (egaf-style-get st :surface-2))
           :hover (list :bg (egaf-style-get st :surface-hover))
           :on-click (lambda (_e)
                       (let ((next (not (egaf-untracked (egaf-get app :emoji-open)))))
                         (egaf-set app :emoji-open next)
                         (when (and next
                                    (null (egaf-untracked (egaf-get app :picker-stickers))))
                           (egaf-telegram-api-load-picker-media cl app))))
           (egaf-telegram-ui--icon-smile
            20.5 (if emoji-open ac ic-col) 'tg-ic-smile))
          ;; `🎤 / ➤' Send Button (Right-click opens Send Without Sound / Schedule!)
          (egaf-box
           :id 'tg-btn-send :width 40.0 :height 38.0 :radius 999.0 :flex-shrink 0.0
           :align 'center :justify 'center :cursor 'hand
           :tooltip (cond (edit-m "Save Edited Message")
                          (has-draft "Send Message (Right-click for Silent / Schedule)")
                          (t "Focus Composer (Right-click for Send Options)"))
           :hover (list :bg (egaf-style-get st :surface-hover))
           :on-click (lambda (_e)
                       (if (or has-draft edit-m)
                           (egaf-telegram-api-send-or-commit cl app)
                         (egaf-focus app 'tg-composer-input)))
           :on-context-menu
           (lambda (ev)
             (egaf-ui-popup-menu
              app ev
              (list
               (list "Send Without Sound"
                     (lambda ()
                       (if has-draft
                           (egaf-telegram-api-send-or-commit cl app nil t)
                         (egaf-update app :silent-send #'not)))
                     :icon 'volume-mute)
               (list (if silent-p "Disable Default Silent Mode" "Always Send Silently in Session")
                     (lambda () (egaf-update app :silent-send #'not))
                     :icon 'volume)
               (list "Schedule Message…"
                     (lambda () (egaf-set app :schedule-modal-open t))
                     :icon 'clock))))
           (cond
            (edit-m
             (egaf-icon 'check :size 18.0 :color ac))
            (has-draft
             (egaf-telegram-ui--icon-plane 20.0 ac 'tg-send-ic))
            (t
             (egaf-telegram-ui--icon-mic 20.5 ic-col 'tg-mic-ic))))))))))

(defun egaf-telegram-ui--render-conversation-pane (app st pane-w narrow-p)
  "Compose isolated Header + Timeline + Composer for Conversation Canvas."
  (let ((cbg (egaf-telegram-ui--canvas-bg app st)))
    (if (not (egaf-get app :has-active-chat))
        (egaf-box :key 'tg-conv-empty :id 'tg-conv-pane
                  :flex 1.0 :height 'fill :bg cbg
                  :align 'center :justify 'center :padding 24.0
          (egaf-box :padding '(6 16) :radius 999.0
                    :bg (egaf-color-alpha (egaf-style-get st :surface) 0.85)
            (egaf-text "Select a chat to start messaging"
                       :size 13.0 :weight 'medium
                       :color (egaf-style-get st :text-muted) :ellipsis nil)))
      (egaf-vstack
       :key 'tg-conv-pane :id 'tg-conv-pane
       :flex 1.0 :height 'fill :overflow 'hidden
       :bg cbg
       (egaf-telegram-ui--conv-header-comp
        :key 'tg-conv-hdr-comp :st st :narrow-p narrow-p)
       (egaf-telegram-ui--timeline-comp
        :key 'tg-timeline-comp :st st :pane-w pane-w)
       (egaf-telegram-ui--composer-comp
        :key 'tg-composer-comp :st st)))))

;;;; Right Chat Info, Bio, Shared Media & Members Inspector Component

(defun egaf-telegram-ui--render-info-body (app st)
  "Render 1:1 Telegram Right Profile, Quick Actions, Members & 3x Media Grid."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (chat (egaf-get app :active-chat))
         (prof (egaf-get app :chat-profile))
         (cid (and chat (plist-get chat :id)))
         (title (or (and chat (plist-get chat :title)) "Chat Info"))
         (sub (or (and chat (plist-get chat :subtitle)) ""))
         (uname (or (and chat (plist-get chat :username)) ""))
         (is-muted (and chat (egaf-telegram-api--json-bool (plist-get chat :is_muted))))
         (bio (or (plist-get prof :bio) ""))
         (phone (or (plist-get prof :phone) ""))
         (members (plist-get prof :members))
         (shared (egaf-get app :shared-items))
         (itab (or (egaf-get app :info-tab) (if (consp members) 'members 'media)))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (ac (egaf-telegram-ui--accent-col app st))
         (card-bg (egaf-telegram-ui--search-bg app st)))
    (egaf-scroll :scroll-id 'tg-info-scroll :flex 1.0 :width 'fill
      (egaf-vstack :width 'fill :padding '(16 14) :gap 14.0
        (egaf-vstack :width 'fill :gap 7.0 :align 'center
          (egaf-telegram-ui--avatar
           cid title (and chat (plist-get chat :avatar)) 72.0 st
           (and chat (egaf-telegram-api--json-bool (plist-get chat :is_saved)))
           (and chat (egaf-telegram-api--json-bool (plist-get chat :is_online)))
           nil "av-info")
          (egaf-text title :size 15.0 :weight 'bold :color fg
                     :align 'center :max-lines 2 :ellipsis t)
          (unless (string-empty-p sub)
            (egaf-text sub :size 12.0 :color muted :align 'center :ellipsis nil)))
        (egaf-hstack :width 'fill :gap 6.0 :justify 'between
          (mapcar
           (lambda (act)
             (let ((lbl (nth 0 act))
                   (ico (nth 1 act))
                   (fn  (nth 2 act)))
               (egaf-vstack
                :key (format "qa-%s" lbl)
                :flex 1.0 :padding '(7 4) :gap 4.0 :radius 10.0
                :bg card-bg :align 'center :cursor 'hand
                :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                :on-click fn
                (egaf-icon ico :size 15.5 :color ac)
                (egaf-text lbl :size 10.5 :weight 'medium :color ac :ellipsis nil))))
           (list
            (list (if is-muted "Unmute" "Mute")
                  (if is-muted 'volume 'volume-mute)
                  (lambda (_e)
                    (egaf-telegram-api-call
                     cl "toggle_mute_chat"
                     (list :chat_id cid :mute (if is-muted :false t))
                     (lambda (_ok _d _e)
                       (let ((cp (copy-sequence chat)))
                         (plist-put cp :is_muted (not is-muted))
                         (egaf-batch
                           (egaf-telegram-api--sync-active-chat-meta app cp)))
                       (egaf-telegram-api-load-chats cl app)))))
            (list "Search" 'search
                  (lambda (_e)
                    (egaf-set app :chat-search-open t)
                    (egaf-focus app 'tg-in-chat-search)))
            (list "Share" 'arrow-right
                  (lambda (_e)
                    (let ((lnk (if (string-empty-p uname)
                                   title
                                 (format "https://t.me/%s" uname))))
                      (kill-new lnk)
                      (egaf-telegram-api-notify app (format "Copied %s" lnk) 'success 1.5))))
            (list "Buffer" 'list
                  (lambda (_e) (egaf-telegram-chat-buffer))))))
        (when (or (not (string-empty-p uname))
                  (not (string-empty-p phone))
                  (not (string-empty-p bio)))
          (egaf-vstack :width 'fill :padding 11.0 :gap 9.0 :radius 10.0 :bg card-bg
            (unless (string-empty-p uname)
              (egaf-vstack :gap 2.0 :cursor 'hand
                           :on-click (lambda (_e)
                                       (kill-new (format "https://t.me/%s" uname))
                                       (egaf-telegram-api-notify
                                        app (format "Copied t.me/%s" uname) 'success 1.5))
                (egaf-text (format "t.me/%s" uname) :size 12.5 :weight 'medium
                           :color ac :ellipsis t)
                (egaf-text "Share Link" :size 10.5 :color muted :ellipsis nil)))
            (unless (string-empty-p phone)
              (egaf-vstack :gap 2.0
                (egaf-text phone :size 12.5 :font "tabular" :color fg :ellipsis t)
                (egaf-text "Mobile" :size 10.5 :color muted :ellipsis nil)))
            (unless (string-empty-p bio)
              (egaf-vstack :gap 2.0
                (egaf-text bio :width 'fill :size 12.0 :line-height 1.38
                           :color fg :wrap t)
                (egaf-text "Description" :size 10.5 :color muted :ellipsis nil)))))
        (egaf-ui-segmented
         (delq nil
               (list (when (consp members) '(members "Members"))
                     '(media "Media")
                     '(files "Files")
                     '(links "Links")))
         :id 'tg-info-tabs :bind :info-tab :item-width 62.0
         :on-change (lambda (_v)
                      (egaf-telegram-api-load-chat-info cl app cid)))
        (cond
         ((eq itab 'members)
          (egaf-vstack :width 'fill :gap 4.0
            (mapcar
             (lambda (mem)
               (let ((mid-u (plist-get mem :id))
                     (mnm (or (plist-get mem :name) "Member"))
                     (mrole (or (plist-get mem :role) "")))
                 (egaf-hstack
                  :key (format "mem-%s" mid-u)
                  :width 'fill :padding '(6 8) :gap 10.0 :radius 8.0 :align 'center
                  :cursor 'hand
                  :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                  :on-click (lambda (_e)
                              (when (and (integerp mid-u) (> mid-u 0))
                                (egaf-telegram-api-open-user-chat cl app mid-u)))
                  (egaf-telegram-ui--avatar mid-u mnm (plist-get mem :avatar) 34.0 st)
                  (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
                    (egaf-text mnm :size 12.8 :weight 'medium :color fg
                               :max-lines 1 :ellipsis t)
                    (unless (string-empty-p mrole)
                      (egaf-text mrole :size 10.5 :color ac :ellipsis nil))))))
             members)))
         ((null shared)
          (egaf-text "No shared items in this category yet."
                     :size 12.0 :color muted :align 'center :width 'fill))
         ((eq itab 'media)
          (egaf-hstack :width 'fill :gap 4.0 :wrap t
            (mapcar
             (lambda (sm)
               (let* ((smid (plist-get sm :id))
                      (scnt (plist-get sm :content))
                      (spath (and (consp scnt) (egaf-telegram-ui--item-thumb-path scnt))))
                 (egaf-zstack
                  :key (format "sh-m-%s" smid)
                  :width 84.0 :height 84.0 :radius 6.0 :clip t
                  :bg card-bg :cursor 'hand
                  :on-click (lambda (_e)
                              (egaf-telegram-api-open-media-viewer cl app sm 0))
                  (if spath
                      (egaf-image spath :width 84.0 :height 84.0 :radius 6.0 :fit 'cover)
                    (egaf-box :width 84.0 :height 84.0 :align 'center :justify 'center
                      (egaf-icon 'play :size 18.0 :color ac))))))
             shared)))
         (t
          (egaf-vstack :width 'fill :gap 6.0
            (mapcar
             (lambda (sm)
               (let ((smid (plist-get sm :id)))
                 (egaf-hstack
                  :key (format "sh-%s" smid)
                  :width 'fill :padding '(7 9) :gap 8.0 :radius 8.0
                  :bg card-bg :cursor 'hand :overflow 'hidden
                  :on-click (lambda (_e)
                              (egaf-telegram-api-download-or-open cl app sm))
                  (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                    (egaf-text (or (plist-get sm :preview) "Shared item")
                               :size 12.0 :weight 'medium :color fg
                               :max-lines 2 :ellipsis t)
                    (egaf-text (egaf-telegram-api-format-chat-time (plist-get sm :date))
                               :size 10.5 :font "tabular" :color muted :ellipsis nil)))))
             shared))))))))

(egaf-defcomponent egaf-telegram-ui--info-dock-comp (&key st)
  "Isolated fixed 292px Right Chat Info Pane component."
  (let ((app (egaf-use-app)))
    (egaf-vstack
     :key 'tg-info-dock :id 'tg-info-dock
     :width 292.0 :height 'fill :flex-shrink 0.0
     :bg (egaf-telegram-ui--sidebar-bg app st)
     :border-left (egaf-telegram-ui--border-col app st) :border-width 1.0
     (egaf-hstack :width 'fill :height 56.0 :padding '(0 12) :justify 'between :align 'center
                  :bg (egaf-telegram-ui--chrome-bg app st)
                  :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
       (egaf-text "Info" :size 14.0 :weight 'bold :color (egaf-telegram-ui--text-col app st))
       (egaf-ui-icon-button
        'close :id 'tg-btn-close-info :size 28.0 :variant 'ghost
        :on-click (lambda (_e)
                    (egaf-set app :info-open nil)
                    (egaf-telegram-api-save-settings app))))
     (egaf-telegram-ui--render-info-body app st))))

;;;; 100% Full-Viewport Cinema Media Gallery & 24 FPS GPU Video Player

(defun egaf-telegram-ui--media-viewer-keymap (app)
  "Build keyboard shortcut map active while Fullscreen Media Gallery is open."
  (let ((km (make-sparse-keymap))
        (cl (egaf-untracked (egaf-get app :client))))
    (define-key km (kbd "SPC")
                (lambda () (interactive) (egaf-telegram-api-video-toggle-play cl app)))
    (define-key km (kbd "[")
                (lambda () (interactive) (egaf-telegram-api-media-step cl app -1)))
    (define-key km (kbd "]")
                (lambda () (interactive) (egaf-telegram-api-media-step cl app 1)))
    (define-key km (kbd "<left>")
                (lambda () (interactive) (egaf-telegram-api-media-step cl app -1)))
    (define-key km (kbd "<right>")
                (lambda () (interactive) (egaf-telegram-api-media-step cl app 1)))
    (define-key km (kbd ",")
                (lambda ()
                  (interactive)
                  (egaf-telegram-api-video-seek
                   cl app (- (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0) 5.0))))
    (define-key km (kbd ".")
                (lambda ()
                  (interactive)
                  (egaf-telegram-api-video-seek
                   cl app (+ (or (egaf-untracked (egaf-get app :media-video-pos)) 0.0) 5.0))))
    (dolist (zk '("+" "="))
      (define-key km (kbd zk)
                  (lambda () (interactive) (egaf-telegram-api-media-zoom app 0.25))))
    (define-key km (kbd "-")
                (lambda () (interactive) (egaf-telegram-api-media-zoom app -0.25)))
    (define-key km (kbd "0")
                (lambda () (interactive) (egaf-telegram-api-media-zoom app 0)))
    (define-key km (kbd "r")
                (lambda () (interactive) (egaf-telegram-api-media-rotate app)))
    (define-key km (kbd "m")
                (lambda () (interactive) (egaf-telegram-api-video-toggle-mute cl app)))
    (define-key km (kbd "v")
                (lambda () (interactive) (egaf-telegram-api-video-cycle-speed cl app)))
    (define-key km (kbd "l")
                (lambda () (interactive) (egaf-telegram-api-video-toggle-loop cl app)))
    (define-key km (kbd "s")
                (lambda () (interactive) (egaf-telegram-api-media-save app)))
    (define-key km (kbd "c")
                (lambda () (interactive) (egaf-telegram-api-media-copy app)))
    (define-key km (kbd "x")
                (lambda () (interactive) (egaf-telegram-api-media-open-external cl app)))
    (define-key km (kbd "f")
                (lambda () (interactive) (toggle-frame-fullscreen)))
    (define-key km (kbd "q")
                (lambda () (interactive) (egaf-telegram-api-close-media-viewer app)))
    km))

(egaf-defcomponent egaf-telegram-ui--media-stage-comp (&key st stage-w stage-h entry n-items)
  "Isolated 24 FPS GPU Media Stage & Timeline Scrubber in Fullscreen Gallery."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (it (plist-get entry :item))
         (kind (plist-get entry :kind))
         (is-vid (member kind '("video" "animation" "video_note")))
         (is-vnote (equal kind "video_note"))
         (zoom (float (or (egaf-get app :media-zoom) 1.0)))
         (rot (float (or (egaf-get app :media-rotation) 0.0)))
         (pan-x (float (or (egaf-get app :media-pan-x) 0.0)))
         (pan-y (float (or (egaf-get app :media-pan-y) 0.0)))
         (v-playing (and is-vid (egaf-get app :media-video-playing)))
         (v-frame (if is-vid (or (egaf-get app :media-video-frame) "") ""))
         (v-pos (if is-vid (float (or (egaf-get app :media-video-pos) 0.0)) 0.0))
         (v-dur (if is-vid
                    (max 1.0 (float (or (egaf-get app :media-video-dur)
                                        (plist-get it :duration) 10.0)))
                  0.0))
         (v-spd (if is-vid (float (or (egaf-get app :media-video-speed) 1.0)) 1.0))
         (v-muted (and is-vid (egaf-get app :media-video-muted)))
         (v-loop (and is-vid (egaf-get app :media-video-loop)))
         (dl-meta (egaf-telegram-ui--item-dl-progress it))
         (dl-active (nth 0 dl-meta))
         (dl-done (nth 1 dl-meta))
         (dl-pct (or (nth 2 dl-meta) 0.0))
         (dl-sz (nth 3 dl-meta))
         (dl-got (nth 4 dl-meta))
         (static-path (egaf-telegram-ui--item-full-path it))
         (thumb-path (egaf-telegram-ui--item-thumb-path it))
         (live-vid-p (and is-vid (not (string-empty-p v-frame))))
         (disp-path (cond (live-vid-p v-frame)
                          (is-vid thumb-path)
                          (t (or static-path thumb-path))))
         (nat-pair (and disp-path (not live-vid-p) (egaf--image-natural-size disp-path)))
         (nat-w (max 64.0 (float (cond (live-vid-p
                                        (or (egaf-get app :media-video-w) (plist-get it :width) 1280))
                                       (nat-pair (car nat-pair))
                                       (t (or (plist-get it :width) 1280))))))
         (nat-h (max 64.0 (float (cond (live-vid-p
                                        (or (egaf-get app :media-video-h) (plist-get it :height) 720))
                                       (nat-pair (cdr nat-pair))
                                       (t (or (plist-get it :height) 720))))))
         (swapped (= (mod (round rot) 180) 90))
         (eff-nw (if swapped nat-h nat-w))
         (eff-nh (if swapped nat-w nat-h))
         (avail-w (max 160.0 (- stage-w 96.0)))
         (avail-h (max 120.0 (- stage-h (if is-vid 62.0 16.0))))
         (scale-fit (min (/ avail-w eff-nw) (/ avail-h eff-nh)))
         (box-w (if live-vid-p
                    (max 120.0 (* eff-nw scale-fit zoom))
                  (* avail-w zoom)))
         (box-h (if live-vid-p
                    (max 90.0 (* eff-nh scale-fit zoom))
                  (* avail-h zoom)))
         (drag-anchor (egaf-use-memo :pan-anchor nil (lambda () (list 0.0 0.0)))))
    (egaf-vstack :width stage-w :height stage-h :align 'center :justify 'between
      ;; 1. Main Cinema Stage (`‹' + GPU Canvas + `›')
      (egaf-zstack
       :id 'tg-media-stage
       :width stage-w :flex 1.0 :clip t
       :align 'center :justify 'center
       :cursor (cond (is-vid 'hand) ((> zoom 1.05) 'grab) (t 'default))
       :on-wheel (lambda (ev)
                   (let ((dy (float (or (plist-get ev :dy) 0.0))))
                     (egaf-telegram-api-media-zoom app (if (< dy 0.0) 0.15 -0.15))))
       :on-drag (when (> zoom 1.02)
                  (lambda (ev)
                    (pcase (plist-get ev :phase)
                      ('start
                       (setcar drag-anchor (or (egaf-untracked (egaf-get app :media-pan-x)) 0.0))
                       (setcar (cdr drag-anchor) (or (egaf-untracked (egaf-get app :media-pan-y)) 0.0)))
                      ('move
                       (egaf-batch
                         (egaf-set app :media-pan-x (+ (car drag-anchor) (float (or (plist-get ev :dx) 0.0))))
                         (egaf-set app :media-pan-y (+ (cadr drag-anchor) (float (or (plist-get ev :dy) 0.0)))))))))
       :on-click (lambda (ev)
                   (cond
                    (is-vid
                     (egaf-telegram-api-video-toggle-play cl app))
                    ((>= (or (plist-get ev :clicks) 1) 2)
                     (egaf-telegram-api-media-zoom
                      app (if (> zoom 1.1) 0 1.0)))))
       (if disp-path
           (egaf-box
            :width box-w :height box-h
            :transform (when (or (/= pan-x 0.0) (/= pan-y 0.0))
                         (list :tx pan-x :ty pan-y :scale 1.0))
            (egaf-image disp-path
                        :key (if live-vid-p 'tg-vid-frame-img (format "mg-img-%s" (plist-get entry :key)))
                        :width box-w :height box-h
                        :radius (if is-vnote 999.0 4.0)
                        :fit (if live-vid-p 'fill 'contain)
                        :rotation rot
                        :blur (when (and is-vid (not dl-done) dl-active) 14.0)))
         (egaf-box :width (min 520.0 avail-w) :height (min 340.0 avail-h)
                   :radius 14.0 :bg "#141820"
                   :border "#262D3B" :border-width 1.0
                   :align 'center :justify 'center
           (egaf-vstack :gap 8.0 :align 'center
             (egaf-icon (if is-vid 'play 'download) :size 32.0 :color "#5A9EE6")
             (egaf-text (if is-vid
                            (if v-playing "Playing GPU video stream…" "Video ready · Press SPC to play")
                          "Full-screen media preview")
                        :size 13.0 :color "#CBD5E1"))))
       ;; Centered Live Download Progress Ring OR Big Play Button when video paused
       (cond
        ((and (not dl-done) (or dl-active (and is-vid (null static-path) (> (or dl-sz 0) 0))))
         (egaf-vstack :padding '(16 22) :gap 10.0 :radius 16.0
                      :bg "#0B0E14CC" :border "#FFFFFF1E" :border-width 1.0
                      :align 'center
           (egaf-ui-progress-ring dl-pct :size 58.0 :thickness 3.5
                                  :color "#5A9EE6" :inner-color "#FFFFFF"
                                  :label (format "%d%%" (round (* dl-pct 100)))
                                  :style st)
           (egaf-text (if (> dl-sz 0)
                          (format "Downloading %s / %s"
                                  (egaf-telegram-api-format-bytes dl-got)
                                  (egaf-telegram-api-format-bytes dl-sz))
                        "Downloading full media…")
                      :size 12.0 :font "tabular" :color "#E2E8F0" :ellipsis nil)
           (when is-vid
             (egaf-text "Playback starts automatically when ready"
                        :size 11.0 :color "#94A3B8" :ellipsis nil))))
        ((and is-vid (not v-playing))
         (egaf-box :id 'tg-btn-video-center-play
                   :width 68.0 :height 68.0 :radius 999.0
                   :bg "#0B0E14BF" :border "#FFFFFF33" :border-width 1.5
                   :align 'center :justify 'center :cursor 'hand
                   :hover '(:bg "#1E293BE0")
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-telegram-api-video-toggle-play cl app))
           (egaf-icon 'play :size 26.0 :color "#FFFFFF"))))
       ;; Left / Right Floating Cinema Gallery Arrows (`‹' / `›')
       (when (> n-items 1)
         (egaf-box :id 'tg-btn-media-prev
                   :position 'absolute :left 18.0 :top (* 0.5 (- avail-h 48.0))
                   :width 44.0 :height 44.0 :radius 999.0
                   :bg "#141820BF" :border "#FFFFFF1F" :border-width 1.0
                   :align 'center :justify 'center :cursor 'hand
                   :hover '(:bg "#252D3CE6")
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-telegram-api-media-step cl app -1))
           (egaf-icon 'chevron-left :size 20.0 :color "#F8FAFC")))
       (when (> n-items 1)
         (egaf-box :id 'tg-btn-media-next
                   :position 'absolute :right 18.0 :top (* 0.5 (- avail-h 48.0))
                   :width 44.0 :height 44.0 :radius 999.0
                   :bg "#141820BF" :border "#FFFFFF1F" :border-width 1.0
                   :align 'center :justify 'center :cursor 'hand
                   :hover '(:bg "#252D3CE6")
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-telegram-api-media-step cl app 1))
           (egaf-icon 'chevron-right :size 20.0 :color "#F8FAFC"))))
      ;; 2. Interactive Video Transport & Timeline Scrubber Bar
      (when is-vid
        (egaf-hstack
         :id 'tg-video-transport
         :width (min (- stage-w 36.0) 760.0) :height 46.0
         :padding '(0 16) :gap 12.0 :radius 999.0
         :bg "#131720E6" :border "#FFFFFF1A" :border-width 1.0
         :align 'center
         (egaf-box :id 'tg-btn-video-play
                   :width 32.0 :height 32.0 :radius 999.0 :flex-shrink 0.0
                   :bg "#5A9EE6" :align 'center :justify 'center :cursor 'hand
                   :on-click (lambda (_e) (egaf-telegram-api-video-toggle-play cl app))
           (egaf-icon (if v-playing 'pause 'play) :size 13.5 :color "#FFFFFF"))
         (egaf-text (egaf-telegram-api-format-duration v-pos)
                    :size 11.5 :font "tabular" :color "#E2E8F0"
                    :flex-shrink 0.0 :ellipsis nil)
         (egaf-ui-slider
          :id 'tg-video-scrubber
          :value v-pos :min 0.0 :max v-dur
          :flex 1.0 :height 22.0 :track-height 5.0 :thumb-size 13.0
          :fill-color "#5A9EE6" :track-color "#FFFFFF26" :thumb-color "#FFFFFF"
          :hover-format-fn #'egaf-telegram-api-format-duration
          :on-commit (lambda (sec) (egaf-telegram-api-video-seek cl app sec))
          :style st)
         (egaf-text (egaf-telegram-api-format-duration v-dur)
                    :size 11.5 :font "tabular" :color "#94A3B8"
                    :flex-shrink 0.0 :ellipsis nil)
         (egaf-box :id 'tg-btn-video-mute
                   :width 30.0 :height 28.0 :radius 6.0 :flex-shrink 0.0
                   :align 'center :justify 'center :cursor 'hand
                   :hover '(:bg "#FFFFFF14")
                   :tooltip "Mute / Unmute (m)"
                   :on-click (lambda (_e) (egaf-telegram-api-video-toggle-mute cl app))
           (egaf-icon (if v-muted 'volume-mute 'volume) :size 15.0
                      :color (if v-muted "#F87171" "#E2E8F0")))
         (egaf-box :id 'tg-btn-video-speed
                   :height 24.0 :padding '(0 8) :radius 999.0 :flex-shrink 0.0
                   :bg "#FFFFFF14" :align 'center :justify 'center :cursor 'hand
                   :hover '(:bg "#FFFFFF24")
                   :tooltip "Playback Speed (v)"
                   :on-click (lambda (_e) (egaf-telegram-api-video-cycle-speed cl app))
           (egaf-text (format "%.2gx" v-spd) :size 11.0 :weight 'bold :font "tabular"
                      :color "#F8FAFC" :ellipsis nil))
         (egaf-box :id 'tg-btn-video-loop
                   :height 24.0 :padding '(0 8) :radius 999.0 :flex-shrink 0.0
                   :bg (if v-loop "#5A9EE638" "#FFFFFF10")
                   :align 'center :justify 'center :cursor 'hand
                   :tooltip "Loop Playback (l)"
                   :on-click (lambda (_e) (egaf-telegram-api-video-toggle-loop cl app))
           (egaf-text "LOOP" :size 10.0 :weight 'bold
                      :color (if v-loop "#7CC0FF" "#94A3B8") :ellipsis nil)))))))

(egaf-defcomponent egaf-telegram-ui--media-viewer-comp (&key st vw vh)
  "100% Full-Viewport Edge-to-Edge Cinema Media Gallery (`vw x vh')."
  (let* ((app (egaf-use-app))
         (cl (egaf-untracked (egaf-get app :client)))
         (items (egaf-get app :media-items))
         (n-items (length items))
         (idx (min (max 0 (or (egaf-get app :media-idx) 0)) (max 0 (1- n-items))))
         (entry (and (> n-items 0) (nth idx items)))
         (msg (plist-get entry :message))
         (it (plist-get entry :item))
         (kind (or (plist-get entry :kind) "photo"))
         (is-vid (member kind '("video" "animation" "video_note")))
         (sender (or (plist-get entry :sender) "Telegram"))
         (date (or (plist-get entry :date) 0))
         (cap (or (plist-get entry :caption) ""))
         (zoom (float (or (egaf-get app :media-zoom) 1.0)))
         (has-filmstrip (> n-items 1))
         (bot-h (+ (if (string-empty-p cap) 0.0 34.0)
                   (if has-filmstrip 64.0 12.0)))
         (stage-h (max 160.0 (- (float vh) 56.0 bot-h))))
    (egaf-vstack
     :key 'tg-fullscreen-gallery
     :id 'tg-media-viewer
     :width (float vw) :height (float vh)
     :bg "#090B0F"
     :focusable t
     :override-keymap (egaf-telegram-ui--media-viewer-keymap app)
     ;; 1. Top 56px Cinema HUD Bar
     (egaf-hstack
      :id 'tg-media-top-bar
      :width 'fill :height 56.0 :padding '(0 16) :gap 12.0
      :bg "#0E1117F2" :border-bottom "#1E2430" :border-width 1.0
      :align 'center :justify 'between :overflow 'hidden
      (egaf-hstack :flex 1.0 :gap 10.0 :align 'center :overflow 'hidden
        (egaf-telegram-ui--avatar
         (or (and msg (plist-get msg :sender_id)) 0)
         sender
         (and msg (plist-get msg :sender_avatar))
         34.0 st)
        (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
          (egaf-hstack :gap 8.0 :align 'center :overflow 'hidden
            (egaf-text sender :size 13.5 :weight 'bold :color "#F8FAFC"
                       :max-lines 1 :ellipsis t)
            (egaf-box :height 18.0 :padding '(0 7) :radius 999.0 :bg "#FFFFFF16"
                      :align 'center :justify 'center :flex-shrink 0.0
              (egaf-text (format "%s%s"
                                 (upcase (replace-regexp-in-string "_" " " kind))
                                 (if (> n-items 1)
                                     (format " · %d / %d" (1+ idx) n-items)
                                   ""))
                         :size 10.0 :weight 'bold :font "tabular"
                         :color "#93C5FD" :ellipsis nil)))
          (egaf-text (format "%s · %dx%d"
                             (if (> date 0)
                                 (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time date))
                               "Media")
                             (or (plist-get it :width) 0)
                             (or (plist-get it :height) 0))
                     :size 11.2 :font "tabular" :color "#94A3B8"
                     :max-lines 1 :ellipsis t)))
      ;; Top-Right Cinema Controls: Zoom -/100%/+, Rotate, Save, Copy, External, Fullscreen, Close
      (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
        (egaf-box :id 'tg-btn-media-zoom-out
                  :width 30.0 :height 30.0 :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Zoom Out (-)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-zoom app -0.25))
          (egaf-icon 'minus :size 13.0 :color "#F1F5F9"))
        (egaf-box :id 'tg-btn-media-zoom-reset
                  :height 30.0 :padding '(0 8) :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Reset Zoom (0)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-zoom app 0))
          (egaf-text (format "%d%%" (round (* zoom 100.0)))
                     :size 11.0 :weight 'bold :font "tabular"
                     :color "#F1F5F9" :ellipsis nil))
        (egaf-box :id 'tg-btn-media-zoom-in
                  :width 30.0 :height 30.0 :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Zoom In (+)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-zoom app 0.25))
          (egaf-icon 'plus :size 13.0 :color "#F1F5F9"))
        (egaf-box :id 'tg-btn-media-rotate
                  :width 32.0 :height 30.0 :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Rotate 90° (r)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-rotate app))
          (egaf-telegram-ui--icon-rotate 15.5 "#F1F5F9" 'tg-ic-rot))
        (egaf-box :id 'tg-btn-media-save
                  :height 30.0 :padding '(0 10) :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Save to ~/Downloads (s)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-save app))
          (egaf-text "Save" :size 11.5 :weight 'semibold :color "#F1F5F9" :ellipsis nil))
        (egaf-box :id 'tg-btn-media-copy
                  :height 30.0 :padding '(0 10) :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Copy to Clipboard (c)"
                  :on-click (lambda (_e) (egaf-telegram-api-media-copy app))
          (egaf-text "Copy" :size 11.5 :weight 'semibold :color "#F1F5F9" :ellipsis nil))
        (egaf-box :id 'tg-btn-media-ext
                  :height 30.0 :padding '(0 10) :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip (if is-vid "Pop out External MPV Window (x)" "Open Externally (x)")
                  :on-click (lambda (_e) (egaf-telegram-api-media-open-external cl app))
          (egaf-text (if is-vid "MPV" "Open") :size 11.5 :weight 'semibold
                     :color "#93C5FD" :ellipsis nil))
        (egaf-box :id 'tg-btn-media-fs
                  :width 32.0 :height 30.0 :radius 7.0 :bg "#FFFFFF12"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#FFFFFF22")
                  :tooltip "Toggle Emacs Frame Fullscreen (f)"
                  :on-click (lambda (_e) (toggle-frame-fullscreen))
          (egaf-telegram-ui--icon-expand 14.5 "#F1F5F9" 'tg-ic-fs))
        (egaf-box :id 'tg-btn-close-lightbox
                  :width 34.0 :height 30.0 :radius 7.0 :bg "#EF444428"
                  :align 'center :justify 'center :cursor 'hand
                  :hover '(:bg "#EF444455")
                  :tooltip "Close Viewer (ESC / q)"
                  :on-click (lambda (_e) (egaf-telegram-api-close-media-viewer app))
          (egaf-icon 'close :size 15.0 :color "#FCA5A5"))))
     ;; 2. Isolated 24 FPS GPU Media Stage & Scrubber
     (if entry
         (egaf-telegram-ui--media-stage-comp
          :key 'tg-media-stage-comp
          :st st :stage-w (float vw) :stage-h stage-h
          :entry entry :n-items n-items)
       (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
         (egaf-text "No media selected" :size 14.0 :color "#94A3B8")))
     ;; 3. Caption & Chat-Wide Thumbnail Filmstrip
     (egaf-vstack :width 'fill :height bot-h :padding '(4 16 8 16) :gap 6.0
                  :bg "#0C0F14F2" :align 'center :justify 'center :overflow 'hidden
       (unless (string-empty-p cap)
         (egaf-text cap :width (min (- (float vw) 48.0) 860.0)
                    :size 13.0 :color "#E2E8F0"
                    :align 'center :max-lines 2 :ellipsis t))
       (when has-filmstrip
         (let* ((win-start (max 0 (- idx 8)))
                (win-end (min n-items (+ win-start 17)))
                (slice (cl-subseq items win-start win-end)))
           (egaf-hstack :id 'tg-media-filmstrip :gap 6.0 :align 'center :justify 'center
             (cl-loop
              for fe in slice
              for f-idx from win-start
              for f-act = (= f-idx idx)
              for f-th = (egaf-telegram-ui--item-thumb-path (plist-get fe :item))
              for f-vid = (member (plist-get fe :kind) '("video" "animation" "video_note"))
              collect
              (let ((jump-i f-idx))
                (egaf-zstack
                 :key (format "fs-th-%s" (plist-get fe :key))
                 :id (intern (format "tg-filmstrip-%d" jump-i))
                 :width 46.0 :height 46.0 :radius 7.0 :clip t
                 :bg "#1E2430"
                 :ring (when f-act '(2.0 "#5A9EE6"))
                 :opacity (if f-act 1.0 0.62)
                 :cursor 'hand
                 :on-click (lambda (_e) (egaf-telegram-api-media-jump cl app jump-i))
                 (if f-th
                     (egaf-image f-th :width 46.0 :height 46.0 :radius 7.0 :fit 'cover)
                   (egaf-box :width 46.0 :height 46.0 :align 'center :justify 'center
                     (egaf-icon (if f-vid 'play 'info) :size 15.0 :color "#94A3B8")))
                 (when f-vid
                   (egaf-box :position 'absolute :right 3.0 :bottom 3.0
                             :width 14.0 :height 14.0 :radius 999.0 :bg "#000000A8"
                             :align 'center :justify 'center
                     (egaf-icon 'play :size 7.5 :color "#FFFFFF")))))))))))))

;;;; Centered Floating Modals & Navigation Drawer Component

(defun egaf-telegram-ui--nav-row (app st id label icon-sym on-click &optional badge right-node)
  "Render one interactive `42px' row inside Left Telegram Navigation Drawer."
  (let ((fg (egaf-telegram-ui--text-col app st))
        (ic (egaf-telegram-ui--muted-col app st))
        (ac (egaf-telegram-ui--accent-col app st)))
    (egaf-hstack
     :key (format "nav-%s" id) :id id
     :width 'fill :height 42.0 :padding '(0 16) :gap 16.0 :radius 8.0
     :align 'center :cursor 'hand
     :hover (list :bg (egaf-telegram-ui--hover-bg app st))
     :active (list :bg (egaf-color-alpha ac 0.18))
     :on-click on-click
     (egaf-box :width 22.0 :height 22.0 :align 'center :justify 'center :flex-shrink 0.0
       (pcase icon-sym
         ('saved (egaf-telegram-ui--icon-bookmark 18.0 ic))
         ('group (egaf-telegram-ui--icon-users 18.0 ic))
         ('channel (egaf-telegram-ui--icon-megaphone 18.0 ic))
         ('folder (egaf-telegram-ui--icon-folder 18.0 ic))
         ('phone (egaf-telegram-ui--icon-phone 18.0 ic))
         ('moon (egaf-telegram-ui--icon-moon 18.0 ic))
         (_ (egaf-icon icon-sym :size 17.5 :color ic))))
     (egaf-text label :flex 1.0 :size 13.8 :weight 'medium
                :color fg :max-lines 1 :ellipsis t)
     (when (and (integerp badge) (> badge 0))
       (egaf-box :min-width 21.0 :height 20.0 :padding '(0 6) :radius 999.0
                 :bg ac :align 'center :justify 'center :flex-shrink 0.0
         (egaf-text (number-to-string badge) :size 11.0 :weight 'bold
                    :font "tabular" :color "#FFFFFF" :ellipsis nil)))
     right-node)))

(defun egaf-telegram-ui--render-nav-drawer (app st vh)
  "Render 1:1 `Telegram Desktop' Left Slide-Out Navigation Drawer (`284px')."
  (when (egaf-get app :nav-drawer-open)
    (let* ((cl (egaf-untracked (egaf-get app :client)))
           (me (egaf-get app :me))
           (my-id (or (plist-get me :id) 0))
           (my-name (or (plist-get me :name) "Telegram User"))
           (my-uname (or (plist-get me :username) ""))
           (my-phone (or (plist-get me :phone) ""))
           (my-av (plist-get me :avatar))
           (arch-t (or (egaf-get app :archived-total) 0))
           (dark-p (egaf-telegram-ui--dark-p app st))
           (sbg (egaf-telegram-ui--sidebar-bg app st))
           (bd (egaf-telegram-ui--border-col app st))
           (fg (egaf-telegram-ui--text-col app st))
           (muted (egaf-telegram-ui--muted-col app st))
           (ac (egaf-telegram-ui--accent-col app st))
           (sw-track (if dark-p ac "#CBD5E1")))
      (egaf-portal
       :key 'tg-nav-drawer-portal :x 0.0 :y 0.0 :z 228
       :focus-trap t
       :backdrop (if dark-p "#00000078" "#0F172A40")
       :on-dismiss (lambda () (egaf-set app :nav-drawer-open nil))
       (egaf-vstack
        :id 'tg-nav-drawer
        :width 284.0 :height vh
        :bg sbg
        :border-right bd :border-width 1.0
        :shadow '(:blur 24.0 :dy 4.0 :color "#00000055")
        :overflow 'hidden
        (egaf-vstack
         :id 'tg-nav-my-card
         :width 'fill :padding '(20 18 14 18) :gap 11.0
         :border-bottom bd :border-width 1.0
         :cursor 'hand
         :on-click (lambda (_e) (egaf-telegram-api-open-my-profile cl app))
         (egaf-telegram-ui--avatar
          my-id my-name my-av 54.0 st nil t nil 'tg-nav-my-av)
         (egaf-vstack :width 'fill :gap 2.5
           (egaf-text my-name :size 14.5 :weight 'bold :color fg
                      :max-lines 1 :ellipsis t)
           (egaf-text (string-join
                       (delq nil
                             (list (unless (string-empty-p my-phone)
                                     (if (string-prefix-p "+" my-phone)
                                         my-phone
                                       (concat "+" my-phone)))
                                   (unless (string-empty-p my-uname)
                                     (concat "@" my-uname))))
                       " · ")
                      :size 12.0 :color muted :max-lines 1 :ellipsis t)))
        (egaf-scroll :scroll-id 'tg-nav-scroll :flex 1.0 :width 'fill
          (egaf-vstack :width 'fill :padding '(8 8 12 8) :gap 2.0
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-profile "My Profile" 'user
             (lambda (_e) (egaf-telegram-api-open-my-profile cl app)))
            (egaf-box :width 'fill :padding '(4 8)
              (egaf-divider :width 'fill :color bd))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-new-group "New Group" 'group
             (lambda (_e)
               (egaf-batch
                 (egaf-set app :nav-drawer-open nil)
                 (egaf-set app :create-chat-title "")
                 (egaf-set app :create-chat-desc "")
                 (egaf-set app :create-chat-kind 'group))))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-new-channel "New Channel" 'channel
             (lambda (_e)
               (egaf-batch
                 (egaf-set app :nav-drawer-open nil)
                 (egaf-set app :create-chat-title "")
                 (egaf-set app :create-chat-desc "")
                 (egaf-set app :create-chat-kind 'channel))))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-join "Join by Link / @username" 'arrow-right
             (lambda (_e)
               (egaf-batch
                 (egaf-set app :nav-drawer-open nil)
                 (egaf-set app :join-target "")
                 (egaf-set app :join-modal-open t))))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-contacts "Contacts" 'user
             (lambda (_e) (egaf-telegram-api-load-contacts cl app)))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-calls "Calls" 'phone
             (lambda (_e) (egaf-telegram-api-load-calls cl app)))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-saved "Saved Messages" 'saved
             (lambda (_e)
               (egaf-set app :nav-drawer-open nil)
               (egaf-set app :sidebar-view 'chats)
               (let ((sc (cl-find-if (lambda (c)
                                       (egaf-telegram-api--json-bool (plist-get c :is_saved)))
                                     (egaf-untracked (egaf-get app :chats)))))
                 (if (and sc (plist-get sc :id))
                     (egaf-telegram-api-select-chat cl app (plist-get sc :id))
                   (when (> my-id 0)
                     (egaf-telegram-api-open-user-chat cl app my-id))))))
            (when (> arch-t 0)
              (egaf-telegram-ui--nav-row
               app st 'tg-nav-archived "Archived Chats" 'folder
               (lambda (_e)
                 (egaf-batch
                   (egaf-set app :nav-drawer-open nil)
                   (egaf-set app :sidebar-view 'chats))
                 (egaf-telegram-api-load-chats cl app "archive"))
               arch-t))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-settings "Settings" 'sliders
             (lambda (_e)
               (egaf-batch
                 (egaf-set app :nav-drawer-open nil)
                 (egaf-set app :settings-modal-open t))))
            (egaf-telegram-ui--nav-row
             app st 'tg-nav-night "Night Mode" 'moon
             (lambda (_e)
               (egaf-telegram-ui-apply-style
                app (if dark-p 'tg-day 'tg-night) nil)
               (egaf-telegram-api-save-settings app))
             nil
             (egaf-hstack
              :id 'tg-nav-night-switch
              :width 38.0 :height 22.0 :padding '(2 2) :radius 999.0
              :flex-shrink 0.0 :no-stretch t
              :bg sw-track
              :align 'center
              :justify (if dark-p 'end 'start)
              (egaf-box :width 18.0 :height 18.0 :radius 999.0
                        :flex-shrink 0.0 :bg "#FFFFFF")))))
        (egaf-vstack :width 'fill :padding '(12 18 14 18) :gap 2.0
          (egaf-text "Telegram Desktop" :size 12.0 :weight 'semibold :color muted)
          (egaf-text "Version 7.5.4 · EGAF GPU" :size 11.0 :font "tabular"
                     :color (egaf-color-alpha muted 0.80))))))))

(cl-defun egaf-telegram-ui--floating-modal (app st open-p &key key id close-id
                                                title (width 416.0) on-close
                                                subheader body footer vw _vh)
  "Render 1:1 `Telegram Desktop' centered floating modal dialog over backdrop."
  (when open-p
    (let* ((dark-p (egaf-telegram-ui--dark-p app st))
           (eff-w (min (float width) (max 252.0 (- (float vw) 28.0))))
           (mbg (pcase (egaf-get app :theme 'emacs)
                  ('tg-night "#22262E")
                  ('tg-day   "#FFFFFF")
                  (_         (or (egaf-style-get st :surface-elevated)
                                 (egaf-telegram-ui--sidebar-bg app st)))))
           (mbd (pcase (egaf-get app :theme 'emacs)
                  ('tg-night "#323844")
                  ('tg-day   "#DCE2EC")
                  (_         (or (egaf-style-get st :border-strong)
                                 (egaf-telegram-ui--border-col app st)))))
           (fg (egaf-telegram-ui--text-col app st))
           (muted (egaf-telegram-ui--muted-col app st)))
      (egaf-portal
       :key (or key id 'tg-modal-portal) :placement 'center :z 236
       :focus-trap t
       :backdrop (if dark-p "#05070AA8" "#0F172A4D")
       :on-dismiss (lambda () (when (functionp on-close) (funcall on-close)))
       (egaf-vstack
        :key (format "%s-card" (or key id 'tgm))
        :id id
        :width eff-w :radius 14.0 :overflow 'hidden
        :bg mbg
        :border mbd :border-width 1.0
        :shadow (list :blur 32.0 :dy 10.0 :color (if dark-p "#00000099" "#0F172A38"))
        :on-click #'ignore
        (egaf-hstack
         :width 'fill :height 52.0 :padding '(0 12 0 20) :align 'center :justify 'between
         :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
         (egaf-text (or title "Telegram") :size 15.5 :weight 'bold :color fg :ellipsis t)
         (egaf-box
          :id close-id :width 30.0 :height 30.0 :radius 999.0 :flex-shrink 0.0
          :align 'center :justify 'center :cursor 'hand
          :hover (list :bg (egaf-telegram-ui--hover-bg app st))
          :on-click (lambda (_e) (when (functionp on-close) (funcall on-close)))
          (egaf-icon 'close :size 14.5 :color muted)))
        subheader
        body
        (when footer
          (egaf-hstack
           :width 'fill :height 48.0 :padding '(0 16) :gap 10.0
           :align 'center :justify 'between
           :border-top (egaf-telegram-ui--border-col app st) :border-width 1.0
           footer)))))))

(defun egaf-telegram-ui--render-forward-modal (app st)
  "Render Forward Message destination picker modal when `:forward-msg' is set."
  (let* ((fmsg (egaf-get app :forward-msg))
         (cl (egaf-untracked (egaf-get app :client)))
         (chats (when fmsg (egaf-get app :chats))))
    (egaf-ui-modal
     (not (null fmsg))
     :key 'tg-forward-modal
     :title "Forward Message"
     :subtitle (cond ((eq fmsg :batch)
                      (format "Forward %d selected messages"
                              (length (egaf-get app :marked-msg-ids))))
                     (fmsg (or (plist-get fmsg :preview) ""))
                     (t ""))
     :width 400.0
     :on-close (lambda () (egaf-set app :forward-msg nil))
     :body
     (when fmsg
       (egaf-scroll :scroll-id 'tg-fwd-scroll :width 'fill :height 280.0
         (egaf-vstack :width 'fill :gap 4.0
           (mapcar
            (lambda (ch)
              (let ((cid (plist-get ch :id))
                    (title (or (plist-get ch :title) "Chat")))
                (egaf-hstack
                 :key (format "fwd-%s" cid)
                 :width 'fill :height 46.0 :padding '(0 10) :gap 10.0 :radius 8.0
                 :align 'center :cursor 'hand
                 :hover (list :bg (egaf-style-get st :surface-hover))
                 :on-click (lambda (_e)
                             (egaf-set app :forward-msg nil)
                             (egaf-telegram-api-forward-message cl app fmsg cid))
                 (egaf-telegram-ui--avatar
                  cid title (plist-get ch :avatar) 32.0 st
                  (egaf-telegram-api--json-bool (plist-get ch :is_saved)))
                 (egaf-text title :flex 1.0 :size 13.0 :weight 'medium
                            :color (egaf-style-get st :text) :max-lines 1 :ellipsis t))))
            chats)))))))

(defun egaf-telegram-ui--render-my-profile-modal (app st)
  "Render My Profile viewer & editor modal."
  (let* ((open-p (egaf-get app :profile-modal-open))
         (cl (egaf-untracked (egaf-get app :client)))
         (me (when open-p (egaf-get app :me))))
    (egaf-ui-modal
     open-p
     :key 'tg-profile-modal
     :title "My Telegram Profile"
     :subtitle (if me
                   (format "+%s · @%s"
                           (replace-regexp-in-string "\\`\\+" "" (or (plist-get me :phone) ""))
                           (or (plist-get me :username) ""))
                 "")
     :width 420.0
     :on-close (lambda () (egaf-set app :profile-modal-open nil))
     :body
     (when open-p
       (egaf-vstack :width 'fill :gap 12.0
         (egaf-hstack :width 'fill :gap 12.0 :align 'center
           (egaf-telegram-ui--avatar
            (plist-get me :id) (plist-get me :name) (plist-get me :avatar)
            56.0 st nil t)
           (egaf-vstack :flex 1.0 :gap 4.0
             (egaf-ui-input :id 'tg-prof-fn :bind :my-first-name :width 'fill
                            :label "First Name" :placeholder "First Name")
             (egaf-ui-input :id 'tg-prof-ln :bind :my-last-name :width 'fill
                            :label "Last Name" :placeholder "Last Name (optional)")))
         (egaf-ui-input :id 'tg-prof-bio :bind :my-bio :width 'fill
                        :label "Bio" :placeholder "A few words about you…")
         (egaf-hstack :width 'fill :gap 8.0 :justify 'end
           (egaf-ui-button "Cancel" :variant 'secondary :size 'sm
                           :on-click (lambda (_e) (egaf-set app :profile-modal-open nil)))
           (egaf-ui-button "Save Profile" :id 'tg-btn-save-profile :variant 'primary :size 'sm
                           :on-click (lambda (_e) (egaf-telegram-api-save-my-profile cl app)))))))))

(defun egaf-telegram-ui--render-create-chat-modal (app _st)
  "Render New Group / New Channel modal."
  (let* ((ckind (egaf-get app :create-chat-kind))
         (cl (egaf-untracked (egaf-get app :client)))
         (is-chan (eq ckind 'channel)))
    (egaf-ui-modal
     (not (null ckind))
     :key 'tg-create-chat-modal
     :title (if is-chan "New Channel" "New Group")
     :subtitle (if is-chan
                   "Channels are for broadcasting messages to unlimited audiences."
                 "Groups are great for communities and team discussions.")
     :width 400.0
     :on-close (lambda () (egaf-set app :create-chat-kind nil))
     :body
     (when ckind
       (egaf-vstack :width 'fill :gap 12.0
         (egaf-ui-input :id 'tg-create-title :bind :create-chat-title :width 'fill
                        :label (if is-chan "Channel Name" "Group Name")
                        :placeholder (if is-chan "e.g. My Dev Notes" "e.g. Project Team"))
         (when is-chan
           (egaf-ui-input :id 'tg-create-desc :bind :create-chat-desc :width 'fill
                          :label "Description (optional)"
                          :placeholder "What is this channel about?"))
         (egaf-hstack :width 'fill :gap 8.0 :justify 'end
           (egaf-ui-button "Cancel" :variant 'secondary :size 'sm
                           :on-click (lambda (_e) (egaf-set app :create-chat-kind nil)))
           (egaf-ui-button "Create" :id 'tg-btn-confirm-create :variant 'primary :size 'sm
                           :on-click (lambda (_e)
                                       (egaf-telegram-api-create-group-or-channel cl app)))))))))

(defun egaf-telegram-ui--render-create-poll-modal (app st)
  "Render centered Create Poll modal (`inputMessagePoll')."
  (let ((open-p (egaf-get app :poll-modal-open))
        (cl (egaf-untracked (egaf-get app :client)))
        (fg (egaf-telegram-ui--text-col app st)))
    (egaf-ui-modal
     open-p
     :key 'tg-poll-modal
     :title "Create Telegram Poll"
     :subtitle "Ask a question with 2 to 4 voting options."
     :width 420.0
     :on-close (lambda () (egaf-set app :poll-modal-open nil))
     :body
     (when open-p
       (egaf-vstack :width 'fill :gap 10.0
         (egaf-ui-input :id 'tg-poll-q :bind :poll-question :width 'fill
                        :label "Poll Question" :placeholder "Ask a question…")
         (egaf-ui-input :id 'tg-poll-o1 :bind :poll-opt-1 :width 'fill
                        :label "Option 1" :placeholder "First option")
         (egaf-ui-input :id 'tg-poll-o2 :bind :poll-opt-2 :width 'fill
                        :label "Option 2" :placeholder "Second option")
         (egaf-ui-input :id 'tg-poll-o3 :bind :poll-opt-3 :width 'fill
                        :label "Option 3 (optional)" :placeholder "Third option")
         (egaf-ui-input :id 'tg-poll-o4 :bind :poll-opt-4 :width 'fill
                        :label "Option 4 (optional)" :placeholder "Fourth option")
         (egaf-hstack :width 'fill :justify 'between :align 'center
           (egaf-text "Anonymous Voting" :size 12.5 :color fg)
           (egaf-ui-toggle :id 'tg-poll-anon :bind :poll-anonymous))
         (egaf-hstack :width 'fill :justify 'between :align 'center
           (egaf-text "Allow Multiple Answers" :size 12.5 :color fg)
           (egaf-ui-toggle :id 'tg-poll-mult :bind :poll-multiple))
         (egaf-hstack :width 'fill :gap 8.0 :justify 'end
           (egaf-ui-button "Cancel" :variant 'secondary :size 'sm
                           :on-click (lambda (_e) (egaf-set app :poll-modal-open nil)))
           (egaf-ui-button "Create Poll" :id 'tg-btn-submit-poll :variant 'primary :size 'sm
                           :on-click (lambda (_e) (egaf-telegram-api-submit-poll cl app)))))))))

(defun egaf-telegram-ui--render-join-chat-modal (app _st)
  "Render Join by Invite Link or `@username' modal."
  (let ((open-p (egaf-get app :join-modal-open))
        (cl (egaf-untracked (egaf-get app :client))))
    (egaf-ui-modal
     open-p
     :key 'tg-join-modal
     :title "Join Group or Channel"
     :subtitle "Enter a Telegram invite link (`https://t.me/+...') or public `@username'."
     :width 410.0
     :on-close (lambda () (egaf-set app :join-modal-open nil))
     :body
     (when open-p
       (egaf-vstack :width 'fill :gap 12.0
         (egaf-ui-input :id 'tg-join-input :bind :join-target :width 'fill
                        :label "Invite Link or @username"
                        :placeholder "@emacs_china or https://t.me/+..."
                        :on-submit (lambda (v) (egaf-telegram-api-join-chat cl app v)))
         (egaf-hstack :width 'fill :gap 8.0 :justify 'end
           (egaf-ui-button "Cancel" :variant 'secondary :size 'sm
                           :on-click (lambda (_e) (egaf-set app :join-modal-open nil)))
           (egaf-ui-button "Join" :id 'tg-btn-confirm-join :variant 'primary :size 'sm
                           :on-click (lambda (_e) (egaf-telegram-api-join-chat cl app)))))))))

(defun egaf-telegram-ui--render-schedule-modal (app _st)
  "Render Schedule Message quick time-slot modal."
  (let ((open-p (egaf-get app :schedule-modal-open))
        (cl (egaf-untracked (egaf-get app :client))))
    (egaf-ui-modal
     open-p
     :key 'tg-schedule-modal
     :title "Schedule Message"
     :subtitle "Deliver your current draft automatically at a scheduled time."
     :width 360.0
     :on-close (lambda () (egaf-set app :schedule-modal-open nil))
     :body
     (when open-p
       (let ((now (round (float-time))))
         (egaf-vstack :width 'fill :gap 8.0
           (mapcar
            (lambda (slot)
              (let ((lbl (car slot))
                    (ts (cdr slot)))
                (egaf-ui-button
                 lbl :width 'fill :variant 'secondary :size 'sm
                 :on-click (lambda (_e)
                             (egaf-telegram-api-send-or-commit cl app nil nil ts)))))
            (list (cons "In 10 Minutes" (+ now 600))
                  (cons "In 1 Hour" (+ now 3600))
                  (cons "In 3 Hours" (+ now 10800))
                  (cons "Tomorrow (+24 Hours)" (+ now 86400))))))))))

(defun egaf-telegram-ui--render-thread-modal (app st vw vh)
  "Render centered Thread / Replies Inspector modal (`↩ N Replies')."
  (let* ((open-p (egaf-get app :thread-modal-open))
         (root-m (when open-p (egaf-get app :thread-root-msg)))
         (tmsgs (when open-p (egaf-get app :thread-messages)))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (ac (egaf-telegram-ui--accent-col app st))
         (card-bg (egaf-telegram-ui--search-bg app st))
         (body-h (min 380.0 (max 200.0 (- (float vh) 210.0)))))
    (egaf-telegram-ui--floating-modal
     app st open-p
     :key 'tg-thread-modal-portal :id 'tg-thread-modal
     :close-id 'tg-btn-thread-close
     :title (format "Discussion Thread (%d replies)" (length tmsgs))
     :width 480.0 :vw vw :vh vh
     :on-close (lambda () (egaf-set app :thread-modal-open nil))
     :subheader
     (when root-m
       (egaf-vstack :width 'fill :padding '(10 18) :gap 3.0
                    :bg card-bg
                    :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
         (egaf-text (or (plist-get root-m :sender_name) "Original Post")
                    :size 12.0 :weight 'bold :color ac :max-lines 1 :ellipsis t)
         (egaf-text (or (plist-get root-m :preview) "")
                    :size 12.5 :color fg :max-lines 2 :ellipsis t)))
     :body
     (if (null tmsgs)
         (egaf-box :width 'fill :height body-h :align 'center :justify 'center
           (egaf-text "Loading thread replies…" :size 12.5 :color muted))
       (egaf-scroll :scroll-id 'tg-thread-scroll :width 'fill :height body-h
         (egaf-vstack :width 'fill :padding '(10 16) :gap 8.0
           (mapcar
            (lambda (m)
              (egaf-vstack :key (format "thm-%s" (plist-get m :id))
                           :width 'fill :padding '(8 11) :gap 3.0 :radius 10.0
                           :bg card-bg
                (egaf-hstack :width 'fill :justify 'between :align 'center
                  (egaf-text (or (plist-get m :sender_name) "Member")
                             :size 12.0 :weight 'bold :color ac :max-lines 1 :ellipsis t)
                  (egaf-text (egaf-telegram-api-format-clock (plist-get m :date))
                             :size 11.0 :font "tabular" :color muted :ellipsis nil))
                (egaf-text (or (plist-get (plist-get m :content) :text)
                               (plist-get m :preview) "")
                           :width 'fill :size 13.0 :color fg :wrap t)))
            tmsgs))))
     :footer
     (list
      (egaf-ui-button
       "Reply to Thread" :variant 'primary :size 'sm
       :on-click (lambda (_e)
                   (egaf-batch
                     (egaf-set app :thread-modal-open nil)
                     (egaf-set app :reply-to root-m))
                   (egaf-focus app 'tg-composer-input)))
      (egaf-ui-button
       "Close" :variant 'secondary :size 'sm
       :on-click (lambda (_e) (egaf-set app :thread-modal-open nil)))))))

(defun egaf-telegram-ui--render-contacts-modal (app st vw vh)
  "Render 1:1 `Telegram Desktop' centered floating Contacts modal."
  (let* ((open-p (egaf-get app :contacts-modal-open))
         (cl (egaf-untracked (egaf-get app :client)))
         (contacts (when open-p (egaf-get app :contacts)))
         (cq (if open-p (downcase (string-trim (or (egaf-get app :contact-search) ""))) ""))
         (filtered (if (or (not open-p) (string-empty-p cq))
                       contacts
                     (cl-remove-if-not
                      (lambda (c)
                        (or (string-match-p (regexp-quote cq) (downcase (or (plist-get c :name) "")))
                            (string-match-p (regexp-quote cq) (downcase (or (plist-get c :username) "")))))
                      contacts)))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (ac (egaf-telegram-ui--accent-col app st))
         (body-h (min 360.0 (max 180.0 (- (float vh) 210.0)))))
    (egaf-telegram-ui--floating-modal
     app st open-p
     :key 'tg-contacts-modal-portal :id 'tg-contacts-modal
     :close-id 'tg-btn-contacts-close
     :title "Contacts" :width 404.0 :vw vw :vh vh
     :on-close (lambda () (egaf-set app :contacts-modal-open nil))
     :subheader
     (egaf-box :width 'fill :padding '(10 16)
               :border-bottom (egaf-telegram-ui--border-col app st) :border-width 1.0
       (egaf-hstack :width 'fill :height 34.0 :padding '(0 12) :gap 8.0 :radius 17.0
                    :align 'center :bg (egaf-telegram-ui--search-bg app st)
         (egaf-icon 'search :size 13.5 :color muted)
         (egaf-editable
          :id 'tg-contact-search-ed :flex 1.0 :min-width 0.0 :height 28.0 :no-focus-ring t
          :bind (egaf-bind app :contact-search)
          :placeholder "Search"
          :size 13.0 :color fg :placeholder-color muted :caret-color ac)))
     :body
     (if (null filtered)
         (egaf-box :width 'fill :height body-h :align 'center :justify 'center :padding 24.0
           (egaf-text "No contacts found" :size 13.0 :color muted))
       (egaf-scroll :scroll-id 'tg-contacts-scroll :width 'fill :height body-h
         (egaf-vstack :width 'fill :padding '(4 0)
           (mapcar
            (lambda (c)
              (let ((uid (plist-get c :id))
                    (nm (or (plist-get c :name) "Contact"))
                    (on-p (egaf-telegram-api--json-bool (plist-get c :is_online)))
                    (sub (or (plist-get c :subtitle) "offline")))
                (egaf-hstack
                 :key (format "cnt-%s" uid)
                 :id (intern (format "tg-contact-%s" uid))
                 :width 'fill :height 56.0 :padding '(6 18) :gap 12.0 :align 'center
                 :cursor 'hand
                 :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                 :on-click (lambda (_e) (egaf-telegram-api-open-user-chat cl app uid))
                 (egaf-telegram-ui--avatar uid nm (plist-get c :avatar) 40.0 st nil on-p)
                 (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                   (egaf-text nm :size 13.5 :weight 'semibold :color fg :max-lines 1 :ellipsis t)
                   (egaf-text sub :size 12.0 :color (if on-p ac muted) :max-lines 1 :ellipsis t)))))
            filtered))))
     :footer
     (list
      (egaf-ui-button
       "New Group" :id 'tg-btn-contacts-new-group :variant 'ghost :size 'sm
       :on-click (lambda (_e)
                   (egaf-batch
                     (egaf-set app :contacts-modal-open nil)
                     (egaf-set app :create-chat-title "")
                     (egaf-set app :create-chat-desc "")
                     (egaf-set app :create-chat-kind 'group))))
      (egaf-ui-button
       "Close" :id 'tg-btn-contacts-done :variant 'secondary :size 'sm
       :on-click (lambda (_e) (egaf-set app :contacts-modal-open nil)))))))

(defun egaf-telegram-ui--render-calls-modal (app st vw vh)
  "Render 1:1 `Telegram Desktop' centered floating Calls modal."
  (let* ((open-p (egaf-get app :calls-modal-open))
         (cl (egaf-untracked (egaf-get app :client)))
         (calls (when open-p (egaf-get app :calls)))
         (fg (egaf-telegram-ui--text-col app st))
         (muted (egaf-telegram-ui--muted-col app st))
         (body-h (min 360.0 (max 180.0 (- (float vh) 170.0)))))
    (egaf-telegram-ui--floating-modal
     app st open-p
     :key 'tg-calls-modal-portal :id 'tg-calls-modal
     :close-id 'tg-btn-calls-close
     :title "Calls" :width 404.0 :vw vw :vh vh
     :on-close (lambda () (egaf-set app :calls-modal-open nil))
     :body
     (if (null calls)
         (egaf-vstack :width 'fill :height body-h :gap 8.0
                      :align 'center :justify 'center :padding 24.0
           (egaf-telegram-ui--icon-phone 28.0 muted 'tg-calls-empty-ic)
           (egaf-text "No recent voice or video calls" :size 13.0 :color muted))
       (egaf-scroll :scroll-id 'tg-calls-scroll :width 'fill :height body-h
         (egaf-vstack :width 'fill :padding '(4 0)
           (mapcar
            (lambda (c)
              (let* ((cid (plist-get c :chat_id))
                     (title (or (plist-get c :title) "Call"))
                     (out-p (egaf-telegram-api--json-bool (plist-get c :is_outgoing)))
                     (missed (egaf-telegram-api--json-bool (plist-get c :is_missed)))
                     (dur (or (plist-get c :duration) 0))
                     (vid-p (egaf-telegram-api--json-bool (plist-get c :is_video))))
                (egaf-hstack
                 :key (format "call-%s" (plist-get c :id))
                 :width 'fill :height 58.0 :padding '(8 18) :gap 12.0 :align 'center
                 :cursor 'hand
                 :hover (list :bg (egaf-telegram-ui--hover-bg app st))
                 :on-click (lambda (_e)
                             (egaf-set app :calls-modal-open nil)
                             (egaf-telegram-api-select-chat cl app cid))
                 (egaf-telegram-ui--avatar cid title (plist-get c :avatar) 40.0 st)
                 (egaf-vstack :flex 1.0 :gap 2.5 :overflow 'hidden
                   (egaf-text title :size 13.5 :weight 'semibold
                              :color (if missed "#EF4444" fg) :max-lines 1 :ellipsis t)
                   (egaf-text (format "%s %s%s"
                                      (cond (missed "Missed")
                                            (out-p "Outgoing")
                                            (t "Incoming"))
                                      (if vid-p "Video Call" "Call")
                                      (if (> dur 0)
                                          (format " · %s" (egaf-telegram-api-format-duration dur))
                                        ""))
                              :size 12.0 :color muted :max-lines 1 :ellipsis t))
                 (egaf-text (egaf-telegram-api-format-chat-time (plist-get c :date))
                            :size 11.5 :font "tabular" :color muted :ellipsis nil))))
            calls))))
     :footer
     (list
      (egaf-spacer)
      (egaf-ui-button
       "Close" :id 'tg-btn-calls-done :variant 'secondary :size 'sm
       :on-click (lambda (_e) (egaf-set app :calls-modal-open nil)))))))

(defun egaf-telegram-ui--render-settings-modal (app st vw vh)
  "Render 1:1 `Telegram Desktop' centered floating Settings modal dialog."
  (let ((open-p (or (egaf-get app :settings-modal-open)
                    (eq (egaf-get app :tab) 'settings))))
    (when open-p
      (let* ((cl (egaf-untracked (egaf-get app :client)))
             (me (egaf-get app :me))
             (demo-p (egaf-get app :demo-mode))
             (cur-th (egaf-get app :theme 'emacs))
             (fg (egaf-telegram-ui--text-col app st))
             (muted (egaf-telegram-ui--muted-col app st))
             (ac (egaf-telegram-ui--accent-col app st))
             (card-bg (egaf-telegram-ui--search-bg app st))
             (bd (egaf-telegram-ui--border-col app st))
             (host-def-bg (or (ignore-errors (face-background 'default nil t)) "#263238"))
             (host-hl-bg (or (ignore-errors (face-background 'highlight nil t)) "#37474F"))
             (body-h (min 520.0 (max 220.0 (- (float vh) 168.0))))
             (close-fn (lambda ()
                         (egaf-batch
                           (egaf-set app :settings-modal-open nil)
                           (when (eq (egaf-untracked (egaf-get app :tab)) 'settings)
                             (egaf-set app :tab 'chats))))))
        (egaf-telegram-ui--floating-modal
         app st t
         :key 'tg-settings-modal-portal :id 'tg-settings-modal
         :close-id 'tg-btn-settings-close
         :title "Settings" :width 444.0 :vw vw :vh vh
         :on-close close-fn
         :body
         (egaf-scroll :scroll-id 'tg-settings-scroll :width 'fill :height body-h
           (egaf-vstack :width 'fill :padding '(14 18 18 18) :gap 14.0
             (egaf-hstack
              :width 'fill :padding '(12 14) :gap 13.0 :radius 12.0
              :bg card-bg :align 'center :overflow 'hidden
              (egaf-telegram-ui--avatar
               (or (plist-get me :id) 0)
               (or (plist-get me :name) "Telegram User")
               (plist-get me :avatar)
               54.0 st nil t)
              (egaf-vstack :flex 1.0 :gap 2.5 :overflow 'hidden
                (egaf-text (or (plist-get me :name) "Telegram User")
                           :size 14.5 :weight 'bold :color fg :max-lines 1 :ellipsis t)
                (egaf-text (if me
                               (string-join
                                (delq nil
                                      (list (let ((ph (or (plist-get me :phone) "")))
                                              (unless (string-empty-p ph)
                                                (if (string-prefix-p "+" ph) ph (concat "+" ph))))
                                            (let ((un (or (plist-get me :username) "")))
                                              (unless (string-empty-p un) (concat "@" un)))))
                                " · ")
                             "TDLib Session")
                           :size 12.0 :color muted :max-lines 1 :ellipsis t))
              (egaf-ui-button
               "Edit" :id 'tg-btn-settings-edit-profile :variant 'secondary :size 'xs
               :on-click (lambda (_e)
                           (funcall close-fn)
                           (egaf-telegram-api-open-my-profile cl app))))

             (egaf-vstack :width 'fill :padding '(12 14) :gap 11.0 :radius 12.0 :bg card-bg
               (egaf-text "Appearance" :size 12.0 :weight 'bold :color ac)
               (egaf-hstack :width 'fill :gap 8.0
                 (mapcar
                  (lambda (spec)
                    (let* ((th-id (nth 0 spec))
                           (lbl (nth 1 spec))
                           (sw-a (nth 2 spec))
                           (sw-b (nth 3 spec))
                           (sw-c (nth 4 spec))
                           (act-p (eq cur-th th-id)))
                      (egaf-vstack
                       :key (format "thc-%s" th-id)
                       :id (intern (format "tg-theme-card-%s" th-id))
                       :flex 1.0 :padding '(9 8) :gap 7.0 :radius 10.0
                       :bg (egaf-telegram-ui--sidebar-bg app st)
                       :border (if act-p ac bd)
                       :border-width (if act-p 1.5 1.0)
                       :align 'center :cursor 'hand
                       :on-click (lambda (_e)
                                   (egaf-telegram-ui-apply-style app th-id nil)
                                   (egaf-telegram-api-save-settings app))
                       (egaf-hstack :gap 4.0 :align 'center
                         (egaf-box :width 15.0 :height 15.0 :radius 999.0 :bg sw-a
                                   :border "#00000022" :border-width 1.0)
                         (egaf-box :width 15.0 :height 15.0 :radius 999.0 :bg sw-b
                                   :border "#00000022" :border-width 1.0)
                         (egaf-box :width 15.0 :height 15.0 :radius 999.0 :bg sw-c
                                   :border "#00000022" :border-width 1.0))
                       (egaf-text lbl :size 12.0 :weight (if act-p 'bold 'medium)
                                  :color (if act-p ac fg) :ellipsis nil))))
                  (list (list 'emacs "Emacs"
                              host-def-bg
                              host-hl-bg
                              (or (egaf-style-get st :accent) "#5A9EE6"))
                        (list 'tg-night "Night" "#1E2126" "#252930" "#21374F")
                        (list 'tg-day   "Day"   "#F8F9FB" "#FFFFFF" "#DFECFA"))))
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
                 (egaf-text "UI Font" :size 12.8 :weight 'medium :color fg)
                 (egaf-ui-segmented
                  '((system "SF × 苹方") (wenkai "霞鹜文楷") (sarasa-geek "更纱黑体"))
                  :id 'tg-set-font :bind :font-preset :item-width 74.0
                  :on-change (lambda (v)
                               (egaf-telegram-ui-apply-style app nil v)
                               (egaf-telegram-api-save-settings app))))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "Show Chat Folders Rail" :size 12.8 :weight 'medium :color fg)
                 (egaf-ui-toggle
                  :id 'tg-set-rail :bind :folder-rail-open
                  :on-change (lambda (_v) (egaf-telegram-api-save-settings app)))))

             (egaf-vstack :width 'fill :padding '(12 14) :gap 10.0 :radius 12.0 :bg card-bg
               (egaf-text "Chat & Privacy" :size 12.0 :weight 'bold :color ac)
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
                 (egaf-text "Composer Enter Key" :size 12.8 :weight 'medium :color fg)
                 (egaf-ui-segmented
                  '((send "RET Send") (newline "RET Newline"))
                  :id 'tg-set-ret :bind :ret-behavior :item-width 86.0
                  :on-change (lambda (_v) (egaf-telegram-api-save-settings app))))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-vstack :flex 1.0 :gap 1.5
                   (egaf-text "Auto-Read Receipts" :size 12.8 :weight 'medium :color fg)
                   (egaf-text "Disable for Stealth Ghost Read (press R to mark read)"
                              :size 11.0 :color muted :wrap t))
                 (egaf-ui-toggle
                  :id 'tg-set-autoread :bind :auto-read
                  :on-change (lambda (_v) (egaf-telegram-api-save-settings app)))))

             (egaf-vstack :width 'fill :padding '(12 14) :gap 10.0 :radius 12.0 :bg card-bg
               (egaf-text "Connection & Proxy" :size 12.0 :weight 'bold :color ac)
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
                 (egaf-text "Proxy" :size 12.8 :weight 'medium :color fg)
                 (egaf-ui-segmented
                  '(("direct" "Direct") ("socks5" "SOCKS5 :7890") ("http" "HTTP :7890"))
                  :id 'tg-set-proxy :bind :proxy-mode :item-width 86.0
                  :on-change (lambda (v)
                               (egaf-telegram-api-save-settings app)
                               (egaf-telegram-api-call
                                cl "set_proxy"
                                (list :mode v
                                      :server (or (egaf-untracked (egaf-get app :proxy-server)) "127.0.0.1")
                                      :port (or (egaf-untracked (egaf-get app :proxy-port)) 7890))
                                nil)))))

             (egaf-hstack :width 'fill :padding '(10 14) :radius 12.0 :bg card-bg
                          :justify 'between :align 'center
               (egaf-text (if demo-p "Demo Preview Mode" "TDLib Isolated Session")
                          :size 12.2 :color muted)
               (if demo-p
                   (egaf-ui-button "Connect Live TDLib" :id 'tg-btn-exit-demo
                                   :size 'xs :variant 'primary
                                   :on-click (lambda (_e) (egaf-telegram-api-exit-demo cl app)))
                 (egaf-ui-button
                  "Log Out" :size 'xs :variant 'danger
                  :on-click (lambda (_e)
                              (funcall close-fn)
                              (egaf-ui-confirm
                               app :title "Log out of Telegram?"
                               :subtitle "Isolated TDLib session in ~/.emacs.d/egaf-telegram will be signed out."
                               :confirm-label "Log Out" :danger t
                               :on-confirm
                               (lambda ()
                                 (egaf-telegram-api-call
                                  cl "auth_logout" nil
                                  (lambda (ok data _e)
                                    (when ok
                                      (egaf-telegram-api--apply-auth-snapshot app data)))))))))))))))))

(egaf-defcomponent egaf-telegram-ui--overlays-comp (&key st vw vh)
  "Isolated host for slide-out Navigation Drawer and Centered Floating Modals."
  (let* ((app (egaf-use-app))
         (drawer-info-p (and (< vw 1060.0)
                             (egaf-get app :info-open)
                             (egaf-get app :has-active-chat))))
    (egaf-box :position 'absolute :left 0.0 :top 0.0 :width 0.0 :height 0.0
      (egaf-ui-drawer
       drawer-info-p
       :key 'tg-info-drawer :side 'right
       :width (min 310.0 (max 240.0 (- vw 48.0)))
       :title "Chat Info"
       :on-close (lambda () (egaf-set app :info-open nil))
       :body (when drawer-info-p
               (egaf-telegram-ui--render-info-body app st))
       :style st)
      (egaf-telegram-ui--render-nav-drawer app st vh)
      (egaf-telegram-ui--render-settings-modal app st vw vh)
      (egaf-telegram-ui--render-contacts-modal app st vw vh)
      (egaf-telegram-ui--render-calls-modal app st vw vh)
      (egaf-telegram-ui--render-my-profile-modal app st)
      (egaf-telegram-ui--render-create-chat-modal app st)
      (egaf-telegram-ui--render-create-poll-modal app st)
      (egaf-telegram-ui--render-join-chat-modal app st)
      (egaf-telegram-ui--render-schedule-modal app st)
      (egaf-telegram-ui--render-thread-modal app st vw vh)
      (egaf-telegram-ui--render-forward-modal app st))))

;;;; Authentication Screen & Root Responsive Workstation Shell

(defun egaf-telegram-ui--render-auth-screen (app st vw)
  "Render Telegram Desktop QR Login / Phone / 2FA Authentication card."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (astate (egaf-get app :auth-state 'initializing))
         (aerr (or (egaf-get app :auth-error) ""))
         (qr-path (or (egaf-get app :qr-path) ""))
         (hint (or (egaf-get app :password-hint) ""))
         (pmode (or (egaf-get app :proxy-mode) "direct"))
         (card-w (min 430.0 (max 280.0 (- vw 36.0)))))
    (egaf-zstack :width 'fill :height 'fill :bg (egaf-telegram-ui--canvas-bg app st)
      (egaf-scroll :scroll-id 'tg-auth-scroll :width 'fill :height 'fill
                   :bg (egaf-telegram-ui--canvas-bg app st)
        (egaf-vstack :width 'fill :min-height 620.0 :padding '(28 16)
                     :align 'center :justify 'center
          (egaf-vstack
           :width card-w :padding '(26 24) :gap 16.0 :radius 16.0
           :bg (egaf-style-get st :bg)
           :border (egaf-style-get st :border) :border-width 1.0
           :align 'center
           (egaf-box :width 56.0 :height 56.0 :radius 999.0
                     :bg "#3390EC" :align 'center :justify 'center
             (egaf-telegram-ui--icon-plane 28.0 "#FFFFFF" 'tg-auth-logo))
           (unless (string-empty-p aerr)
             (egaf-box :width 'fill :padding '(8 12) :radius 8.0
                       :bg (egaf-style-get st :danger-soft)
                       :border (egaf-style-get st :danger) :border-width 1.0
               (egaf-text aerr :width 'fill :size 12.0
                          :color (egaf-style-get st :danger) :wrap t)))
           (pcase astate
             ('missing-tdlib
              (egaf-vstack :width 'fill :gap 10.0 :align 'center
                (egaf-text "TDLib Dynamic Library Not Found"
                           :size 16.0 :weight 'bold :color (egaf-style-get st :text))
                (egaf-text "Install TDLib (`~/td/tdlib` or Homebrew) and set `egaf-telegram-tdjson-library`."
                           :width 'fill :size 12.5 :color (egaf-style-get st :text-secondary)
                           :align 'center :wrap t)))
             ('wait-phone
              (egaf-vstack :width 'fill :gap 12.0 :align 'center
                (egaf-text "Sign in to Telegram" :size 17.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (egaf-text "Enter your phone number with country code (e.g. +8613800138000)."
                           :width 'fill :size 12.5 :color (egaf-style-get st :text-muted)
                           :align 'center :wrap t)
                (egaf-ui-input
                 :id 'tg-auth-phone-input :bind :auth-phone :width 'fill
                 :label "Phone Number" :placeholder "+86 138 0013 8000"
                 :on-submit (lambda (v)
                              (egaf-telegram-api-call
                               cl "auth_send_phone" (list :phone v)
                               (lambda (ok data err)
                                 (if ok
                                     (egaf-telegram-api--apply-auth-snapshot app data)
                                   (egaf-set app :auth-error (or err "Failed")))))))
                (egaf-ui-button
                 "Next" :id 'tg-btn-send-phone :variant 'primary :width 'fill
                 :on-click (lambda (_e)
                             (egaf-telegram-api-call
                              cl "auth_send_phone"
                              (list :phone (egaf-untracked (egaf-get app :auth-phone)))
                              (lambda (ok data err)
                                (if ok
                                    (egaf-telegram-api--apply-auth-snapshot app data)
                                  (egaf-set app :auth-error (or err "Failed")))))))
                (egaf-ui-button
                 "Log in by QR Code" :id 'tg-btn-switch-qr :variant 'ghost :size 'sm
                 :on-click (lambda (_e)
                             (egaf-telegram-api-call
                              cl "auth_use_qr" nil
                              (lambda (ok data _e)
                                (when ok (egaf-telegram-api--apply-auth-snapshot app data))))))))
             ('wait-code
              (egaf-vstack :width 'fill :gap 12.0 :align 'center
                (egaf-text "Enter Verification Code" :size 17.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (egaf-text "We sent a login code to the Telegram app on your other device."
                           :width 'fill :size 12.5 :color (egaf-style-get st :text-muted)
                           :align 'center :wrap t)
                (egaf-ui-input
                 :id 'tg-auth-code-input :bind :auth-code :width 'fill
                 :label "Telegram Code" :placeholder "12345"
                 :on-submit (lambda (v)
                              (egaf-telegram-api-call
                               cl "auth_send_code" (list :code v)
                               (lambda (ok data err)
                                 (if ok
                                     (egaf-telegram-api--apply-auth-snapshot app data)
                                   (egaf-set app :auth-error (or err "Invalid code")))))))
                (egaf-ui-button
                 "Verify Code" :id 'tg-btn-send-code :variant 'primary :width 'fill
                 :on-click (lambda (_e)
                             (egaf-telegram-api-call
                              cl "auth_send_code"
                              (list :code (egaf-untracked (egaf-get app :auth-code)))
                              (lambda (ok data err)
                                (if ok
                                    (egaf-telegram-api--apply-auth-snapshot app data)
                                  (egaf-set app :auth-error (or err "Invalid code")))))))))
             ('wait-password
              (egaf-vstack :width 'fill :gap 12.0 :align 'center
                (egaf-text "Two-Step Verification" :size 17.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (egaf-text (if (string-empty-p hint)
                               "Enter your two-step verification cloud password."
                             (format "Cloud password required (Hint: %s)" hint))
                           :width 'fill :size 12.5 :color (egaf-style-get st :text-muted)
                           :align 'center :wrap t)
                (egaf-editable
                 :id 'tg-auth-pwd-input :width 'fill :height 36.0 :padding '(0 12)
                 :password t :bind (egaf-bind app :auth-password)
                 :placeholder "Cloud Password"
                 :size 13.0 :color (egaf-style-get st :text)
                 :bg (egaf-style-get st :input-bg)
                 :border (list 1.0 (egaf-style-get st :border)) :radius 8.0
                 :on-submit (lambda (v)
                              (egaf-telegram-api-call
                               cl "auth_send_password" (list :password v)
                               (lambda (ok data err)
                                 (if ok
                                     (egaf-telegram-api--apply-auth-snapshot app data)
                                   (egaf-set app :auth-error (or err "Wrong password")))))))
                (egaf-ui-button
                 "Unlock" :id 'tg-btn-send-pwd :variant 'primary :width 'fill
                 :on-click (lambda (_e)
                             (egaf-telegram-api-call
                              cl "auth_send_password"
                              (list :password (egaf-untracked (egaf-get app :auth-password)))
                              (lambda (ok data err)
                                (if ok
                                    (egaf-telegram-api--apply-auth-snapshot app data)
                                  (egaf-set app :auth-error (or err "Wrong password")))))))))
             (_
              (egaf-vstack :width 'fill :gap 12.0 :align 'center
                (egaf-text "Log in to Telegram by QR Code"
                           :size 17.0 :weight 'bold :color (egaf-style-get st :text)
                           :align 'center)
                (if (egaf-telegram-api-file-exists-p qr-path)
                    (egaf-box :width 224.0 :height 224.0 :padding 8.0 :radius 14.0
                              :bg "#FFFFFF"
                              :border (egaf-style-get st :border) :border-width 1.0
                              :align 'center :justify 'center
                      (egaf-image qr-path :width 208.0 :height 208.0 :fit 'contain))
                  (egaf-box :width 208.0 :height 208.0 :radius 14.0
                            :bg (egaf-style-get st :surface-2)
                            :align 'center :justify 'center :padding 16.0
                    (egaf-text "Connecting to Telegram MTProto…"
                               :size 12.5 :color (egaf-style-get st :text-muted)
                               :align 'center :wrap t)))
                (egaf-vstack :width 'fill :gap 5.0 :padding '(4 8)
                  (egaf-text "1. Open Telegram on your phone"
                             :size 12.5 :color (egaf-style-get st :text-secondary))
                  (egaf-text "2. Go to Settings > Devices > Link Desktop Device"
                             :size 12.5 :color (egaf-style-get st :text-secondary))
                  (egaf-text "3. Point your phone at this screen to confirm login"
                             :size 12.5 :color (egaf-style-get st :text-secondary)))
                (egaf-ui-button
                 "Log in by Phone Number" :id 'tg-btn-switch-phone
                 :variant 'ghost :size 'sm
                 :on-click (lambda (_e)
                             (egaf-telegram-api-call
                              cl "auth_use_phone" nil
                              (lambda (ok data _e)
                                (when ok (egaf-telegram-api--apply-auth-snapshot app data)))))))))
           (egaf-divider :width 'fill :color (egaf-style-get st :border-subtle))
           (egaf-hstack :width 'fill :gap 6.0 :wrap t :align 'center :justify 'center
             (egaf-ui-button
              "Direct" :id 'tg-proxy-direct :size 'xs
              :variant (if (equal pmode "direct") 'secondary 'ghost)
              :active (equal pmode "direct")
              :on-click (lambda (_e)
                          (egaf-set app :proxy-mode "direct")
                          (egaf-telegram-api-save-settings app)
                          (egaf-telegram-api-call cl "set_proxy" '(:mode "direct") nil)))
             (egaf-ui-button
              "SOCKS5 :7890" :id 'tg-proxy-socks :size 'xs
              :variant (if (equal pmode "socks5") 'secondary 'ghost)
              :active (equal pmode "socks5")
              :on-click (lambda (_e)
                          (egaf-set app :proxy-mode "socks5")
                          (egaf-telegram-api-save-settings app)
                          (egaf-telegram-api-call
                           cl "set_proxy" '(:mode "socks5" :server "127.0.0.1" :port 7890) nil)))
             (egaf-ui-button
              "HTTP :7890" :id 'tg-proxy-http :size 'xs
              :variant (if (equal pmode "http") 'secondary 'ghost)
              :active (equal pmode "http")
              :on-click (lambda (_e)
                          (egaf-set app :proxy-mode "http")
                          (egaf-telegram-api-save-settings app)
                          (egaf-telegram-api-call
                           cl "set_proxy" '(:mode "http" :server "127.0.0.1" :port 7890) nil)))
             (egaf-ui-button
              "Preview Demo" :id 'tg-btn-enter-demo :size 'xs :variant 'secondary
              :on-click (lambda (_e) (egaf-telegram-api-enter-demo cl app))))))))))

(defun egaf-telegram-ui-cycle-theme (app)
  "Cycle `egaf-telegram' appearance across `emacs', `tg-night', and `tg-day'."
  (let ((nxt (pcase (egaf-untracked (egaf-get app :theme))
               ('emacs    'tg-night)
               ('tg-night 'tg-day)
               (_         'emacs))))
    (egaf-telegram-ui-apply-style app nxt nil)
    (egaf-telegram-api-save-settings app)))

(defun egaf-telegram-ui-cycle-font (app)
  "Cycle `egaf-telegram' typography across `egaf-telegram-font-presets'."
  (let* ((keys (mapcar #'car egaf-telegram-font-presets))
         (cur (egaf-untracked (egaf-get app :font-preset)))
         (idx (or (cl-position cur keys :test #'eq) 0))
         (nxt (nth (mod (1+ idx) (max 1 (length keys))) keys))
         (meta (alist-get nxt egaf-telegram-font-presets)))
    (egaf-telegram-ui-apply-style app nil nxt)
    (egaf-telegram-api-save-settings app)
    (egaf-telegram-api-notify
     app (format "Typography: %s" (or (plist-get meta :label) nxt)) 'info 1.6)))

(defun egaf-telegram-ui-render (app st vw vh)
  "Render responsive `egaf-telegram' shell using structural-only root signals.
When `:media-open' is active, skips rendering the occluded 2-pane workspace
underneath so 24 FPS video frames and photo zoom run in < 0.3 ms!"
  (let ((astate (egaf-get app :auth-state 'initializing))
        (demo-p (egaf-get app :demo-mode)))
    (if (and (not (eq astate 'ready)) (not demo-p))
        (egaf-telegram-ui--render-auth-screen app st vw)
      (if (egaf-get app :media-open)
          (egaf-telegram-ui--media-viewer-comp
           :key 'tg-media-viewer-comp :st st :vw vw :vh vh)
        (let* ((has-folders (egaf-get app :has-folders))
               (show-rail (and has-folders (>= vw 920.0) (egaf-get app :folder-rail-open)))
               (show-compact-folders (and has-folders (not show-rail)))
               (narrow-p (< vw 680.0))
               (wide-info-p (and (>= vw 1060.0)
                                 (egaf-get app :info-open)
                                 (egaf-get app :has-active-chat)))
               (mobile-pane (egaf-get app :mobile-pane 'chats))
               (list-w (cond (narrow-p (float vw))
                             ((< vw 920.0) 276.0)
                             (t 343.0)))
               (conv-w (max 260.0
                            (- vw
                               (if show-rail 62.0 0.0)
                               (if narrow-p 0.0 list-w)
                               (if wide-info-p 292.0 0.0)))))
          (egaf-zstack :width 'fill :height 'fill :bg (egaf-telegram-ui--sidebar-bg app st)
            (egaf-hstack :width 'fill :height 'fill :overflow 'hidden
              (when show-rail
                (egaf-telegram-ui--folder-rail-comp
                 :key 'tg-folder-rail-comp :st st))
              (when (or (not narrow-p) (eq mobile-pane 'chats))
                (egaf-telegram-ui--chat-list-comp
                 :key 'tg-chat-list-comp :st st
                 :width list-w :show-rail show-rail
                 :show-compact-folders show-compact-folders))
              (when (or (not narrow-p) (eq mobile-pane 'conversation))
                (egaf-telegram-ui--render-conversation-pane
                 app st conv-w narrow-p))
              (when wide-info-p
                (egaf-telegram-ui--info-dock-comp
                 :key 'tg-info-dock-comp :st st)))
            (egaf-telegram-ui--overlays-comp
             :key 'tg-overlays-comp :st st :vw vw :vh vh)))))))

(defun egaf-telegram-ui-render-sidebar (app st vw vh)
  "Render docked side-window mini Telegram client beside Emacs code buffers."
  (egaf-telegram-ui-render app st vw vh))

(provide 'egaf-telegram-ui)
;;; egaf-telegram-ui.el ends here
