;;; reel-ui.el --- 3-Zone 60 FPS GPU Stage, Media Bin, Inspector & Timeline for Reel -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Industrial 3-zone NLE stage & direct-manipulation 6-track timeline UI:
;; - Component-isolated top toolbar, collapsible Left Media & FX Bin, center
;;   WYSIWYG 60 FPS GPU Monitor (Auto-Zoom, Color Grade glaze, Spotlight /
;;   Callout / Redact interactive overlays, Rule-of-Thirds safe grid, chapter
;;   pill, keystroke HUD & styled bilingual captions), SMPTE transport bar,
;;   4-mode Context Inspector (`舞台 / 调色 / 混音 / 片头尾' + item editors),
;;   and 6-track `egaf-ui-timeline' with direct mouse drag-move & edge trim.
;; - Strict visual restraint: read-only telemetry uses tabular semantic text +
;;   `1px' hairlines (never button-like pill badges), 34 dp peer-bar parity,
;;   and responsive adaptation across `1280px+', `860px', and `500px' splits.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'reel-model)
(require 'reel-ui-views)

(declare-function reel-toggle-play "reel" (&optional app))
(declare-function reel-step-frame "reel" (app delta-sec))
(declare-function reel-cycle-shuttle-rate "reel" (&optional app))
(declare-function reel-toggle-monitor-mute "reel" (&optional app))
(declare-function reel-import-file "reel" (file &optional app mode))
(declare-function reel-prompt-import "reel" (&optional app mode))
(declare-function reel-prompt-import-bgm "reel" (&optional app))
(declare-function reel-save-project "reel" (&optional app))
(declare-function reel-toggle-record "reel" (&optional app))
(declare-function reel-quick-jump "reel" ())
(declare-function reel-dispatch "reel" ())
(declare-function reel-prompt-import-lut "reel" (&optional app))
(declare-function reel-synthesize-telemetry "reel" (&optional app))

(defvar reel-bin-width)
(defvar reel-inspector-width)

(defconst reel-ui--peer-bar-height 34.0
  "Unified `34.0 dp' height across Left Bin, Monitor, and Right Inspector.")

(defun reel-ui--hairline (st &optional h)
  "Render a `1px' vertical hairline divider of height H (default 12 dp)."
  (egaf-box :width 1.0 :height (float (or h 12.0))
            :bg (egaf-style-get st :border-subtle)
            :flex-shrink 0.0))

(defun reel-ui--wallpaper-swatches ()
  "Return `(ID LABEL GRADIENT)' items for `egaf-ui-swatch-picker'."
  (mapcar (lambda (w) (list (nth 0 w) (nth 1 w) (nth 2 w)))
          reel-model-wallpapers))

(defun reel-ui--aspect-label (aspect)
  "Return compact display label for symbol ASPECT."
  (or (nth 1 (assq aspect reel-model-aspects)) "16:9"))

(defun reel-ui--find-by-id (items id)
  "Return element in ITEMS whose `:id' equals ID."
  (cl-find-if (lambda (x) (equal (plist-get x :id) id)) items))

;;;; 1. Component-Isolated Top Responsive Toolbar

(egaf-defcomponent reel-ui--header (&key compact-p ultra-narrow-p bin-p inspector-p)
  "Top toolbar isolated from `:playhead' ticks for O(1) playback reuse."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (rec-p (egaf-get app :recording))
         (rec-sec (float (or (egaf-get app :record-elapsed) 0.0)))
         (exp-kind (egaf-get app :exporting))
         (exp-prog (float (or (egaf-get app :export-progress) 0.0)))
         (has-undo (not (null (egaf-get app :undo-stack))))
         (has-redo (not (null (egaf-get app :redo-stack))))
         (aspect (egaf-get app :aspect 'widescreen))
         (theme (egaf-get app :theme 'emacs)))
    (egaf-ui-toolbar
     :id 'reel-toolbar
     :breakpoint 960.0
     :left
     (egaf-hstack :gap 5.0 :align 'center
       (egaf-ui-button
        (if rec-p (format "停录 %.1fs" rec-sec) "录制")
        :id 'reel-btn-record
        :variant (if rec-p 'danger 'secondary)
        :size 'xs
        :icon (if rec-p 'stop 'record)
        :tooltip "开始或停止原生屏幕/窗口录制 (R)"
        :on-click (lambda (_e) (reel-toggle-record app)))
       (egaf-ui-button
        (if ultra-narrow-p "导入" "+ 素材")
        :id 'reel-btn-import
        :variant 'ghost :size 'xs :icon 'folder
        :tooltip "导入视频素材到当前工程 (o 替换 / O 追加)"
        :on-click (lambda (_e) (reel-prompt-import app 'append)))
       (unless ultra-narrow-p
         (list
          (egaf-ui-icon-button
           'download :id 'reel-btn-save :size 26.0 :variant 'ghost
           :tooltip "保存当前非线性工程快照 (P)"
           :on-click (lambda (_e) (reel-save-project app)))
          (egaf-ui-icon-button
           'undo :id 'reel-btn-undo :size 26.0 :variant 'ghost
           :tooltip "撤销上一步剪辑修改 (u)"
           :color (if has-undo
                      (egaf-style-get st :text-secondary)
                    (egaf-style-get st :text-subtle))
           :on-click (lambda (_e) (reel-model-undo app)))
          (egaf-ui-icon-button
           'redo :id 'reel-btn-redo :size 26.0 :variant 'ghost
           :tooltip "重做编辑 (U)"
           :color (if has-redo
                      (egaf-style-get st :text-secondary)
                    (egaf-style-get st :text-subtle))
           :on-click (lambda (_e) (reel-model-redo app))))))
     :center
     (egaf-ui-segmented
      '((stage "舞台")
        (media "素材")
        (captions "台词")
        (capture "捕获")
        (export "导出"))
      :bind :tab :id 'reel-tabs
      :item-width (if ultra-narrow-p 46.0 58.0))
     :right
     (egaf-hstack :gap 5.0 :align 'center
       (unless compact-p
         (egaf-ui-button
          (reel-ui--aspect-label aspect)
          :id 'reel-btn-aspect :variant 'secondary :size 'xs :icon 'crop
          :tooltip "切换舞台与导出画幅比例 (16:9 / 4:3 / 1:1 / 9:16)"
          :on-click
          (lambda (ev)
            (egaf-ui-popup-menu
             app ev
             (mapcar (lambda (entry)
                       (let ((sym (car entry))
                             (lbl (format "%s · %s" (nth 1 entry) (nth 3 entry))))
                         (list lbl
                               (lambda ()
                                 (reel-model-push-undo app)
                                 (egaf-set app :aspect sym))
                               :icon (if (eq sym aspect) 'check 'crop))))
                     reel-model-aspects)))))
       (unless compact-p
         (egaf-ui-icon-button
          'sidebar :id 'reel-btn-bin :size 26.0 :variant 'ghost
          :active bin-p
          :tooltip "展开或收起左侧素材与特效箱 (b)"
          :on-click (lambda (_e) (egaf-update app :bin-open #'not))))
       (unless ultra-narrow-p
         (egaf-ui-button
          "检视器"
          :id 'reel-btn-inspector :variant 'ghost :size 'xs :icon 'sliders
          :active inspector-p
          :tooltip "展开或收起右侧属性检视器 (i)"
          :on-click (lambda (_e) (egaf-update app :inspector-open #'not))))
       (unless compact-p
         (list
          (egaf-ui-appearance-button
           :app app :id 'reel-btn-font :compact t
           :on-open-settings
           (lambda ()
             (egaf-ui-preferences-open app :title "Reel 舞台与排版偏好设置")))
          (egaf-ui-button
           (egaf-theme-label theme)
           :id 'reel-btn-theme :variant 'ghost :size 'xs
           :icon (egaf-theme-icon theme st)
           :tooltip "切换原生 / 浅色 / 深色主题 (t)"
           :on-click (lambda (_e) (egaf-cycle-palette app)))
          (egaf-ui-icon-button
           'settings :id 'reel-btn-prefs :size 26.0 :variant 'ghost
           :tooltip "偏好设置 (C-,)"
           :on-click
           (lambda (_e)
             (egaf-ui-preferences-open app :title "Reel 舞台与排版偏好设置")))))
       (egaf-ui-icon-button
        'info :id 'reel-btn-help :size 26.0 :variant 'ghost
        :tooltip "打开居中 GPU 命令与快捷键面板 (?)"
        :on-click (lambda (_e) (reel-dispatch)))
       (if exp-kind
           (egaf-ui-progress-ring
            exp-prog :id 'reel-export-ring :size 28.0 :thickness 2.6
            :label (format "%d%%" (round (* exp-prog 100.0)))
            :tooltip "正在后台硬件编码渲染成片...")
         (egaf-ui-button
          (if ultra-narrow-p "导出" "导出成片")
          :id 'reel-btn-export-cta :variant 'cta :size 'xs :icon 'download
          :tooltip "一键硬件加速渲染 60 FPS MP4 大师成片 (e)"
          :on-click (lambda (_e) (reel-model-trigger-export app 'mp4))))))))

;;;; 2. Left Collapsible Media, Packaging & Callout Bin (`34.0 dp' Peer Header)

(egaf-defcomponent reel-ui--media-bin (&key panel-width panel-height)
  "Left NLE Media Pool, Motion Cards & Callout Effects drawer on wide stage."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (btab (egaf-get app :bin-tab 'assets))
         (assets (egaf-get app :assets))
         (bgm-title (or (egaf-get app :bgm-title) ""))
         (bgm-file (or (egaf-get app :bgm-file) ""))
         (cpreset (egaf-get app :color-preset 'neutral))
         (num-fnt (or (egaf-style-get st :font-num) "tabular")))
    (egaf-vstack :width panel-width :height panel-height :flex-shrink 0.0
                 :bg (egaf-style-get st :surface)
                 :border-right (list 1.0 (egaf-style-get st :border))
      ;; 34.0 dp Peer Sub-Header
      (egaf-hstack :width 'fill :height reel-ui--peer-bar-height
                   :padding '(0 8) :align 'center :justify 'center
                   :bg (egaf-style-get st :surface-chrome)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-ui-segmented
         '((assets "素材") (fx "包装") (ann "标注"))
         :bind :bin-tab :id 'reel-bin-tabs :height 24.0 :item-width 62.0))
      (egaf-scroll :scroll-id 'reel-bin-scroll
                   :width 'fill :flex 1.0 :padding 10.0
        (pcase btab
          ('fx
           (egaf-vstack :width 'fill :gap 12.0
             (egaf-vstack :width 'fill :gap 6.0
               (egaf-text "片头片尾与章节胶囊" :size 11.0 :weight 'bold
                          :color (egaf-style-get st :text-secondary))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "Keynote 片头卡" :size 11.5
                            :color (egaf-style-get st :text))
                 (egaf-ui-toggle :id 'reel-bin-intro :bind :intro-enabled))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "片尾行动召唤卡" :size 11.5
                            :color (egaf-style-get st :text))
                 (egaf-ui-toggle :id 'reel-bin-outro :bind :outro-enabled))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "右上角章节胶囊" :size 11.5
                            :color (egaf-style-get st :text))
                 (egaf-ui-toggle :id 'reel-bin-chpill :bind :chapter-pill-enabled)))
             (egaf-divider)
             (egaf-vstack :width 'fill :gap 6.0
               (egaf-text "一键影调 LUT 预设" :size 11.0 :weight 'bold
                          :color (egaf-style-get st :text-secondary))
               (cl-loop
                for entry in reel-model-color-presets
                for pid = (car entry)
                for plbl = (nth 1 entry)
                for active-p = (eq pid cpreset)
                collect
                (let ((target-p pid))
                  (egaf-ui-button
                   plbl
                   :id (intern (format "reel-bin-lut-%s" pid))
                   :variant (if active-p 'secondary 'ghost)
                   :active active-p :size 'xs :width 'fill
                   :on-click
                   (lambda (_e)
                     (reel-model-push-undo app)
                     (egaf-set app :color-preset target-p))))))))
          ('ann
           (egaf-vstack :width 'fill :gap 8.0
             (egaf-text "向当前播放头插入视觉引导与隐私保护层："
                        :size 11.0 :color (egaf-style-get st :text-muted) :wrap t)
             (egaf-ui-button
              "+ 聚光灯高亮区" :id 'reel-bin-add-spot
              :variant 'secondary :size 'xs :width 'fill :icon 'sparkles
              :on-click (lambda (_e)
                          (reel-model-add-annotation-at-playhead app 'spotlight)))
             (egaf-ui-button
              "+ 指引高亮线框" :id 'reel-bin-add-callout
              :variant 'secondary :size 'xs :width 'fill :icon 'crop
              :on-click (lambda (_e)
                          (reel-model-add-annotation-at-playhead app 'callout)))
             (egaf-ui-button
              "+ 隐私马赛克遮罩" :id 'reel-bin-add-redact
              :variant 'secondary :size 'xs :width 'fill :icon 'layers
              :on-click (lambda (_e)
                          (reel-model-add-annotation-at-playhead app 'redact)))
             (egaf-divider)
             (egaf-ui-button
              "+ 平滑推进运镜" :id 'reel-bin-add-zoom
              :variant 'ghost :size 'xs :width 'fill :icon 'video
              :on-click (lambda (_e) (reel-model-add-zoom-at-playhead app)))
             (egaf-ui-button
              "+ 1.4s 画面定格" :id 'reel-bin-add-freeze
              :variant 'ghost :size 'xs :width 'fill :icon 'clock
              :on-click (lambda (_e) (reel-model-add-freeze-at-playhead app)))
             (egaf-ui-button
              "+ 章节时间锚点" :id 'reel-bin-add-marker
              :variant 'ghost :size 'xs :width 'fill :icon 'list
              :on-click (lambda (_e) (reel-model-add-marker-at-playhead app)))))
          (_
           (egaf-vstack :width 'fill :gap 8.0
             (egaf-grid :width 'fill :gap 5.0 :cols '((:fr 1) auto)
               (egaf-ui-button
                "导入视频" :id 'reel-bin-import :variant 'secondary :size 'xs
                :width 'fill :icon 'plus
                :on-click (lambda (_e) (reel-prompt-import app 'append)))
               (egaf-ui-button
                "配乐" :id 'reel-bin-bgm :variant 'ghost :size 'xs :icon 'music
                :on-click (lambda (_e) (reel-prompt-import-bgm app))))
             (cl-loop
              for a in assets
              for aid = (plist-get a :id)
              for atitle = (or (plist-get a :title) "Clip")
              for adur = (float (or (plist-get a :duration) 0.0))
              for aw = (or (plist-get a :width) 1280)
              for ah = (or (plist-get a :height) 720)
              for thumb = (reel-model-frame-at (plist-get a :frames) adur (* 0.2 adur))
              collect
              (let ((target-aid aid))
                (egaf-vstack :width 'fill :padding 7.0 :gap 5.0 :radius 6.0
                             :bg (egaf-style-get st :bg-subtle)
                             :border (list 1.0 (egaf-style-get st :border-subtle))
                  (egaf-hstack :width 'fill :gap 7.0 :align 'center
                    (when (and (stringp thumb) (not (string-empty-p thumb)))
                      (egaf-image thumb :width 42.0 :height 26.0 :radius 3.0
                                  :fit 'cover :flex-shrink 0.0))
                    (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                      (egaf-text atitle :size 11.5 :weight 'medium
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-text (format "%dx%d · %.1fs" aw ah adur)
                                 :size 10.0 :font num-fnt
                                 :color (egaf-style-get st :text-muted)
                                 :ellipsis t)))
                  (egaf-ui-button
                   "+ 追加至时间轴"
                   :id (intern (format "reel-stage-bin-append-%s" aid))
                   :variant 'ghost :size 'xs :width 'fill
                   :on-click
                   (lambda (_e)
                     (reel-model-append-asset-to-timeline app target-aid 'fade))))))
             (unless (string-empty-p bgm-file)
               (egaf-hstack :width 'fill :padding '(6 8) :gap 6.0 :radius 6.0
                            :align 'center
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                 (egaf-icon 'music :size 12.0 :color (egaf-style-get st :accent))
                 (egaf-text bgm-title :size 11.0 :flex 1.0
                            :color (egaf-style-get st :text-secondary)
                            :ellipsis t))))))))))

;;;; 3. WYSIWYG 60 FPS Screen Studio Monitor & SMPTE Transport Bar

(defun reel-ui--synthetic-screen (st src-sec zoom-state inner-w inner-h)
  "Render crisp procedural dark-UI preview canvas when frames list is empty."
  (let* ((phase (* (float (or src-sec 0.0)) 1.35))
         (card-x (+ 0.24 (* 0.34 (+ 0.5 (* 0.5 (sin phase))))))
         (card-y (+ 0.18 (* 0.22 (+ 0.5 (* 0.5 (cos (* phase 0.72)))))))
         (fx (float (or (plist-get zoom-state :fx) 0.5)))
         (fy (float (or (plist-get zoom-state :fy) 0.5)))
         (accent (egaf-style-get st :accent)))
    (egaf-zstack :width inner-w :height inner-h :bg "#0d1117" :overflow 'hidden
                 :pointer-events 'none
      (egaf-box :position 'absolute :left 0.0 :top 0.0
                :width (* inner-w 0.18) :height inner-h :bg "#161b22")
      (egaf-box :position 'absolute :left (* inner-w 0.18) :top 0.0
                :width (* inner-w 0.82) :height (max 16.0 (* inner-h 0.08))
                :bg "#1c2128")
      (egaf-box :position 'absolute
                :left (* inner-w 0.22) :top (* inner-h 0.14)
                :width (* inner-w 0.35) :height (* inner-h 0.36)
                :radius 6.0 :bg "#21262d")
      (egaf-box :position 'absolute
                :left (* inner-w 0.60) :top (* inner-h 0.14)
                :width (* inner-w 0.35) :height (* inner-h 0.36)
                :radius 6.0 :bg "#1f2937")
      (egaf-box :position 'absolute
                :left (* inner-w 0.22) :top (* inner-h 0.55)
                :width (* inner-w 0.73) :height (* inner-h 0.36)
                :radius 6.0 :bg "#161b22")
      (egaf-box :position 'absolute
                :left (* inner-w card-x) :top (* inner-h card-y)
                :width (max 36.0 (* inner-w 0.16))
                :height (max 22.0 (* inner-h 0.14))
                :radius 6.0 :bg (egaf-color-alpha accent 0.75))
      (egaf-box :position 'absolute
                :left (- (* inner-w fx) 9.0)
                :top (- (* inner-h fy) 9.0)
                :width 18.0 :height 18.0 :radius 999.0
                :border (list 1.5 (egaf-color-alpha "#ffffff" 0.65))))))

(defun reel-ui--grade-glaze (color-preset brightness)
  "Return subtle GPU overlay tint approximating COLOR-PRESET and BRIGHTNESS."
  (cond
   ((eq color-preset 'cinema-warm) "#f59e0b14")
   ((eq color-preset 'cool-tech)   "#38bdf814")
   ((eq color-preset 'mono)        "#64748b2e")
   ((> (float (or brightness 0.0)) 0.06) "#ffffff12")
   ((< (float (or brightness 0.0)) -0.06) "#00000024")
   (t nil)))

(defun reel-ui--render-annotation-layer (ann vid-w vid-h ui-ratio selected-p)
  "Render WYSIWYG Spotlight, Callout, or Redact overlay on `(VID-W x VID-H)'."
  (let* ((akind (or (plist-get ann :kind) 'spotlight))
         (ax (* (max 0.0 (min 0.92 (float (or (plist-get ann :x) 0.25)))) vid-w))
         (ay (* (max 0.0 (min 0.92 (float (or (plist-get ann :y) 0.25)))) vid-h))
         (aw (max 24.0 (min (- vid-w ax) (* (float (or (plist-get ann :w) 0.4)) vid-w))))
         (ah (max 18.0 (min (- vid-h ay) (* (float (or (plist-get ann :h) 0.3)) vid-h))))
         (col (or (plist-get ann :color) "#60a5fa"))
         (lbl (or (plist-get ann :label) "")))
    (list
     ;; Spotlight 4-quadrant dim surround
     (when (eq akind 'spotlight)
       (let ((dim "#06090f8c"))
         (list
          (when (> ay 0.5)
            (egaf-box :position 'absolute :left 0.0 :top 0.0
                      :width vid-w :height ay :bg dim :pointer-events 'none))
          (when (< (+ ay ah) (- vid-h 0.5))
            (egaf-box :position 'absolute :left 0.0 :top (+ ay ah)
                      :width vid-w :height (- vid-h (+ ay ah))
                      :bg dim :pointer-events 'none))
          (when (> ax 0.5)
            (egaf-box :position 'absolute :left 0.0 :top ay
                      :width ax :height ah :bg dim :pointer-events 'none))
          (when (< (+ ax aw) (- vid-w 0.5))
            (egaf-box :position 'absolute :left (+ ax aw) :top ay
                      :width (- vid-w (+ ax aw)) :height ah
                      :bg dim :pointer-events 'none)))))
     ;; Target Rectangle (Spotlight ring / Callout box / Privacy Redact block)
     (egaf-box :position 'absolute :left ax :top ay :width aw :height ah
               :radius 6.0 :pointer-events 'none
               :align 'center :justify 'center
               :bg (pcase akind
                     ('redact "#111827f0")
                     ('callout (egaf-color-alpha col 0.10))
                     (_ 'transparent))
               :border (list (if selected-p 2.2 1.6)
                             (if (eq akind 'redact) "#f43f5e88" col))
       (when (eq akind 'redact)
         (egaf-text "REDACTED"
                    :size (max 9.0 (* 10.5 ui-ratio))
                    :weight 'bold :color "#94a3b8" :ellipsis t)))
     ;; Optional Floating Callout Pill above box (hidden on tiny <240dp stage)
     (when (and (>= vid-h 240.0)
                (not (eq akind 'redact))
                (not (string-empty-p lbl)))
       (egaf-box :position 'absolute
                 :left ax
                 :top (if (< ay 36.0)
                          (min (max 4.0 (- vid-h 22.0)) (+ ay ah 4.0))
                        (- ay 24.0))
                 :padding '(2 8) :radius 6.0
                 :bg "#090d16e0" :border (list 1.0 (egaf-color-alpha col 0.65))
                 :pointer-events 'none
         (egaf-text lbl :size (max 9.0 (min 12.5 (* 11.0 ui-ratio)))
                    :weight 'bold :color "#f8fafc" :ellipsis t))))))

(defun reel-ui--render-card-preview (kind app ui-ratio stage-w stage-h)
  "Render WYSIWYG Keynote Intro or Outro motion card preview on GPU stage."
  (let* ((intro-p (eq kind 'intro))
         (eyebrow (if intro-p
                      (or (egaf-get app :cover-badge) "EMACS GFX · REEL")
                    "READY IN GNU EMACS 29.1+"))
         (headline (if intro-p
                       (or (egaf-get app :intro-title) (egaf-get app :title) "Reel")
                     (or (egaf-get app :outro-headline) "Build Studio Demos in Emacs")))
         (sub (if intro-p
                  (or (egaf-get app :intro-subtitle) (egaf-get app :cover-subtitle) "")
                (or (egaf-get app :outro-cmd) "M-x reel"))))
    (egaf-vstack :width stage-w :height stage-h :padding 24.0 :gap 10.0
                 :align 'center :justify 'center
                 :bg '(:linear 135 "#0f172a" "#1e1b4b")
      (egaf-box :padding '(3 12) :radius 999.0
                :bg "#3b82f624" :border '(1.0 "#60a5fa66")
        (egaf-text eyebrow :size (max 9.5 (* 11.0 ui-ratio))
                   :weight 'bold :color "#93c5fd"))
      (egaf-text headline
                 :size (max 16.0 (* (if intro-p 28.0 22.0) ui-ratio))
                 :weight 'bold :color "#f8fafc" :align 'center :ellipsis t)
      (egaf-box :width (max 48.0 (* 88.0 ui-ratio)) :height 2.5 :radius 2.0
                :bg "#60a5fa")
      (unless (string-empty-p sub)
        (egaf-box :padding (if intro-p '(2 0) '(6 16))
                  :radius (if intro-p 0.0 8.0)
                  :bg (if intro-p 'transparent "#090d16d8")
                  :border (unless intro-p '(1.0 "#6366f166"))
          (egaf-text sub :size (max 10.5 (* 13.5 ui-ratio))
                     :color (if intro-p "#cbd5e1" "#e2e8f0")
                     :align 'center :ellipsis t))))))

(defun reel-ui--render-dual-trim (trim st stage-w stage-h)
  "Render 50/50 Dual-Up Trim Slip Monitor comparing Out-frame vs In-frame."
  (let* ((lt (or (plist-get trim :left-title) "上段出点"))
         (rt (or (plist-get trim :right-title) "下段入点"))
         (ls (float (or (plist-get trim :left-sec) 0.0)))
         (rs (float (or (plist-get trim :right-sec) 0.0)))
         (lf (or (plist-get trim :left-frame) ""))
         (rf (or (plist-get trim :right-frame) ""))
         (tr (or (plist-get trim :transition) 'none))
         (tr-lbl (or (nth 1 (assq tr reel-model-transitions)) "硬切"))
         (seam (float (or (plist-get trim :seam-sec) 0.0)))
         (card-w (max 88.0 (* 0.5 (- stage-w 34.0))))
         (card-h (max 66.0 (- stage-h 54.0)))
         (img-h (max 44.0 (- card-h 26.0)))
         (num-fnt (or (egaf-style-get st :font-num) "tabular")))
    (egaf-vstack :width stage-w :height stage-h :padding 10.0 :gap 6.0
                 :align 'center :justify 'center :bg "#0b0f17"
      (egaf-hstack :width 'fill :padding '(0 6) :justify 'between :align 'center
        (egaf-text "双联切点修剪监视器 (Trim Slip)"
                   :size 11.0 :weight 'bold :color "#e2e8f0" :ellipsis t)
        (egaf-text (format "切点 %s · %s"
                           (reel-model-format-time seam t) tr-lbl)
                   :size 10.5 :font num-fnt :color "#93c5fd" :ellipsis nil))
      (egaf-hstack :width 'fill :gap 10.0 :align 'center :justify 'center
        (cl-loop
         for side in (list (list lt ls lf) (list rt rs rf))
         for s-lbl = (nth 0 side)
         for s-sec = (nth 1 side)
         for s-img = (nth 2 side)
         collect
         (egaf-vstack :width card-w :height card-h :radius 7.0 :overflow 'hidden
                      :bg "#111827" :border '(1.0 "#ffffff24")
           (egaf-hstack :width 'fill :height 24.0 :padding '(0 8)
                        :justify 'between :align 'center
                        :bg "#161e2e" :border-bottom '(1.0 "#ffffff14")
             (egaf-text s-lbl :size 10.0 :weight 'medium
                        :color "#cbd5e1" :ellipsis t)
             (egaf-text (reel-model-format-time s-sec t)
                        :size 10.0 :font num-fnt :color "#94a3b8" :ellipsis nil))
           (if (and (stringp s-img) (not (string-empty-p s-img)))
               (egaf-image s-img :width card-w :height img-h :fit 'cover)
             (egaf-box :width card-w :height img-h :align 'center :justify 'center
               (egaf-text "Decoding..." :size 10.5 :color "#64748b")))))))))

(defun reel-ui--rgb-scope (st rgb-plist)
  "Render 32-bin GPU vector RGB waveform/histogram scope card."
  (let* ((rb (vconcat (plist-get rgb-plist :r)))
         (gb (vconcat (plist-get rgb-plist :g)))
         (bb (vconcat (plist-get rgb-plist :b)))
         (luma (float (or (plist-get rgb-plist :luma_avg) 24.0)))
         (clip (float (or (plist-get rgb-plist :highlight_clip_pct) 0.0)))
         (num-fnt (or (egaf-style-get st :font-num) "tabular")))
    (egaf-vstack :width 'fill :padding 8.0 :gap 5.0 :radius 6.0
                 :bg (egaf-style-get st :bg-subtle)
                 :border (list 1.0 (egaf-style-get st :border-subtle))
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-text "RGB 分量示波器" :size 10.5 :weight 'bold
                   :color (egaf-style-get st :text-secondary))
        (egaf-text (format "Y %.1f%% · 高光 %.1f%%" luma clip)
                   :size 10.0 :font num-fnt
                   :color (egaf-style-get st :text-muted)))
      (egaf-vector
       :key 'reel-rgb-vec :width 'fill :height 54.0 :view-box 'pixel
       :pointer-events 'none
       :render
       (lambda (w h)
         (let ((cmds (list (list :line :x1 0.0 :y1 (* 0.5 h) :x2 w :y2 (* 0.5 h)
                                 :stroke (egaf-color-alpha (egaf-style-get st :border) 0.45)
                                 :line-width 1.0))))
           (dolist (ch (list (cons rb "#f87171cc")
                             (cons gb "#60a5fa99")
                             (cons bb "#818cf8cc")))
             (let* ((vec (car ch))
                    (col (cdr ch))
                    (n (length vec)))
               (when (> n 1)
                 (let ((pts nil))
                   (dotimes (i n)
                     (let* ((v (max 0.02 (min 1.0 (float (or (aref vec i) 0.1)))))
                            (px (* (/ (float i) (float (1- n))) w))
                            (py (- h 3.0 (* v (- h 6.0)))))
                       (push (list px py) pts)))
                   (push (list :polyline :points (nreverse pts)
                               :stroke col :line-width 1.4)
                         cmds)))))
           (nreverse cmds)))))))

(defun reel-ui--lufs-meter (st lufs-plist)
  "Render EBU R128 Integrated LUFS, LRA & True-Peak readout bar."
  (let* ((ilufs (float (or (plist-get lufs-plist :integrated_lufs) -18.0)))
         (lra (float (or (plist-get lufs-plist :lra_lu) 7.0)))
         (tp (float (or (plist-get lufs-plist :true_peak_dbtp) -2.0)))
         (pct (max 0.04 (min 1.0 (/ (+ ilufs 42.0) 42.0))))
         (target-pct (/ (+ -16.0 42.0) 42.0))
         (num-fnt (or (egaf-style-get st :font-num) "tabular")))
    (egaf-vstack :width 'fill :padding 8.0 :gap 6.0 :radius 6.0
                 :bg (egaf-style-get st :bg-subtle)
                 :border (list 1.0 (egaf-style-get st :border-subtle))
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-text "EBU R128 响度表" :size 10.5 :weight 'bold
                   :color (egaf-style-get st :text-secondary))
        (egaf-text (if (<= ilufs -65.0)
                       "纯画面片段（自动静音轨）"
                     (format "I %.1f LUFS · TP %.1f dB" ilufs tp))
                   :size 10.0 :font num-fnt
                   :color (if (> tp -0.5)
                              (egaf-style-get st :danger)
                            (egaf-style-get st :text-muted))))
      (egaf-zstack :width 'fill :height 8.0 :radius 999.0 :overflow 'hidden
                   :bg (egaf-style-get st :track)
        (egaf-box :position 'absolute :left 0.0 :top 0.0
                  :width (list :ratio pct) :height 8.0 :radius 999.0
                  :bg (if (> ilufs -12.0)
                          (egaf-style-get st :danger)
                        (egaf-style-get st :accent)))
        (egaf-box :position 'absolute :left (list :ratio target-pct) :top 0.0
                  :width 1.5 :height 8.0 :bg (egaf-style-get st :text)))
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-text (format "LRA %.1f LU" lra) :size 9.5 :font num-fnt
                   :color (egaf-style-get st :text-subtle))
        (egaf-text "母带基准 -16.0 LUFS" :size 9.5 :font num-fnt
                   :color (egaf-style-get st :text-subtle))))))

(egaf-defcomponent reel-ui--stage-panel (&key avail-w avail-h compact-p show-top-bar)
  "WYSIWYG 60 FPS GPU Monitor + Telemetry Strip + SMPTE Transport Bar."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (ph (float (or (egaf-get app :playhead) 0.0)))
         (playing-p (egaf-get app :playing))
         (muted-p (egaf-get app :monitor-muted))
         (shuttle (float (or (egaf-get app :shuttle-rate) 1.0)))
         (clips (egaf-get app :clips))
         (assets (egaf-get app :assets))
         (out-dur (max 0.2 (float (or (egaf-get app :out-duration) 10.0))))
         (fallback-dur (max 0.5 (float (or (egaf-get app :src-duration) 10.0))))
         (zooms (egaf-get app :zooms))
         (captions (egaf-get app :captions))
         (huds (egaf-get app :keys-hud))
         (annotations (egaf-get app :annotations))
         (markers (egaf-get app :markers))
         (wp-id (egaf-get app :wallpaper 'obsidian))
         (wp-fill (nth 2 (reel-model-wallpaper-entry wp-id)))
         (aspect (egaf-get app :aspect 'widescreen))
         (pad-dp (float (or (egaf-get app :padding) 44.0)))
         (rad-dp (float (or (egaf-get app :radius) 14.0)))
         (shadow-mode (egaf-get app :shadow 'floating))
         (win-bar-p (egaf-get app :window-bar))
         (safe-grid-p (egaf-get app :safe-grid))
         (card-preview (egaf-get app :card-preview))
         (trim-preview (egaf-get app :trim-preview))
         (dual-pinned (egaf-get app :dual-trim-pinned))
         (smart-reframe-p (egaf-get app :smart-reframe t))
         (clicks (egaf-get app :clicks))
         (lut-title (or (egaf-get app :lut-title) ""))
         (cpreset (egaf-get app :color-preset 'neutral))
         (bright (float (or (egaf-get app :brightness) 0.0)))
         (cap-style (egaf-get app :caption-style 'glass))
         (bilingual-p (egaf-get app :bilingual t))
         (ch-pill-p (egaf-get app :chapter-pill-enabled t))
         (sel-kind (egaf-get app :selected-kind))
         (sel-id (egaf-get app :selected-id))
         (in-pt (egaf-get app :in-point))
         (out-pt (egaf-get app :out-point))
         (title (or (egaf-get app :title) "Reel Showcase"))
         ;; Map playhead -> active clip, asset, source timestamp & frame
         (mapped (reel-model-output-to-source clips ph fallback-dur))
         (src-sec (car mapped))
         (active-clip (cdr mapped))
         (active-asset (reel-model-clip-asset
                        assets active-clip (egaf-get app :source-file)))
         (src-file (or (and active-clip (plist-get active-clip :file))
                       (and active-asset (plist-get active-asset :file))
                       (egaf-get app :source-file) ""))
         (src-w (or (and active-asset (plist-get active-asset :width))
                    (egaf-get app :src-width) 1280))
         (src-h (or (and active-asset (plist-get active-asset :height))
                    (egaf-get app :src-height) 720))
         (src-fps (or (and active-asset (plist-get active-asset :fps))
                      (egaf-get app :src-fps) 30))
         (src-dur (max 0.5 (float (or (and active-asset (plist-get active-asset :duration))
                                      fallback-dur))))
         (frames (or (and active-asset (plist-get active-asset :frames))
                     (egaf-get app :frames)))
         (frame-file (reel-model-stage-frame-at app src-file src-dur frames src-sec))
         (z-state (reel-model-zoom-at zooms ph))
         (z-scale (float (or (plist-get z-state :scale) 1.0)))
         (z-fx (float (or (plist-get z-state :fx) 0.5)))
         (z-fy (float (or (plist-get z-state :fy) 0.5)))
         (active-cap (reel-model-active-overlay-at captions ph))
         (active-hud (reel-model-active-overlay-at huds ph))
         (active-anns (cl-remove-if-not
                       (lambda (a)
                         (and (>= ph (float (or (plist-get a :start) 0.0)))
                              (<= ph (float (or (plist-get a :end) 0.0)))))
                       annotations))
         (active-ch (and ch-pill-p (reel-model-active-chapter-at markers ph)))
         ;; Stage viewport sizing inside `(avail-w x (avail-h - top - bottom))'
         (top-h (if show-top-bar reel-ui--peer-bar-height 0.0))
         (bot-h 40.0)
         (box-max-w (max 200.0 (- (float avail-w) 22.0)))
         (box-max-h (max 120.0 (- (float avail-h) top-h bot-h 14.0)))
         (stage-ar (reel-model-aspect-ratio aspect src-w src-h))
         (stage-w (min box-max-w (* box-max-h stage-ar)))
         (stage-h (/ stage-w (max 0.3 stage-ar)))
         (ui-ratio (/ (min stage-w stage-h) 420.0))
         (eff-pad (max 0.0 (min (* 0.24 (min stage-w stage-h)) (* pad-dp ui-ratio 0.55))))
         (bar-h (if win-bar-p (max 15.0 (min 24.0 (* 22.0 ui-ratio))) 0.0))
         (inner-avail-w (max 80.0 (- stage-w (* 2.0 eff-pad))))
         (inner-avail-h (max 60.0 (- stage-h (* 2.0 eff-pad) bar-h)))
         (src-ar (/ (float (max 1 src-w)) (float (max 1 src-h))))
         (out-inner-ar (/ inner-avail-w (max 1.0 inner-avail-h)))
         (smart-crop-p (and smart-reframe-p (< out-inner-ar (* src-ar 0.84))))
         (vid-w (if smart-crop-p
                    inner-avail-w
                  (min inner-avail-w (* inner-avail-h src-ar))))
         (vid-h (if smart-crop-p
                    inner-avail-h
                  (/ vid-w (max 0.3 src-ar))))
         (active-click
          (cl-find-if (lambda (ck)
                        (let ((dt (- ph (float (or (plist-get ck :sec) -9.0)))))
                          (and (>= dt -0.04) (<= dt 0.42))))
                      clicks))
         (eff-rad (max 0.0 (min 24.0 (* rad-dp (max 0.65 ui-ratio)))))
         (max-dx (* 0.5 vid-w (max 0.0 (- z-scale 1.0))))
         (max-dy (* 0.5 vid-h (max 0.0 (- z-scale 1.0))))
         (tx (max (- max-dx) (min max-dx (* (- 0.5 z-fx) vid-w z-scale))))
         (ty (max (- max-dy) (min max-dy (* (- 0.5 z-fy) vid-h z-scale))))
         (glaze (reel-ui--grade-glaze cpreset bright))
         (card-shadow
          (pcase shadow-mode
            ('none nil)
            ('subtle '(:blur 12.0 :dy 4.0 :color "#00000042"))
            ('cinema '(:blur 34.0 :dy 14.0 :color "#00000090"))
            (_       '(:blur 22.0 :dy 8.0 :color "#00000068"))))
         (num-fnt (or (egaf-style-get st :font-num) "tabular"))
         (med-tools-p (>= (float avail-w) 560.0))
         (full-tools-p (and (not compact-p) (>= (float avail-w) 690.0)))
         (smpte-p (and full-tools-p (>= (float avail-w) 820.0)))
         (frame-step (/ 1.0 (max 15.0 (min 60.0 (float src-fps))))))
    (egaf-vstack :width 'fill :height avail-h :justify 'between :align 'center
                 :bg (egaf-style-get st :bg)
                 :dom-ignore t
      ;; Top 34.0 dp Peer Monitor Telemetry & Guide Bar
      (when show-top-bar
        (egaf-hstack :width 'fill :height reel-ui--peer-bar-height
                     :padding '(0 12) :gap 8.0
                     :align 'center :justify 'between :overflow 'hidden
                     :bg (egaf-style-get st :surface-chrome)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          ;; Left: Pure semantic read-only telemetry separated by 1px hairlines
          (egaf-hstack :gap 7.0 :align 'center :flex 1.0 :overflow 'hidden
            (egaf-text (or (and active-clip (plist-get active-clip :label)) title)
                       :size 11.5 :weight 'medium
                       :color (egaf-style-get st :text) :ellipsis t)
            (unless compact-p
              (list
               (reel-ui--hairline st 11.0)
               (egaf-text (format "%dx%d → %s"
                                  src-w src-h (reel-ui--aspect-label aspect))
                          :size 11.0 :font num-fnt
                          :color (egaf-style-get st :text-muted) :ellipsis nil)
               (when (> z-scale 1.03)
                 (list
                  (reel-ui--hairline st 11.0)
                  (egaf-text (format "Zoom %.2fx" z-scale)
                             :size 11.0 :font num-fnt :weight 'medium
                             :color (egaf-style-get st :accent) :ellipsis nil)))
               (unless (eq cpreset 'neutral)
                 (list
                  (reel-ui--hairline st 11.0)
                  (egaf-text (or (nth 1 (assq cpreset reel-model-color-presets)) "")
                             :size 11.0 :color (egaf-style-get st :text-secondary)
                             :ellipsis nil)))
               (unless (string-empty-p lut-title)
                 (list
                  (reel-ui--hairline st 11.0)
                  (egaf-text (format "LUT %s" lut-title)
                             :size 11.0 :color (egaf-style-get st :accent)
                             :ellipsis t))))))
          ;; Right: Interactive Monitor Toggles (Dual Trim, Safe Grid, Intro/Outro Preview, Mute)
          (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
            (unless compact-p
              (list
               (egaf-ui-button
                "双联" :id 'reel-mon-dual-trim :variant 'ghost :size 'xs
                :active (or dual-pinned (not (null trim-preview)))
                :tooltip "双联切点修剪监视器：同屏对比上段出点与下段入点 (T)"
                :on-click (lambda (_e) (reel-model-toggle-dual-trim app)))
               (egaf-ui-button
                "片头" :id 'reel-mon-intro-prev :variant 'ghost :size 'xs
                :active (eq card-preview 'intro)
                :tooltip "在监视器内实时预览 Keynote 片头卡"
                :on-click (lambda (_e)
                            (egaf-set app :card-preview
                                      (unless (eq card-preview 'intro) 'intro))))
               (egaf-ui-button
                "片尾" :id 'reel-mon-outro-prev :variant 'ghost :size 'xs
                :active (eq card-preview 'outro)
                :tooltip "在监视器内实时预览片尾行动召唤卡"
                :on-click (lambda (_e)
                            (egaf-set app :card-preview
                                      (unless (eq card-preview 'outro) 'outro))))
               (egaf-ui-button
                "构图线" :id 'reel-mon-grid :variant 'ghost :size 'xs :icon 'grid
                :active safe-grid-p
                :tooltip "显示或隐藏三分构图线与 90% 字幕安全框 (g)"
                :on-click (lambda (_e) (egaf-update app :safe-grid #'not)))))
            (egaf-ui-icon-button
             (if muted-p 'volume-mute 'volume)
             :id 'reel-btn-mute :size 25.0 :variant 'ghost
             :active (not muted-p)
             :tooltip (if muted-p "已静音监听（点击开启 mpv 同步原声监听 m）"
                        "原声监听开启中（点击静音 m）")
             :on-click (lambda (_e) (reel-toggle-monitor-mute app))))))
      ;; Center Stage Viewport Box
      (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                :padding '(6 10) :overflow 'hidden
        (egaf-zstack
         :id 'reel-stage-backdrop
         :width stage-w :height stage-h :radius 10.0 :overflow 'hidden
         :align 'center :justify 'center
         :bg wp-fill
         :border (list 1.0 (egaf-style-get st :border))
         (cond
          (trim-preview
           (reel-ui--render-dual-trim trim-preview st stage-w stage-h))
          ((memq card-preview '(intro outro))
           (reel-ui--render-card-preview card-preview app ui-ratio stage-w stage-h))
          (t
           (list
            ;; Framed Video Window Card (macOS header + GPU Auto-Zoom viewport)
            (egaf-vstack
             :width vid-w :height (+ vid-h bar-h)
             :radius eff-rad :overflow 'hidden
             :bg "#0d1117"
             :shadow card-shadow
             :border (list 1.0 "#ffffff22")
             (when (> bar-h 0.0)
               (egaf-hstack :width vid-w :height bar-h :padding '(0 10) :gap 6.0
                            :align 'center :bg "#161922"
                            :border-bottom '(1.0 "#ffffff14")
                 (egaf-box :width 8.5 :height 8.5 :radius 999.0 :bg "#ff5f57")
                 (egaf-box :width 8.5 :height 8.5 :radius 999.0 :bg "#febc2e")
                 (egaf-box :width 8.5 :height 8.5 :radius 999.0 :bg "#28c840")
                 (egaf-spacer)
                 (egaf-text title :size 10.0 :color "#94a3b8" :ellipsis t)
                 (egaf-spacer)))
             (egaf-zstack
              :id 'reel-stage-video
              :width vid-w :height vid-h :overflow 'hidden :cursor 'hand
              :tooltip "点击画面设定推进运镜焦点（选中标注时点击可直接移动标注位置）"
              :on-click
              (lambda (ev)
                (let* ((fx (max 0.06 (min 0.94 (float (or (plist-get ev :fraction-x) 0.5)))))
                       (fy (max 0.06 (min 0.94 (float (or (plist-get ev :fraction-y) 0.5)))))
                       (sel-ann (and (eq (egaf-untracked (egaf-get app :selected-kind))
                                         'annotation)
                                     (reel-ui--find-by-id
                                      (egaf-untracked (egaf-get app :annotations))
                                      (egaf-untracked (egaf-get app :selected-id))))))
                  (if sel-ann
                      (let* ((aw (float (or (plist-get sel-ann :w) 0.4)))
                             (ah (float (or (plist-get sel-ann :h) 0.3)))
                             (nx (reel-model--round2 (max 0.0 (min (- 1.0 aw) (- fx (* 0.5 aw))))))
                             (ny (reel-model--round2 (max 0.0 (min (- 1.0 ah) (- fy (* 0.5 ah)))))))
                        (reel-model-push-undo app)
                        (reel-model-update-item
                         app :annotations (plist-get sel-ann :id)
                         (list :x nx :y ny)))
                    (let ((zid (or (plist-get z-state :id)
                                   (and (eq (egaf-untracked (egaf-get app :selected-kind)) 'zoom)
                                        (egaf-untracked (egaf-get app :selected-id))))))
                      (if zid
                          (progn
                            (reel-model-push-undo app)
                            (reel-model-update-item app :zooms zid (list :fx fx :fy fy))
                            (egaf-batch
                              (egaf-set app :selected-kind 'zoom)
                              (egaf-set app :selected-id zid))
                            (egaf-ui-notify
                             app (format "已更新镜头焦点至 (%d%%, %d%%)"
                                         (round (* fx 100.0)) (round (* fy 100.0)))
                             :variant 'info :duration 1.5))
                        (reel-model-add-zoom-at-playhead app fx fy))))))
              ;; Transformed inner video + annotations (so zoom tracks UI & redactions!)
              (egaf-zstack
               :width vid-w :height vid-h
               :transform (when (> z-scale 1.002)
                            (list :scale z-scale :tx tx :ty ty))
               (if (and (stringp frame-file) (not (string-empty-p frame-file)))
                   (egaf-image frame-file :width vid-w :height vid-h :fit 'cover
                               :pointer-events 'none)
                 (reel-ui--synthetic-screen st src-sec z-state vid-w vid-h))
               (when glaze
                 (egaf-box :position 'absolute :left 0.0 :top 0.0
                           :width vid-w :height vid-h :bg glaze
                           :pointer-events 'none))
               (cl-loop
                for ann in active-anns
                collect (reel-ui--render-annotation-layer
                         ann vid-w vid-h ui-ratio
                         (and (eq sel-kind 'annotation)
                              (equal (plist-get ann :id) sel-id))))
               ;; Live Cursor Click-Ripple Ring
               (when active-click
                 (let* ((dt (max 0.0 (- ph (float (or (plist-get active-click :sec) 0.0)))))
                        (prog (min 1.0 (/ dt 0.42)))
                        (rsz (+ 22.0 (* 26.0 prog)))
                        (cx (- (* (float (or (plist-get active-click :x) 0.5)) vid-w)
                               (* 0.5 rsz)))
                        (cy (- (* (float (or (plist-get active-click :y) 0.5)) vid-h)
                               (* 0.5 rsz))))
                   (egaf-box :position 'absolute :left cx :top cy
                             :width rsz :height rsz :radius 999.0
                             :border (list 2.0 (egaf-color-alpha "#60a5fa" (- 0.95 (* 0.75 prog))))
                             :bg (egaf-color-alpha "#60a5fa" (- 0.22 (* 0.20 prog)))
                             :pointer-events 'none))))))
            ;; Top-Right Chapter Pill Overlay
            (when active-ch
              (let ((cidx (car active-ch))
                    (cmk (cdr active-ch)))
                (egaf-hstack :position 'absolute :right 12.0 :top 10.0
                             :padding '(3 10) :gap 6.0 :radius 7.0 :align 'center
                             :bg "#090d16dd" :border '(1.0 "#60a5fa55")
                             :pointer-events 'none
                  (egaf-box :width 5.5 :height 5.5 :radius 999.0 :bg "#60a5fa")
                  (egaf-text (format "%02d · %s" cidx (or (plist-get cmk :label) ""))
                             :size (max 9.5 (min 12.0 (* 11.0 ui-ratio)))
                             :weight 'bold :color "#e2e8f0" :ellipsis t
                             :max-width (* stage-w 0.36)))))
            ;; Keystroke HUD Floating Pill Overlay (top-left inside video area, clear of traffic lights & chapter pill)
            (when active-hud
              (let ((hud-x (+ (* 0.5 (- stage-w vid-w)) 10.0))
                    (hud-y (+ (* 0.5 (- stage-h (+ vid-h bar-h))) bar-h 8.0)))
                (egaf-box :position 'absolute :left hud-x :top hud-y
                          :padding '(4 11) :radius 7.0
                          :bg "#0b0f19e6" :border '(1.0 "#ffffff33")
                          :shadow '(:blur 12.0 :dy 3.0 :color "#00000055")
                          :pointer-events 'none
                  (egaf-text (or (plist-get active-hud :keys) "")
                             :size (max 10.0 (min 14.0 (* 12.0 ui-ratio)))
                             :font (egaf-style-get st :font-mono)
                             :weight 'bold :color "#f8fafc" :ellipsis nil))))
            ;; Styled Bilingual Subtitle Stage Overlay
            (when active-cap
              (let ((p-txt (or (plist-get active-cap :primary) ""))
                    (s-txt (if bilingual-p (or (plist-get active-cap :secondary) "") ""))
                    (clean-p (eq cap-style 'clean))
                    (banner-p (eq cap-style 'banner))
                    (bcast-p (eq cap-style 'broadcast)))
                (egaf-box :position 'absolute :left 0.0 :bottom 10.0
                          :width stage-w :align 'center :justify 'center
                          :pointer-events 'none
                  (egaf-vstack :width (when banner-p (* stage-w 0.92))
                               :max-width (* stage-w 0.90)
                               :padding (if clean-p '(2 8) '(5 14))
                               :gap 2.0
                               :radius (if banner-p 5.0 8.0)
                               :align 'center
                               :bg (cond (clean-p "#00000044")
                                         (banner-p "#090d16eb")
                                         (t "#090d16d8"))
                               :border (unless clean-p '(1.0 "#ffffff22"))
                    (egaf-text p-txt
                               :size (max 11.0 (min 15.0 (* 13.0 ui-ratio)))
                               :weight 'bold
                               :color (if bcast-p "#fde047" "#ffffff")
                               :align 'center :ellipsis t)
                    (unless (string-empty-p s-txt)
                      (egaf-text s-txt
                                 :size (max 9.5 (min 12.0 (* 10.5 ui-ratio)))
                                 :color "#cbd5e1"
                                 :align 'center :ellipsis t))))))
            ;; Optional Rule-of-Thirds & 90% Title-Safe Broadcast Wireframe
            (when safe-grid-p
              (list
               (egaf-box :position 'absolute
                         :left (* stage-w 0.05) :top (* stage-h 0.05)
                         :width (* stage-w 0.90) :height (* stage-h 0.90)
                         :border '(1.0 "#ffffff26") :pointer-events 'none)
               (egaf-box :position 'absolute
                         :left (/ stage-w 3.0) :top 0.0
                         :width 1.0 :height stage-h :bg "#ffffff1c"
                         :pointer-events 'none)
               (egaf-box :position 'absolute
                         :left (* 2.0 (/ stage-w 3.0)) :top 0.0
                         :width 1.0 :height stage-h :bg "#ffffff1c"
                         :pointer-events 'none)
               (egaf-box :position 'absolute
                         :left 0.0 :top (/ stage-h 3.0)
                         :width stage-w :height 1.0 :bg "#ffffff1c"
                         :pointer-events 'none)
               (egaf-box :position 'absolute
                         :left 0.0 :top (* 2.0 (/ stage-h 3.0))
                         :width stage-w :height 1.0 :bg "#ffffff1c"
                         :pointer-events 'none))))))))
      ;; Bottom 40.0 dp SMPTE Transport & NLE Blade Strip
      (egaf-hstack :width 'fill :height bot-h :padding '(0 10) :gap 6.0
                   :align 'center :justify 'between :overflow 'hidden
                   :bg (egaf-style-get st :surface-chrome)
                   :border-top (list 1.0 (egaf-style-get st :border))
        ;; Left: In/Out Range + Frame-Accurate Transport + Timecode
        (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
          (when full-tools-p
            (list
             (egaf-ui-button
              "I" :id 'reel-btn-in :variant 'ghost :size 'xs
              :active (numberp in-pt)
              :tooltip "在当前播放头标记入点 In (I)"
              :on-click (lambda (_e) (reel-model-set-in-point app)))
             (egaf-ui-button
              "O" :id 'reel-btn-out :variant 'ghost :size 'xs
              :active (numberp out-pt)
              :tooltip "在当前播放头标记出点 Out (O)"
              :on-click (lambda (_e) (reel-model-set-out-point app)))
             (reel-ui--hairline st 14.0)))
          (egaf-ui-icon-button
           'skip-prev :id 'reel-btn-prev-frame :size 25.0 :variant 'ghost
           :tooltip (format "逐帧后退 %.3fs (,)" frame-step)
           :on-click (lambda (_e) (reel-step-frame app (- frame-step))))
          (egaf-ui-icon-button
           (if playing-p 'pause 'play)
           :id 'reel-btn-play :size 28.0 :variant 'secondary
           :tooltip "播放 / 暂停实时预览与监听 (SPC)"
           :on-click (lambda (_e) (reel-toggle-play app)))
          (egaf-ui-icon-button
           'skip-next :id 'reel-btn-next-frame :size 25.0 :variant 'ghost
           :tooltip (format "逐帧前进 %.3fs (.)" frame-step)
           :on-click (lambda (_e) (reel-step-frame app frame-step)))
          (when full-tools-p
            (egaf-ui-button
             (format "%.2gx" shuttle)
             :id 'reel-btn-shuttle :variant 'ghost :size 'xs
             :tooltip "切换预览穿梭监听倍速 (L)"
             :on-click (lambda (_e) (reel-cycle-shuttle-rate app))))
          (egaf-text
           (if smpte-p
               (format "%s / %s"
                       (reel-model-format-timecode ph src-fps)
                       (reel-model-format-timecode out-dur src-fps))
             (format "%s / %s"
                     (reel-model-format-time ph t)
                     (reel-model-format-time out-dur t)))
           :size 11.5 :font num-fnt :weight 'medium
           :color (egaf-style-get st :text) :ellipsis nil))
        ;; Right: Quick NLE Blade, Zoom, Annotation, Subtitle & Silence Tools
        (egaf-hstack :gap 5.0 :align 'center :flex-shrink 0.0
          (egaf-ui-button
           "分割" :id 'reel-btn-split :variant 'secondary :size 'xs
           :icon 'scissors
           :tooltip "在当前播放头精准切分片段 (s)"
           :on-click (lambda (_e) (reel-model-split-at-playhead app)))
          (egaf-ui-button
           "+ 运镜" :id 'reel-btn-add-zoom :variant 'secondary :size 'xs
           :icon 'crop
           :tooltip "在播放头插入平滑推进运镜 (z)"
           :on-click (lambda (_e) (reel-model-add-zoom-at-playhead app)))
          (when full-tools-p
            (list
             (egaf-ui-button
              "+ 标注" :id 'reel-btn-add-ann :variant 'ghost :size 'xs
              :icon 'sparkles
              :tooltip "在播放头插入聚光灯/框注/打码 (n)"
              :on-click (lambda (_e) (reel-model-add-annotation-at-playhead app)))
             (egaf-ui-button
              "+ 字幕" :id 'reel-btn-add-caption :variant 'ghost :size 'xs
              :icon 'captions
              :tooltip "在播放头添加双语字幕 (c)"
              :on-click (lambda (_e) (reel-model-add-caption-at-playhead app)))))
          (when med-tools-p
            (egaf-ui-button
             "去静音" :id 'reel-btn-autocut :variant 'ghost :size 'xs
             :icon 'flame
             :tooltip "一键波纹剔除全片静音停顿并对齐字幕运镜 (A)"
             :on-click (lambda (_e) (reel-model-auto-cut-silences app))))
          (egaf-ui-icon-button
           'trash :id 'reel-btn-delete :size 25.0 :variant 'ghost
           :tooltip "波纹删除当前选中的片段、运镜、标注或字幕 (x)"
           :on-click (lambda (_e) (reel-model-delete-selected app))))))))

;;;; 4. 4-Mode Context-Sensitive Property Inspector (`34.0 dp' Peer Header)

(egaf-defcomponent reel-ui--inspector (&key panel-width panel-height)
  "Right-hand context-aware studio, color, audio, cards & item inspector."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (kind (or (egaf-get app :selected-kind) 'stage))
         (sel-id (egaf-get app :selected-id))
         (itab (egaf-get app :inspector-tab 'look))
         (clips (egaf-get app :clips))
         (assets (egaf-get app :assets))
         (zooms (egaf-get app :zooms))
         (captions (egaf-get app :captions))
         (huds (egaf-get app :keys-hud))
         (annotations (egaf-get app :annotations))
         (markers (egaf-get app :markers))
         (out-dur (max 0.2 (float (or (egaf-get app :out-duration) 10.0))))
         (sel-item
          (pcase kind
            ('clip (reel-ui--find-by-id clips sel-id))
            ('zoom (reel-ui--find-by-id zooms sel-id))
            ('caption (reel-ui--find-by-id captions sel-id))
            ('hud (reel-ui--find-by-id huds sel-id))
            ('annotation (reel-ui--find-by-id annotations sel-id))
            ('marker (reel-ui--find-by-id markers sel-id))
            (_ nil)))
         (eff-kind (if sel-item kind 'stage)))
    (egaf-vstack :width panel-width :height panel-height :flex-shrink 0.0
                 :bg (egaf-style-get st :surface)
                 :border-left (when (numberp panel-width)
                                (list 1.0 (egaf-style-get st :border)))
      ;; 34.0 dp Peer Header
      (egaf-hstack :width 'fill :height reel-ui--peer-bar-height
                   :padding '(0 10) :gap 6.0
                   :align 'center :justify 'between
                   :bg (egaf-style-get st :surface-chrome)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (if (eq eff-kind 'stage)
            (egaf-ui-segmented
             '((look "舞台") (color "调色") (audio "混音") (cards "片头尾"))
             :bind :inspector-tab :id 'reel-insp-tabs
             :height 24.0 :item-width 52.0)
          (list
           (egaf-text
            (pcase eff-kind
              ('clip "片段剪辑与转场")
              ('zoom "镜头推进 (Auto-Zoom)")
              ('annotation "聚光灯与打码遮罩")
              ('caption "双语字幕样式")
              ('hud "按键气泡 (HUD)")
              ('marker "章节时间锚点")
              (_ "舞台属性"))
            :size 12.0 :weight 'bold :color (egaf-style-get st :text))
           (egaf-ui-button
            "舞台设置" :id 'reel-insp-back-stage :variant 'ghost :size 'xs
            :on-click (lambda (_e)
                        (egaf-batch
                          (egaf-set app :selected-kind 'stage)
                          (egaf-set app :selected-id nil)))))))
      ;; Scrollable Context Controls
      (egaf-scroll :scroll-id 'reel-inspector-scroll
                   :width 'fill :flex 1.0 :padding 12.0
        (egaf-vstack :width 'fill :gap 13.0
          (pcase eff-kind
            ('clip
             (let* ((cid (plist-get sel-item :id))
                    (c-asset (reel-model-clip-asset
                              assets sel-item (egaf-get app :source-file)))
                    (src-dur (max 0.5 (float (or (and c-asset (plist-get c-asset :duration))
                                                 (egaf-get app :src-duration) 10.0))))
                    (ss (float (or (plist-get sel-item :src-start) 0.0)))
                    (se (float (or (plist-get sel-item :src-end) src-dur)))
                    (spd (float (or (plist-get sel-item :speed) 1.0)))
                    (vol (float (or (plist-get sel-item :volume) 1.0)))
                    (tr (or (plist-get sel-item :transition) 'none))
                    (frz (float (or (plist-get sel-item :freeze-tail) 0.0)))
                    (fin (float (or (plist-get sel-item :fade-in) 0.0)))
                    (muted (plist-get sel-item :muted)))
               (list
                (egaf-ui-input
                 :id 'reel-insp-clip-label
                 :label "片段名称"
                 :value (or (plist-get sel-item :label) "")
                 :on-change (lambda (v)
                              (reel-model-update-item app :clips cid (list :label v))))
                (egaf-ui-range-slider
                 :id 'reel-insp-clip-trim
                 :label "源素材入点 / 出点 (s)"
                 :min 0.0 :max src-dur :min-span 0.2 :step 0.1
                 :start ss :end se
                 :on-change
                 (lambda (pair)
                   (reel-model-update-item
                    app :clips cid
                    (list :src-start (car pair) :src-end (cdr pair)) t)))
                (egaf-vstack :width 'fill :gap 5.0
                  (egaf-text "前接转场效果 (xfade)" :size 11.5 :weight 'medium
                             :color (egaf-style-get st :text-secondary))
                  (egaf-hstack :width 'fill :gap 4.0 :wrap t
                    (cl-loop
                     for entry in reel-model-transitions
                     for tid = (car entry)
                     for tlbl = (nth 1 entry)
                     collect
                     (let ((target-tr tid))
                       (egaf-ui-button
                        tlbl
                        :id (intern (format "reel-tr-%s" tid))
                        :variant (if (eq tr tid) 'primary 'secondary)
                        :size 'xs
                        :on-click
                        (lambda (_e)
                          (reel-model-push-undo app)
                          (reel-model-update-item
                           app :clips cid (list :transition target-tr) t)))))))
                (egaf-vstack :width 'fill :gap 5.0
                  (egaf-text "播放倍速" :size 11.5 :weight 'medium
                             :color (egaf-style-get st :text-secondary))
                  (egaf-hstack :width 'fill :gap 4.0 :wrap t
                    (cl-loop
                     for s in reel-model-speeds
                     collect
                     (let ((target-spd s))
                       (egaf-ui-button
                        (format "%.2gx" s)
                        :id (intern (format "reel-spd-%s" s))
                        :variant (if (< (abs (- spd s)) 0.02) 'primary 'secondary)
                        :size 'xs
                        :on-click
                        (lambda (_e)
                          (reel-model-push-undo app)
                          (reel-model-update-item
                           app :clips cid (list :speed target-spd) t)))))))
                (egaf-ui-slider
                 :id 'reel-insp-clip-vol
                 :label "片段音量增益"
                 :min 0.0 :max 2.0 :step 0.05 :value vol
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :clips cid (list :volume v))))
                (egaf-ui-slider
                 :id 'reel-insp-clip-freeze
                 :label "尾部定格延续 (Freeze Hold)"
                 :min 0.0 :max 4.0 :step 0.1 :value frz
                 :format-fn (lambda (v) (format "%.1fs" v))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item
                    app :clips cid (list :freeze-tail v) t)))
                (egaf-ui-slider
                 :id 'reel-insp-clip-fade
                 :label "首尾平滑淡入淡出"
                 :min 0.0 :max 1.5 :step 0.05 :value fin
                 :format-fn (lambda (v) (format "%.2fs" v))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item
                    app :clips cid (list :fade-in v :fade-out v))))
                (egaf-grid :width 'fill :gap 5.0 :cols '((:fr 1) (:fr 1) (:fr 1))
                  (egaf-ui-button
                   "前移" :id 'reel-clip-move-prev :variant 'secondary :size 'xs
                   :width 'fill
                   :on-click (lambda (_e) (reel-model-move-selected-clip app -1)))
                  (egaf-ui-button
                   "后移" :id 'reel-clip-move-next :variant 'secondary :size 'xs
                   :width 'fill
                   :on-click (lambda (_e) (reel-model-move-selected-clip app 1)))
                  (egaf-ui-button
                   "复制" :id 'reel-clip-dup :variant 'secondary :size 'xs
                   :width 'fill
                   :on-click (lambda (_e) (reel-model-duplicate-selected app))))
                (egaf-hstack :width 'fill :justify 'between :align 'center
                  (egaf-text "跳过该片段（不导出）" :size 12.0
                             :color (egaf-style-get st :text-secondary))
                  (egaf-ui-toggle
                   muted
                   :id 'reel-insp-clip-mute
                   :on-change
                   (lambda (v)
                     (reel-model-push-undo app)
                     (reel-model-update-item
                      app :clips cid (list :muted v) t)))))))
            ('zoom
             (let* ((zid (plist-get sel-item :id))
                    (zs (float (or (plist-get sel-item :start) 0.0)))
                    (ze (float (or (plist-get sel-item :end) 2.0)))
                    (zsc (float (or (plist-get sel-item :scale) 1.85)))
                    (zfx (float (or (plist-get sel-item :fx) 0.5)))
                    (zfy (float (or (plist-get sel-item :fy) 0.5))))
               (list
                (egaf-text "提示：直接点击舞台画面可重定放大焦点，拖拽时间轴两端可调时长。"
                           :size 11.0 :color (egaf-style-get st :text-muted) :wrap t)
                (egaf-ui-range-slider
                 :id 'reel-insp-zoom-span
                 :label "运镜起止区间 (s)"
                 :min 0.0 :max out-dur :min-span 0.4 :step 0.1
                 :start zs :end ze
                 :on-change
                 (lambda (pair)
                   (reel-model-update-item
                    app :zooms zid (list :start (car pair) :end (cdr pair)))))
                (egaf-ui-slider
                 :id 'reel-insp-zoom-scale
                 :label "镜头推进倍率"
                 :min 1.15 :max 3.0 :step 0.05 :value zsc
                 :format-fn (lambda (v) (format "%.2fx" v))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item
                    app :zooms zid
                    (list :scale v :label (format "%.2gx" v)))))
                (egaf-ui-slider
                 :id 'reel-insp-zoom-fx
                 :label "水平焦点 X"
                 :min 0.08 :max 0.92 :step 0.01 :value zfx
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :zooms zid (list :fx v))))
                (egaf-ui-slider
                 :id 'reel-insp-zoom-fy
                 :label "垂直焦点 Y"
                 :min 0.08 :max 0.92 :step 0.01 :value zfy
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :zooms zid (list :fy v)))))))
            ('annotation
             (let* ((aid (plist-get sel-item :id))
                    (akind (or (plist-get sel-item :kind) 'spotlight))
                    (as (float (or (plist-get sel-item :start) 0.0)))
                    (ae (float (or (plist-get sel-item :end) 2.0)))
                    (ax (float (or (plist-get sel-item :x) 0.25)))
                    (ay (float (or (plist-get sel-item :y) 0.25)))
                    (aw (float (or (plist-get sel-item :w) 0.40)))
                    (ah (float (or (plist-get sel-item :h) 0.30))))
               (list
                (egaf-text "提示：选中当前标注后，直接点击左侧舞台画面即可将选框中心移至点击处。"
                           :size 11.0 :color (egaf-style-get st :text-muted) :wrap t)
                (egaf-hstack :width 'fill :gap 4.0 :wrap t
                  (cl-loop
                   for entry in reel-model-annotation-kinds
                   for kid = (car entry)
                   for klbl = (nth 1 entry)
                   for kcol = (nth 2 entry)
                   collect
                   (let ((target-k kid)
                         (target-c kcol))
                     (egaf-ui-button
                      klbl
                      :id (intern (format "reel-ann-kind-%s" kid))
                      :variant (if (eq akind kid) 'primary 'secondary)
                      :size 'xs
                      :on-click
                      (lambda (_e)
                        (reel-model-push-undo app)
                        (reel-model-update-item
                         app :annotations aid
                         (list :kind target-k :color target-c)))))))
                (unless (eq akind 'redact)
                  (egaf-ui-input
                   :id 'reel-insp-ann-label
                   :label "标注指引说明文字"
                   :value (or (plist-get sel-item :label) "")
                   :on-change
                   (lambda (v)
                     (reel-model-update-item app :annotations aid (list :label v)))))
                (egaf-ui-range-slider
                 :id 'reel-insp-ann-span
                 :label "生效时间段 (s)"
                 :min 0.0 :max out-dur :min-span 0.3 :step 0.1
                 :start as :end ae
                 :on-change
                 (lambda (pair)
                   (reel-model-update-item
                    app :annotations aid
                    (list :start (car pair) :end (cdr pair)))))
                (egaf-ui-slider
                 :id 'reel-insp-ann-x :label "选框左边距 X"
                 :min 0.0 :max 0.90 :step 0.01 :value ax
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change (lambda (v) (reel-model-update-item app :annotations aid (list :x v))))
                (egaf-ui-slider
                 :id 'reel-insp-ann-y :label "选框顶边距 Y"
                 :min 0.0 :max 0.90 :step 0.01 :value ay
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change (lambda (v) (reel-model-update-item app :annotations aid (list :y v))))
                (egaf-ui-slider
                 :id 'reel-insp-ann-w :label "选框宽度 W"
                 :min 0.06 :max 0.95 :step 0.01 :value aw
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change (lambda (v) (reel-model-update-item app :annotations aid (list :w v))))
                (egaf-ui-slider
                 :id 'reel-insp-ann-h :label "选框高度 H"
                 :min 0.05 :max 0.95 :step 0.01 :value ah
                 :format-fn (lambda (v) (format "%d%%" (round (* v 100.0))))
                 :on-change (lambda (v) (reel-model-update-item app :annotations aid (list :h v)))))))
            ('caption
             (let* ((cid (plist-get sel-item :id))
                    (cs (float (or (plist-get sel-item :start) 0.0)))
                    (ce (float (or (plist-get sel-item :end) 2.5))))
               (list
                (egaf-ui-input
                 :id 'reel-insp-cap-primary
                 :label "主字幕（中文 / 主讲台词）"
                 :value (or (plist-get sel-item :primary) "")
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :captions cid (list :primary v))))
                (egaf-ui-input
                 :id 'reel-insp-cap-secondary
                 :label "副字幕（English / 译文）"
                 :value (or (plist-get sel-item :secondary) "")
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :captions cid (list :secondary v))))
                (egaf-ui-range-slider
                 :id 'reel-insp-cap-span
                 :label "字幕显示时段 (s)"
                 :min 0.0 :max out-dur :min-span 0.3 :step 0.1
                 :start cs :end ce
                 :on-change
                 (lambda (pair)
                   (reel-model-update-item
                    app :captions cid
                    (list :start (car pair) :end (cdr pair)))))
                (egaf-divider)
                (egaf-vstack :width 'fill :gap 5.0
                  (egaf-text "全局字幕外观样式" :size 11.5 :weight 'medium
                             :color (egaf-style-get st :text-secondary))
                  (egaf-ui-segmented
                   '((glass "毛玻璃") (clean "纯描边") (banner "底栏") (broadcast "明黄"))
                   :bind :caption-style :id 'reel-seg-cap-style :item-width 50.0))
                (egaf-hstack :width 'fill :justify 'between :align 'center
                  (egaf-text "同时展示英文双语副轨" :size 12.0
                             :color (egaf-style-get st :text-secondary))
                  (egaf-ui-toggle :id 'reel-toggle-bilingual :bind :bilingual)))))
            ('hud
             (let* ((hid (plist-get sel-item :id))
                    (hs (float (or (plist-get sel-item :start) 0.0)))
                    (he (float (or (plist-get sel-item :end) 2.0))))
               (list
                (egaf-ui-input
                 :id 'reel-insp-hud-keys
                 :label "快捷键气泡文本"
                 :value (or (plist-get sel-item :keys) "")
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :keys-hud hid (list :keys v))))
                (egaf-ui-range-slider
                 :id 'reel-insp-hud-span
                 :label "气泡展示时段 (s)"
                 :min 0.0 :max out-dur :min-span 0.3 :step 0.1
                 :start hs :end he
                 :on-change
                 (lambda (pair)
                   (reel-model-update-item
                    app :keys-hud hid
                    (list :start (car pair) :end (cdr pair))))))))
            ('marker
             (let* ((mid (plist-get sel-item :id))
                    (msec (float (or (plist-get sel-item :sec) 0.0))))
               (list
                (egaf-ui-input
                 :id 'reel-insp-mk-label
                 :label "章节标题（嵌入 MP4 章节与右上角胶囊）"
                 :value (or (plist-get sel-item :label) "")
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :markers mid (list :label v))))
                (egaf-ui-slider
                 :id 'reel-insp-mk-sec
                 :label "章节起点时间 (s)"
                 :min 0.0 :max (max 0.2 (- out-dur 0.1)) :step 0.1 :value msec
                 :format-fn (lambda (v) (reel-model-format-time v t))
                 :on-change
                 (lambda (v)
                   (reel-model-update-item app :markers mid (list :sec v)))))))
            (_
             ;; Stage Inspector Sub-Tabs (`look` / `color` / `audio` / `cards`)
             (pcase itab
               ('color
                (let ((cpreset (egaf-get app :color-preset 'neutral))
                      (lut-file (or (egaf-get app :lut-file) ""))
                      (lut-title (or (egaf-get app :lut-title) ""))
                      (builtin-luts (egaf-get app :builtin-luts))
                      (rgb-scopes (egaf-get app :scopes-rgb)))
                  (list
                   (reel-ui--rgb-scope st rgb-scopes)
                   (egaf-vstack :width 'fill :gap 5.0
                     (egaf-hstack :width 'fill :justify 'between :align 'center
                       (egaf-text "3D LUT 调色矩阵 (.cube)" :size 11.5 :weight 'medium
                                  :color (egaf-style-get st :text-secondary))
                       (egaf-ui-button
                        "测光" :id 'reel-btn-refresh-scopes :variant 'ghost :size 'xs
                        :on-click (lambda (_e) (reel-model-refresh-scopes app))))
                     (egaf-hstack :width 'fill :gap 4.0 :wrap t
                       (cl-loop
                        for l in builtin-luts
                        for lf = (plist-get l :file)
                        for ltitle = (or (plist-get l :title) "LUT")
                        for lid = (or (plist-get l :id) "lut")
                        for act-p = (and (not (string-empty-p lut-file))
                                         (equal lut-file lf))
                        collect
                        (let ((tf lf) (tt ltitle))
                          (egaf-ui-button
                           ltitle
                           :id (intern (format "reel-lut-%s" lid))
                           :variant (if act-p 'primary 'secondary)
                           :size 'xs
                           :on-click
                           (lambda (_e)
                             (reel-model-apply-lut app (if act-p "" tf) tt)))))
                       (egaf-ui-button
                        "加载 .cube..." :id 'reel-btn-pick-lut
                        :variant 'secondary :size 'xs :icon 'folder
                        :on-click (lambda (_e) (reel-prompt-import-lut app)))
                       (unless (string-empty-p lut-file)
                         (egaf-ui-button
                          (format "卸载 %s" lut-title) :id 'reel-btn-clear-lut
                          :variant 'ghost :size 'xs
                          :on-click (lambda (_e) (reel-model-apply-lut app ""))))))
                   (egaf-vstack :width 'fill :gap 5.0
                     (egaf-text "影调风格预设" :size 11.5 :weight 'medium
                                :color (egaf-style-get st :text-secondary))
                     (egaf-hstack :width 'fill :gap 5.0 :wrap t
                       (cl-loop
                        for entry in reel-model-color-presets
                        for pid = (car entry)
                        for plbl = (nth 1 entry)
                        collect
                        (let ((target-p pid))
                          (egaf-ui-button
                           plbl
                           :id (intern (format "reel-insp-lut-%s" pid))
                           :variant (if (eq cpreset pid) 'primary 'secondary)
                           :size 'xs
                           :on-click
                           (lambda (_e)
                             (reel-model-push-undo app)
                             (egaf-set app :color-preset target-p)))))))
                   (egaf-ui-slider
                    :id 'reel-slider-bright :bind :brightness
                    :min -0.20 :max 0.20 :step 0.01
                    :label "曝光亮度 (Brightness)"
                    :format-fn (lambda (v) (format "%+.2f" v)))
                   (egaf-ui-slider
                    :id 'reel-slider-contrast :bind :contrast
                    :min 0.75 :max 1.35 :step 0.02
                    :label "明暗反差 (Contrast)"
                    :format-fn (lambda (v) (format "%.2fx" v)))
                   (egaf-ui-slider
                    :id 'reel-slider-sat :bind :saturation
                    :min 0.0 :max 1.60 :step 0.05
                    :label "色彩饱和度 (Saturation)"
                    :format-fn (lambda (v) (format "%d%%" (round (* v 100.0)))))
                   (egaf-ui-slider
                    :id 'reel-slider-sharp :bind :sharpness
                    :min 0.0 :max 1.40 :step 0.05
                    :label "UI 字形锐化 (Unsharp)"
                    :format-fn (lambda (v) (format "%.2f" v)))
                   (egaf-ui-button
                    "恢复原片色彩参数" :id 'reel-btn-reset-color
                    :variant 'ghost :size 'xs :width 'fill
                    :on-click
                    (lambda (_e)
                      (reel-model-push-undo app)
                      (egaf-batch
                        (egaf-set app :lut-file "")
                        (egaf-set app :lut-title "")
                        (egaf-set app :color-preset 'neutral)
                        (egaf-set app :brightness 0.0)
                        (egaf-set app :contrast 1.0)
                        (egaf-set app :saturation 1.0)
                        (egaf-set app :sharpness 0.0)))))))
               ('audio
                (let ((bgm-file (or (egaf-get app :bgm-file) ""))
                      (bgm-title (or (egaf-get app :bgm-title) "未挂载配乐"))
                      (lufs-scopes (egaf-get app :scopes-loudness)))
                  (list
                   (reel-ui--lufs-meter st lufs-scopes)
                   (egaf-vstack :width 'fill :gap 6.0
                     (egaf-text "背景配乐轨 (M1 BGM)" :size 11.5 :weight 'medium
                                :color (egaf-style-get st :text-secondary))
                     (egaf-text (if (string-empty-p bgm-file)
                                    "当前未挂载背景音乐"
                                  (format "已选: %s" bgm-title))
                                :size 11.0 :color (egaf-style-get st :text-muted)
                                :ellipsis t)
                     (egaf-hstack :width 'fill :gap 5.0 :wrap t
                       (egaf-ui-button
                        "选择配乐..." :id 'reel-insp-pick-bgm
                        :variant 'secondary :size 'xs :icon 'music
                        :on-click (lambda (_e) (reel-prompt-import-bgm app)))
                       (egaf-ui-button
                        "内置纯乐" :id 'reel-insp-demo-bgm
                        :variant 'secondary :size 'xs
                        :on-click (lambda (_e) (reel-model-use-builtin-bgm app)))
                       (unless (string-empty-p bgm-file)
                         (egaf-ui-button
                          "清除" :id 'reel-insp-clear-bgm
                          :variant 'ghost :size 'xs
                          :on-click (lambda (_e)
                                      (egaf-batch
                                        (egaf-set app :bgm-file "")
                                        (egaf-set app :bgm-title "")))))))
                   (egaf-ui-slider
                    :id 'reel-slider-bgm-vol :bind :bgm-volume
                    :min 0.02 :max 0.80 :step 0.02
                    :label "配乐基准音量"
                    :format-fn (lambda (v) (format "%d%%" (round (* v 100.0)))))
                   (egaf-divider)
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text "人声侧链自动闪避" :size 12.0
                                :color (egaf-style-get st :text-secondary))
                     (egaf-ui-toggle :id 'reel-toggle-ducking :bind :bgm-ducking))
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text "人声清晰度增强 (75Hz 高通)" :size 12.0
                                :color (egaf-style-get st :text-secondary))
                     (egaf-ui-toggle :id 'reel-toggle-vboost :bind :voice-boost))
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text "EBU R128 响度归一 (-16 LUFS)" :size 12.0
                                :color (egaf-style-get st :text-secondary))
                     (egaf-ui-toggle :id 'reel-toggle-loudnorm :bind :loudnorm)))))
               ('cards
                (list
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "合成 Keynote 片头卡" :size 12.0 :weight 'medium
                              :color (egaf-style-get st :text))
                   (egaf-ui-toggle :id 'reel-toggle-intro :bind :intro-enabled))
                 (egaf-ui-input
                  :id 'reel-input-intro-title :bind :intro-title
                  :label "片头主标题")
                 (egaf-ui-input
                  :id 'reel-input-intro-sub :bind :intro-subtitle
                  :label "片头副标题")
                 (egaf-ui-slider
                  :id 'reel-slider-intro-dur :bind :intro-duration
                  :min 1.5 :max 6.0 :step 0.2 :label "片头停留时长"
                  :format-fn (lambda (v) (format "%.1fs" v)))
                 (egaf-divider)
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "合成片尾行动召唤卡" :size 12.0 :weight 'medium
                              :color (egaf-style-get st :text))
                   (egaf-ui-toggle :id 'reel-toggle-outro :bind :outro-enabled))
                 (egaf-ui-input
                  :id 'reel-input-outro-head :bind :outro-headline
                  :label "片尾主标语")
                 (egaf-ui-input
                  :id 'reel-input-outro-cmd :bind :outro-cmd
                  :label "终端/安装指令行")
                 (egaf-divider)
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "右上角章节胶囊角标" :size 12.0
                              :color (egaf-style-get st :text-secondary))
                   (egaf-ui-toggle :id 'reel-toggle-chpill
                                   :bind :chapter-pill-enabled))))
               (_
                ;; Default `look': Stage Backdrop, Padding, Radius, Shadow & Smart Actions
                (list
                 (egaf-vstack :width 'fill :gap 6.0
                   (egaf-text "工作室光影背景" :size 11.5 :weight 'medium
                              :color (egaf-style-get st :text-secondary))
                   (egaf-ui-swatch-picker
                    :id 'reel-swatch-wallpaper
                    :bind :wallpaper
                    :swatch-size 25.0 :gap 6.5 :show-label t
                    :items (reel-ui--wallpaper-swatches)))
                 (egaf-ui-slider
                  :id 'reel-slider-padding
                  :bind :padding :min 0.0 :max 96.0 :step 2
                  :label "舞台留白边距 (dp)"
                  :format-fn (lambda (v) (format "%d dp" (round v))))
                 (egaf-ui-slider
                  :id 'reel-slider-radius
                  :bind :radius :min 0.0 :max 26.0 :step 1
                  :label "视频窗圆角"
                  :format-fn (lambda (v) (format "%d px" (round v))))
                 (egaf-vstack :width 'fill :gap 5.0
                   (egaf-text "立体环境阴影" :size 11.5 :weight 'medium
                              :color (egaf-style-get st :text-secondary))
                   (egaf-ui-segmented
                    '((none "无") (subtle "柔和") (floating "悬浮") (cinema "影院"))
                    :bind :shadow :id 'reel-seg-shadow :item-width 50.0))
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "macOS 窗口红黄绿标题栏" :size 12.0
                              :color (egaf-style-get st :text-secondary))
                   (egaf-ui-toggle :id 'reel-toggle-winbar :bind :window-bar))
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "竖屏/方屏智能重构图" :size 12.0
                              :color (egaf-style-get st :text-secondary))
                   (egaf-ui-toggle :id 'reel-toggle-reframe :bind :smart-reframe))
                 (egaf-divider)
                 (egaf-vstack :width 'fill :gap 6.0
                   (egaf-text "一键智能精剪与遥测" :size 11.5 :weight 'medium
                              :color (egaf-style-get st :text-secondary))
                   (egaf-hstack :width 'fill :gap 6.0 :wrap t
                     (egaf-ui-button
                      "光标遥测运镜" :id 'reel-btn-telemetry-zoom
                      :variant 'secondary :size 'xs :icon 'sparkles
                      :on-click (lambda (_e) (reel-synthesize-telemetry app)))
                     (egaf-ui-button
                      "节拍铺设运镜" :id 'reel-btn-autozoom
                      :variant 'secondary :size 'xs :icon 'video
                      :on-click (lambda (_e) (reel-model-auto-generate-zooms app)))
                     (egaf-ui-button
                      "智能剪除静音" :id 'reel-btn-insp-autocut
                      :variant 'secondary :size 'xs :icon 'scissors
                      :on-click (lambda (_e) (reel-model-auto-cut-silences app)))))))))))))))

;;;; 5. 6-Track Direct-Manipulation NLE Timeline Dock (`stage` bottom pane)

(egaf-defcomponent reel-ui--timeline-dock (&key vw)
  "6-track NLE timeline dock isolated from sibling subtrees."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (clips (egaf-get app :clips))
         (assets (egaf-get app :assets))
         (out-dur (max 0.5 (float (or (egaf-get app :out-duration) 10.0))))
         (src-dur (max 0.5 (float (or (egaf-get app :src-duration) 10.0))))
         (waveform (or (egaf-get app :out-waveform) (egaf-get app :waveform)))
         (silences (or (egaf-get app :out-silences) (egaf-get app :silences)))
         (bgm-file (or (egaf-get app :bgm-file) ""))
         (bgm-title (or (egaf-get app :bgm-title) "BGM"))
         (duck-p (egaf-get app :bgm-ducking t))
         (zooms (egaf-get app :zooms))
         (annotations (egaf-get app :annotations))
         (captions (egaf-get app :captions))
         (huds (egaf-get app :keys-hud))
         (markers (egaf-get app :markers))
         (in-pt (egaf-get app :in-point))
         (out-pt (egaf-get app :out-point))
         (ripple-p (egaf-get app :ripple-lock t))
         (tl-zoom (float (or (egaf-get app :timeline-zoom) 1.0)))
         (sel-id (egaf-get app :selected-id))
         (narrow-p (< (float vw) 680.0))
         (accent (egaf-style-get st :accent))
         (active-clips (cl-remove-if (lambda (c) (plist-get c :muted)) clips))
         (n-active (length active-clips))
         (clip-items
          (cl-loop
           for c in active-clips
           for cidx from 0
           collect
           (let* ((ss (float (or (plist-get c :src-start) 0.0)))
                  (se (float (or (plist-get c :src-end) ss)))
                  (spd (float (or (plist-get c :speed) 1.0)))
                  (frz (float (or (plist-get c :freeze-tail) 0.0)))
                  (tr (or (plist-get c :transition) 'none))
                  (td-in (float (or (plist-get c :eff-transition-dur) 0.0)))
                  (next-c (and (< (1+ cidx) n-active) (nth (1+ cidx) active-clips)))
                  (td-out (float (or (and next-c (plist-get next-c :eff-transition-dur)) 0.0)))
                  (vis-s (+ (float (or (plist-get c :start) 0.0)) (* 0.5 td-in)))
                  (vis-e (- (float (or (plist-get c :end) 1.0)) (* 0.5 td-out)))
                  (tr-lbl (and (> cidx 0)
                               (not (eq tr 'none))
                               (nth 1 (assq tr reel-model-transitions))))
                  (c-asset (reel-model-clip-asset
                            assets c (egaf-get app :source-file)))
                  (c-frames (or (and c-asset (plist-get c-asset :frames))
                                (egaf-get app :frames)))
                  (c-adur (float (or (and c-asset (plist-get c-asset :duration))
                                     src-dur)))
                  (thumb (reel-model-frame-at c-frames c-adur ss)))
             (list :id (plist-get c :id)
                   :kind 'clip
                   :start vis-s
                   :end (max (+ vis-s 0.12) vis-e)
                   :label (if tr-lbl
                              (format "⇄ %s · %s" tr-lbl (or (plist-get c :label) "Clip"))
                            (or (plist-get c :label) "Clip"))
                   :sublabel (format "%.1fs..%.1fs%s"
                                     ss se
                                     (if (> frz 0.05) (format " (+%.1fs定格)" frz) ""))
                   :badge (when (/= spd 1.0) (format "%.2gx" spd))
                   :thumb thumb
                   :color accent))))
         (bgm-items
          (unless (string-empty-p bgm-file)
            (list (list :id 'bgm-bed
                        :kind 'bgm
                        :locked t
                        :start 0.0
                        :end out-dur
                        :label (format "%s%s" bgm-title (if duck-p " · 人声侧链闪避" ""))
                        :color "#4f46e5"))))
         (zoom-items
          (mapcar (lambda (z)
                    (list :id (plist-get z :id)
                          :kind 'zoom
                          :start (plist-get z :start)
                          :end (plist-get z :end)
                          :label (format "Zoom %s"
                                         (or (plist-get z :label)
                                             (format "%.2gx" (or (plist-get z :scale) 1.8))))
                          :color "#6366f1"))
                  zooms))
         (ann-items
          (mapcar (lambda (a)
                    (let* ((ak (or (plist-get a :kind) 'spotlight))
                           (kinfo (assq ak reel-model-annotation-kinds)))
                      (list :id (plist-get a :id)
                            :kind 'annotation
                            :start (plist-get a :start)
                            :end (plist-get a :end)
                            :label (if (string-empty-p (or (plist-get a :label) ""))
                                       (or (nth 1 kinfo) "标注")
                                     (plist-get a :label))
                            :color (or (plist-get a :color) (nth 2 kinfo) "#60a5fa"))))
                  annotations))
         (caption-items
          (mapcar (lambda (c)
                    (list :id (plist-get c :id)
                          :kind 'caption
                          :start (plist-get c :start)
                          :end (plist-get c :end)
                          :label (or (plist-get c :primary) "")
                          :color "#3b82f6"))
                  captions))
         (hud-items
          (mapcar (lambda (h)
                    (list :id (plist-get h :id)
                          :kind 'hud
                          :start (plist-get h :start)
                          :end (plist-get h :end)
                          :label (or (plist-get h :keys) "")
                          :color "#8b5cf6"))
                  huds)))
    (egaf-vstack :width 'fill :flex-shrink 0.0
                 :bg (egaf-style-get st :surface)
                 :dom-ignore t
      ;; Compact Timeline Scope, Ripple Lock & Zoom Bar
      (egaf-ui-scope-bar
       :id 'reel-tl-bar
       :left
       (egaf-hstack :gap 7.0 :align 'center :overflow 'hidden
         (egaf-text "多轨时间轴" :size 11.5 :weight 'bold
                    :color (egaf-style-get st :text))
         (unless narrow-p
           (list
            (reel-ui--hairline st 11.0)
            (egaf-text
             (format "%d 素材 · %d 段 → %.1fs"
                     (max 1 (length assets)) (length clip-items) out-dur)
             :size 11.0 :font (or (egaf-style-get st :font-num) "tabular")
             :color (egaf-style-get st :text-muted) :ellipsis t)))
         (egaf-ui-button
          "波纹联动" :id 'reel-tl-ripple :variant 'ghost :size 'xs
          :active ripple-p
          :tooltip "波纹锁定：裁剪/变速/去静音时自动平移对齐所有运镜、标注与字幕"
          :on-click (lambda (_e) (egaf-update app :ripple-lock #'not)))
         (when (or (numberp in-pt) (numberp out-pt))
           (egaf-ui-button
            "清除区间" :id 'reel-tl-clear-io :variant 'ghost :size 'xs
            :on-click (lambda (_e) (reel-model-clear-in-out app)))))
       :right
       (egaf-hstack :gap 4.0 :align 'center
         (unless narrow-p
           (list
            (egaf-ui-button
             "+ 章节" :id 'reel-tl-add-ch :variant 'ghost :size 'xs
             :on-click (lambda (_e) (reel-model-add-marker-at-playhead app)))
            (reel-ui--hairline st 12.0)))
         (egaf-ui-button
          "-" :id 'reel-tl-zoom-out :variant 'ghost :size 'xs
          :tooltip "缩小时间轴视野 (-)"
          :on-click (lambda (_e)
                      (egaf-update app :timeline-zoom
                                   (lambda (z) (max 1.0 (/ (float (or z 1.0)) 1.4))))))
         (egaf-text (format "%.1fx" tl-zoom)
                    :size 11.0 :font (or (egaf-style-get st :font-num) "tabular")
                    :color (egaf-style-get st :text-secondary) :ellipsis nil)
         (egaf-ui-button
          "+" :id 'reel-tl-zoom-in :variant 'ghost :size 'xs
          :tooltip "放大时间轴进行精细边缘拖拽裁切 (=)"
          :on-click (lambda (_e)
                      (egaf-update app :timeline-zoom
                                   (lambda (z) (min 10.0 (* (float (or z 1.0)) 1.4))))))
         (egaf-ui-button
          "全局" :id 'reel-tl-zoom-fit :variant 'ghost :size 'xs
          :tooltip "缩放时间轴以铺满全片"
          :on-click (lambda (_e) (egaf-set app :timeline-zoom 1.0)))))
      ;; Direct-Manipulation 6-Track `egaf-ui-timeline'
      (egaf-ui-timeline
       :id 'reel-timeline
       :bind :playhead
       :duration out-dur
       :zoom tl-zoom
       :in-point in-pt
       :out-point out-pt
       :markers markers
       :snap-points (reel-model-snap-points app sel-id)
       :selected-id sel-id
       :header-width (if narrow-p 66.0 98.0)
       :ruler-height 20.0
       :track-gap 2.5
       :dom-ignore t
       :on-seek
       (lambda (_t)
         (egaf-set app :card-preview nil)
         (reel-model-schedule-exact-frame app))
       :on-marker-click
       (lambda (mk)
         (egaf-batch
           (egaf-set app :card-preview nil)
           (egaf-set app :selected-kind 'marker)
           (egaf-set app :selected-id (plist-get mk :id))
           (egaf-set app :inspector-open t)))
       :on-select
       (lambda (entry _track-id)
         (let ((ikind (or (plist-get entry :kind) 'clip))
               (iid (plist-get entry :id))
               (istart (plist-get entry :start)))
           (if (eq ikind 'bgm)
               (egaf-batch
                 (egaf-set app :selected-kind 'stage)
                 (egaf-set app :selected-id nil)
                 (egaf-set app :inspector-tab 'audio)
                 (egaf-set app :inspector-open t))
             (egaf-batch
               (egaf-set app :card-preview nil)
               (egaf-set app :selected-kind ikind)
               (egaf-set app :selected-id iid)
               (when (numberp istart)
                 (egaf-set app :playhead (+ (float istart) 0.05))))
             (reel-model-schedule-exact-frame app))))
       :on-item-drag
       (lambda (entry track-id mode ns ne phase)
         (reel-model-on-timeline-item-drag app entry track-id mode ns ne phase))
       :on-item-context-menu
       (lambda (ev entry _track-id)
         (let ((ikind (or (plist-get entry :kind) 'clip))
               (iid (plist-get entry :id)))
           (unless (eq ikind 'bgm)
             (egaf-batch
               (egaf-set app :selected-kind ikind)
               (egaf-set app :selected-id iid))
             (egaf-ui-popup-menu
              app ev
              (list
               (list "定位至起点"
                     (lambda ()
                       (egaf-set app :playhead
                                 (float (or (plist-get entry :start) 0.0))))
                     :icon 'play)
               (list "复制该条目 (d)"
                     (lambda () (reel-model-duplicate-selected app))
                     :icon 'copy)
               (list "在右侧检视器编辑"
                     (lambda () (egaf-set app :inspector-open t))
                     :icon 'sliders)
               'separator
               (list "删除该项 (x)"
                     (lambda () (reel-model-delete-selected app))
                     :icon 'trash :danger t))))))
       :tracks
       (delq nil
             (list
              (list :id 'v1 :title (if narrow-p "V1 画面" "V1 视频与转场")
                    :icon 'video :kind 'clips :height 30.0 :color accent
                    :items clip-items)
              (list :id 'a1 :title (if narrow-p "A1 原声" "A1 原声包络")
                    :icon 'mic :kind 'waveform :height 24.0 :color accent
                    :bins waveform :silences silences)
              (when bgm-items
                (list :id 'm1 :title (if narrow-p "M1 配乐" "M1 背景配乐")
                      :icon 'music :kind 'markers :height 18.0 :color "#4f46e5"
                      :items bgm-items))
              (list :id 'z1 :title (if narrow-p "Z1 运镜" "Z1 推进运镜")
                    :icon 'crop :kind 'keyframes :height 20.0 :color "#6366f1"
                    :items zoom-items)
              (list :id 'n1 :title (if narrow-p "N1 标注" "N1 聚光灯打码")
                    :icon 'sparkles :kind 'markers :height 19.0 :color "#60a5fa"
                    :items ann-items)
              (list :id 'c1 :title (if narrow-p "C1 字幕" "C1 双语字幕")
                    :icon 'captions :kind 'markers :height 19.0 :color "#3b82f6"
                    :items caption-items)
              (when hud-items
                (list :id 'k1 :title (if narrow-p "K1 按键" "K1 按键气泡")
                      :icon 'terminal :kind 'markers :height 18.0 :color "#8b5cf6"
                      :items hud-items))))))))

;;;; 6. Main 3-Zone Stage Layout & Root Application / Sidebar Renderers

(defun reel-ui--view-stage (app _st vw vh)
  "Render responsive 3-zone NLE Stage + Bin + Inspector + 6-Track Timeline."
  (let* ((insp-open (egaf-get app :inspector-open))
         (bin-open (egaf-get app :bin-open t))
         (has-bgm (not (string-empty-p (or (egaf-get app :bgm-file) ""))))
         (has-hud (not (null (egaf-get app :keys-hud))))
         (wide-split-p (>= vw 800.0))
         (show-bin-p (and bin-open (>= vw 1020.0)))
         (bin-w (if show-bin-p
                    (egaf-resolve-dim
                     (if (boundp 'reel-bin-width) reel-bin-width 'auto)
                     :axis 'x :default-dp 216.0
                     :container-px vw :min-dp 192.0 :max-dp 268.0)
                  0.0))
         (insp-w (if (and insp-open wide-split-p)
                     (egaf-resolve-dim
                      (if (boundp 'reel-inspector-width) reel-inspector-width 'auto)
                      :axis 'x :default-dp (if (>= vw 1100.0) 276.0 242.0)
                      :container-px vw :min-dp 218.0 :max-dp 336.0)
                   0.0))
         (hdr-h (if (< vw 960.0) 80.0 44.0))
         (tl-total-h (+ 182.0 (if has-bgm 20.5 0.0) (if has-hud 20.5 0.0)))
         (body-h (max 240.0 (- vh hdr-h 26.0)))
         (upper-h (max 176.0 (- body-h tl-total-h)))
         (stage-pane-w (max 220.0 (- vw bin-w insp-w))))
    (if (and insp-open (not wide-split-p))
        ;; Narrow split-window (< 800px): clean scrollable vertical stack
        (egaf-scroll :scroll-id 'reel-narrow-stage-scroll
                     :width 'fill :flex 1.0
          (egaf-vstack :width 'fill :gap 0.0
            (reel-ui--stage-panel
             :key 'stage-main :avail-w vw :avail-h (min 284.0 upper-h)
             :compact-p t :show-top-bar t)
            (reel-ui--timeline-dock :key 'tl-dock :vw vw)
            (egaf-divider)
            (reel-ui--inspector
             :key 'stage-insp :panel-width 'fill :panel-height 268.0)))
      (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
        (egaf-hstack :width 'fill :height upper-h :overflow 'hidden
          (when show-bin-p
            (reel-ui--media-bin
             :key 'stage-bin :panel-width bin-w :panel-height upper-h))
          (egaf-box :width stage-pane-w :height upper-h :overflow 'hidden
            (reel-ui--stage-panel
             :key 'stage-main
             :avail-w stage-pane-w
             :avail-h upper-h
             :compact-p (< stage-pane-w 680.0)
             :show-top-bar t))
          (when (and insp-open wide-split-p)
            (reel-ui--inspector
             :key 'stage-insp :panel-width insp-w :panel-height upper-h)))
        (reel-ui--timeline-dock :key 'tl-dock :vw vw)))))

(defun reel-ui-render (app st vw vh)
  "Render responsive `reel' workspace across narrow, medium & wide viewports."
  (let* ((tab (egaf-get app :tab 'stage))
         (compact-p (< vw 780.0))
         (ultra-narrow-p (< vw 560.0))
         (bin-p (egaf-get app :bin-open t))
         (insp-p (egaf-get app :inspector-open))
         (title (or (egaf-get app :title) "Reel"))
         (assets (egaf-get app :assets))
         (aspect (egaf-get app :aspect 'widescreen))
         (last-exp (egaf-get app :last-export)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (reel-ui--header
       :key 'reel-hdr
       :compact-p compact-p
       :ultra-narrow-p ultra-narrow-p
       :bin-p bin-p
       :inspector-p insp-p)
      (pcase tab
        ('media    (reel-ui-view-media app st vw))
        ('captions (reel-ui-view-captions app st vw))
        ('capture  (reel-ui-view-capture app st vw))
        ('export   (reel-ui-view-export app st vw))
        (_         (reel-ui--view-stage app st vw vh)))
      (egaf-ui-statusbar
       :id 'reel-statusbar
       :left
       (egaf-text
        (if ultra-narrow-p
            "SPC 播停 · j/k/l 穿梭 · s 分割 · z 运镜 · ? 帮助"
          "SPC 播放 · j/k/l 穿梭 · T 双联修剪 · W 词级听写 · A 去静音 · Q 批量交付 · ? 帮助")
        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)
       :right
       (egaf-text
        (if last-exp
            (format "已导出 %s" (file-name-nondirectory last-exp))
          (format "%s · %d 素材 → %s"
                  title (max 1 (length assets)) (reel-ui--aspect-label aspect)))
        :size 11.0 :font (or (egaf-style-get st :font-num) "tabular")
        :color (egaf-style-get st :text-secondary) :ellipsis t)))))

(egaf-defcomponent reel-ui--sidebar-timecode ()
  "Isolated playhead timecode line for `reel-sidebar'."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (ph (float (or (egaf-get app :playhead) 0.0)))
         (out-dur (float (or (egaf-get app :out-duration) 10.0)))
         (title (or (egaf-get app :title) "Reel")))
    (egaf-text (format "%s (%s / %s)"
                       title
                       (reel-model-format-time ph t)
                       (reel-model-format-time out-dur t))
               :size 11.5 :font "tabular"
               :color (egaf-style-get st :text-secondary) :ellipsis t)))

(defun reel-ui-render-sidebar (app st vw _vh)
  "Render compact docked `reel-sidebar' capture & quick-export strip."
  (let* ((rec-p (egaf-get app :recording))
         (rec-sec (float (or (egaf-get app :record-elapsed) 0.0)))
         (aspect (egaf-get app :aspect 'widescreen)))
    (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 12.0
                 :bg (egaf-style-get st :bg)
      (egaf-hstack :width 'fill :justify 'between :align 'center
        (egaf-text "Reel 录屏剪辑台" :size 13.0 :weight 'bold
                   :color (egaf-style-get st :text))
        (egaf-text (reel-ui--aspect-label aspect)
                   :size 11.0 :font "tabular"
                   :color (egaf-style-get st :text-muted)))
      (egaf-ui-button
       (if rec-p (format "停止录制 (%.1fs)" rec-sec) "开始屏幕录制")
       :id 'reel-side-record
       :variant (if rec-p 'danger 'cta)
       :width 'fill :size 'sm :icon (if rec-p 'stop 'record)
       :on-click (lambda (_e) (reel-toggle-record app)))
      (reel-ui--stage-panel
       :key 'reel-side-stage
       :avail-w (max 220.0 (- vw 24.0))
       :avail-h 206.0
       :compact-p t
       :show-top-bar nil)
      (egaf-vstack :width 'fill :gap 6.0
        (reel-ui--sidebar-timecode :key 'side-tc)
        (egaf-ui-button
         "波纹剪除静音停顿" :id 'reel-side-autocut :variant 'secondary
         :width 'fill :size 'xs :icon 'scissors
         :on-click (lambda (_e) (reel-model-auto-cut-silences app)))
        (egaf-ui-button
         "一键导出 60 FPS MP4" :id 'reel-side-export-mp4 :variant 'secondary
         :width 'fill :size 'xs :icon 'download
         :on-click (lambda (_e) (reel-model-trigger-export app 'mp4)))
        (egaf-ui-button
         "一键导出 GIF 到剪贴板" :id 'reel-side-export-gif :variant 'secondary
         :width 'fill :size 'xs :icon 'copy
         :on-click (lambda (_e) (reel-model-trigger-export app 'gif)))))))

(provide 'reel-ui)
;;; reel-ui.el ends here
