;;; reel-ui-views.el --- Media Pool, Transcript, Capture & Export views for Reel -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure declarative workspace tab views for `reel':
;; - `media'    : Multi-Asset Media Pool, BGM master bus & `.reel.json' projects
;; - `captions' : Bilingual transcript, keystroke HUD & chapter table (`C-x C-q')
;; - `capture'  : Native ScreenCaptureKit recorder & local `~/Movies' browser
;; - `export'   : Master MP4, 540p Proxy, Budget GIF, Dual Covers & QA Sheet hub

;;; Code:

(require 'cl-lib)
(require 'dired-x)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'reel-model)

(declare-function reel-import-file "reel" (file &optional app mode))
(declare-function reel-prompt-import "reel" (&optional app mode))
(declare-function reel-prompt-import-bgm "reel" (&optional app))
(declare-function reel-prompt-import-subtitles "reel" (&optional app))
(declare-function reel-open-transcript-buffer "reel" (&optional app))
(declare-function reel-save-project "reel" (&optional app))
(declare-function reel-load-project-file "reel" (file &optional app))
(declare-function reel-toggle-record "reel" (&optional app))
(declare-function reel-refresh-targets "reel" (&optional app))
(declare-function reel-load-demo "reel" (&optional app initial-only))
(declare-function reel-transcribe-whisper "reel" (&optional app))
(declare-function reel-run-render-queue "reel" (&optional app))

(defun reel-ui-views--hairline (st &optional h)
  "Render a crisp `1px' vertical separator of height H (default 12 dp)."
  (egaf-box :width 1.0 :height (float (or h 12.0))
            :bg (egaf-style-get st :border-subtle)
            :flex-shrink 0.0))

;;;; 1. `media' View: Multi-Asset Media Bin, BGM Bus & Saved Projects

(defun reel-ui-view-media (app st vw)
  "Render Multi-Asset Media Pool, BGM selector & saved `.reel.json' projects."
  (let* ((assets (egaf-get app :assets))
         (clips (egaf-get app :clips))
         (bgm-file (or (egaf-get app :bgm-file) ""))
         (bgm-title (or (egaf-get app :bgm-title) "未挂载配乐"))
         (projects (egaf-get app :saved-projects))
         (recent (egaf-get app :recent-files))
         (two-col-p (>= vw 860.0))
         (num-fnt (or (egaf-style-get st :font-num) "tabular")))
    (egaf-scroll :scroll-id 'reel-media-scroll
                 :width 'fill :flex 1.0 :padding 16.0
                 :bg (egaf-style-get st :bg)
      (egaf-vstack :width 'fill :gap 16.0
        ;; Project & Asset Action Header
        (egaf-ui-settings-section
         (format "工程媒体素材池 (%d 个视频源 · %d 段剪辑)"
                 (length assets) (length clips))
         :subtitle "支持混合不同分辨率、帧率及有无音轨的多段视频，自动归一帧率与立体声采样并支持叠化转场。"
         :right
         (egaf-hstack :gap 6.0 :align 'center :wrap t
           (egaf-ui-button
            "导入并追加" :id 'reel-media-append :variant 'cta :size 'xs
            :icon 'plus
            :on-click (lambda (_e) (reel-prompt-import app 'append)))
           (egaf-ui-button
            "替换主素材" :id 'reel-media-replace :variant 'secondary :size 'xs
            :icon 'folder
            :on-click (lambda (_e) (reel-prompt-import app 'replace)))
           (egaf-ui-button
            "保存工程" :id 'reel-media-save :variant 'ghost :size 'xs
            :icon 'download
            :on-click (lambda (_e) (reel-save-project app))))
         (if (null assets)
             (egaf-box :padding 18.0
               (egaf-text "当前工程暂无素材，点击右上角「+ 导入并追加」载入本地 MP4 / MOV / MKV。"
                          :size 12.0 :color (egaf-style-get st :text-muted) :wrap t))
           (egaf-vstack :width 'fill :padding 8.0 :gap 4.0
             (cl-loop
              for a in assets
              for aid = (plist-get a :id)
              for atitle = (or (plist-get a :title) "Clip")
              for aw = (or (plist-get a :width) 1280)
              for ah = (or (plist-get a :height) 720)
              for afps = (or (plist-get a :fps) 30)
              for adur = (float (or (plist-get a :duration) 0.0))
              for aaud = (plist-get a :has-audio)
              for thumb = (reel-model-frame-at (plist-get a :frames) adur (* 0.2 adur))
              collect
              (let ((target-aid aid))
                (egaf-hstack :width 'fill :padding '(8 10) :gap 10.0 :radius 6.0
                             :justify 'between :align 'center
                             :hover (list :bg (egaf-style-get st :surface-hover))
                  (egaf-hstack :gap 10.0 :align 'center :flex 1.0 :overflow 'hidden
                    (if (and (stringp thumb) (not (string-empty-p thumb)))
                        (egaf-image thumb :width 56.0 :height 34.0 :radius 4.0
                                    :fit 'cover :flex-shrink 0.0)
                      (egaf-box :width 56.0 :height 34.0 :radius 4.0
                                :align 'center :justify 'center :flex-shrink 0.0
                                :bg (egaf-style-get st :surface-2)
                        (egaf-icon 'video :size 14.0
                                   :color (egaf-style-get st :text-muted))))
                    (egaf-vstack :flex 1.0 :gap 2.0 :overflow 'hidden
                      (egaf-text atitle :size 12.5 :weight 'medium
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-hstack :gap 7.0 :align 'center
                        (egaf-text (format "%dx%d" aw ah)
                                   :size 11.0 :font num-fnt
                                   :color (egaf-style-get st :text-muted))
                        (reel-ui-views--hairline st 10.0)
                        (egaf-text (format "%.2g FPS" afps)
                                   :size 11.0 :font num-fnt
                                   :color (egaf-style-get st :text-muted))
                        (reel-ui-views--hairline st 10.0)
                        (egaf-text (format "%.1fs" adur)
                                   :size 11.0 :font num-fnt
                                   :color (egaf-style-get st :text-secondary))
                        (reel-ui-views--hairline st 10.0)
                        (egaf-text (if aaud "含原声" "纯画面")
                                   :size 11.0
                                   :color (if aaud
                                              (egaf-style-get st :accent)
                                            (egaf-style-get st :text-subtle))))))
                  (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
                    (egaf-ui-button
                     "追加片段"
                     :id (intern (format "reel-bin-add-%s" aid))
                     :variant 'secondary :size 'xs :icon 'plus
                     :on-click
                     (lambda (_e)
                       (reel-model-append-asset-to-timeline app target-aid 'fade)
                       (egaf-set app :tab 'stage))))))))))
        ;; Two-column lower grid: BGM Audio Bus + Saved Projects / Quick Movies
        (egaf-grid
         :width 'fill :gap 16.0
         :cols (if two-col-p '((:fr 1) (:fr 1)) '((:fr 1)))
         ;; BGM & Broadcast Mastering Card
         (egaf-ui-settings-section
          "背景配乐与广播级母带总线"
          :subtitle "自动跨段无缝循环配乐，开启人声侧链闪避后在讲解时自动压低配乐。"
          (egaf-ui-settings-row
           "当前背景配乐 (BGM)"
           (egaf-hstack :gap 6.0 :align 'center
             (egaf-ui-button
              "选择音频..." :id 'reel-media-pick-bgm :variant 'secondary :size 'xs
              :icon 'music
              :on-click (lambda (_e) (reel-prompt-import-bgm app)))
             (egaf-ui-button
              "内置纯乐" :id 'reel-media-demo-bgm :variant 'ghost :size 'xs
              :on-click (lambda (_e) (reel-model-use-builtin-bgm app)))
             (unless (string-empty-p bgm-file)
               (egaf-ui-button
                "移除" :id 'reel-media-clear-bgm :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (reel-model-push-undo app)
                            (egaf-batch
                              (egaf-set app :bgm-file "")
                              (egaf-set app :bgm-title "未挂载配乐"))))))
           :description (if (string-empty-p bgm-file)
                            "尚未挂载背景音乐（仅输出原片音频轨）"
                          (format "已挂载: %s" bgm-title)))
          (egaf-ui-settings-row
           "人声侧链自动闪避 (Sidechain Ducking)"
           (egaf-ui-toggle :id 'reel-media-duck :bind :bgm-ducking)
           :description "检测到原片讲解声时自动压低配乐 8-12 dB，停顿处平滑回升")
          (egaf-ui-settings-row
           "EBU R128 响度标准化 (-16 LUFS)"
           (egaf-ui-toggle :id 'reel-media-loudnorm :bind :loudnorm)
           :description "对齐 B 站 / YouTube 桌面播客标准响度与 -1.5 dBTP 真峰值限幅"))
         ;; Saved Projects & Local Movies Quick Append
         (egaf-ui-settings-section
          "本机最近视频快速追加 (~/Movies)"
          :right
          (egaf-ui-button
           "刷新列表" :id 'reel-media-refresh :variant 'ghost :size 'xs
           :icon 'refresh
           :on-click (lambda (_e) (reel-refresh-targets app)))
          (if (null recent)
              (egaf-box :padding 16.0
                (egaf-text "未扫描到 ~/Movies 下的视频文件。"
                           :size 12.0 :color (egaf-style-get st :text-muted)))
            (egaf-vstack :width 'fill :padding 8.0 :gap 3.0
              (cl-loop
               for rf in (seq-take recent 8)
               for rpath = (plist-get rf :file)
               for rname = (or (plist-get rf :name) (file-name-nondirectory rpath))
               for rmb = (float (or (plist-get rf :size_mb) 0.0))
               collect
               (let ((target-f rpath))
                 (egaf-hstack :width 'fill :padding '(6 8) :gap 8.0 :radius 6.0
                              :justify 'between :align 'center
                              :hover (list :bg (egaf-style-get st :surface-hover))
                   (egaf-hstack :gap 7.0 :align 'center :flex 1.0 :overflow 'hidden
                     (egaf-icon 'video :size 13.0
                                :color (egaf-style-get st :text-muted))
                     (egaf-text rname :size 12.0
                                :color (egaf-style-get st :text) :ellipsis t))
                   (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                     (egaf-text (format "%.1f MB" rmb)
                                :size 11.0 :font num-fnt
                                :color (egaf-style-get st :text-muted))
                     (egaf-ui-button
                      "追加" :variant 'ghost :size 'xs
                      :on-click (lambda (_e)
                                  (reel-import-file target-f app 'append)))
                     (egaf-ui-button
                      "新开" :variant 'secondary :size 'xs
                      :on-click (lambda (_e)
                                  (reel-import-file target-f app 'replace)))))))
              (when projects
                (list
                 (egaf-divider)
                 (egaf-box :padding '(6 8 2 8)
                   (egaf-text (format "已保存工程快照 (%d)" (length projects))
                              :size 11.0 :weight 'bold
                              :color (egaf-style-get st :text-muted)))
                 (cl-loop
                  for pj in (seq-take projects 4)
                  for pf = (plist-get pj :file)
                  for pt = (or (plist-get pj :title) "Project")
                  collect
                  (let ((target-pf pf))
                    (egaf-hstack :width 'fill :padding '(5 8) :justify 'between
                                 :align 'center :radius 5.0
                      (egaf-text pt :size 11.5 :color (egaf-style-get st :text)
                                 :ellipsis t)
                      (egaf-ui-button
                       "载入" :variant 'ghost :size 'xs
                       :on-click
                       (lambda (_e)
                         (reel-load-project-file target-pf app))))))))))))))))

;;;; 2. `captions' View: Bilingual Subtitles, HUDs, Chapters & SRT I/O

(defun reel-ui-view-captions (app st vw)
  "Render bilingual captions, keystroke HUDs & chapters (`C-x C-q' ready)."
  (let* ((captions (egaf-get app :captions))
         (huds (egaf-get app :keys-hud))
         (markers (egaf-get app :markers))
         (rows
          (append
           (mapcar (lambda (c)
                     (let ((s (float (or (plist-get c :start) 0.0)))
                           (e (float (or (plist-get c :end) 0.0))))
                       (list :id (plist-get c :id)
                             :row-kind 'caption
                             :kind-tag "字幕"
                             :time-str (format "%s - %s"
                                               (reel-model-format-time s t)
                                               (reel-model-format-time e t))
                             :start s :end e
                             :primary (or (plist-get c :primary) "")
                             :secondary (or (plist-get c :secondary) ""))))
                   captions)
           (mapcar (lambda (h)
                     (let ((s (float (or (plist-get h :start) 0.0)))
                           (e (float (or (plist-get h :end) 0.0))))
                       (list :id (plist-get h :id)
                             :row-kind 'hud
                             :kind-tag "按键"
                             :time-str (format "%s - %s"
                                               (reel-model-format-time s t)
                                               (reel-model-format-time e t))
                             :start s :end e
                             :primary (or (plist-get h :keys) "")
                             :secondary "Keystroke HUD")))
                   huds)
           (mapcar (lambda (m)
                     (let ((s (float (or (plist-get m :sec) 0.0))))
                       (list :id (plist-get m :id)
                             :row-kind 'marker
                             :kind-tag "章节"
                             :time-str (format "%s (锚点)"
                                               (reel-model-format-time s t))
                             :start s :end (+ s 0.1)
                             :primary (or (plist-get m :label) "")
                             :secondary "Chapter Marker")))
                   markers)))
         (sorted-rows
          (sort (copy-sequence rows)
                (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
         (sel-id (egaf-get app :selected-id))
         (sel-row (cl-find-if (lambda (x) (equal (plist-get x :id) sel-id))
                              sorted-rows))
         (asr-running (egaf-get app :asr-running))
         (fillers (egaf-get app :detected-fillers))
         (text-cut-p (egaf-get app :text-based-cut t))
         (compact-p (< vw 720.0)))
    (egaf-vstack :width 'fill :flex 1.0 :bg (egaf-style-get st :bg)
      (egaf-ui-scope-bar
       :left
       (egaf-hstack :gap 5.0 :align 'center :overflow 'hidden
         (egaf-ui-button
          (if asr-running "Whisper 识别中..." "Whisper 词级听写")
          :id 'reel-cap-whisper :variant 'cta :size 'xs
          :icon 'mic :disabled asr-running
          :tooltip "调用本机 whisper.cpp (Metal) 离线转写词级时间戳字幕 (W)"
          :on-click (lambda (_e) (reel-transcribe-whisper app)))
         (when fillers
           (egaf-ui-button
            (format "剔除口癖 (%d)" (length fillers))
            :id 'reel-cap-cut-fillers :variant 'secondary :size 'xs
            :icon 'scissors
            :tooltip "一键波纹剪除检出的嗯/呃/那个/um/uh口癖片段"
            :on-click (lambda (_e) (reel-model-excise-all-fillers app))))
         (egaf-ui-button
          "+ 字幕" :id 'reel-cap-add :variant 'secondary :size 'xs
          :icon 'captions
          :on-click (lambda (_e) (reel-model-add-caption-at-playhead app)))
         (unless compact-p
           (list
            (egaf-ui-button
             "+ 按键" :id 'reel-hud-add :variant 'ghost :size 'xs
             :icon 'terminal
             :on-click (lambda (_e) (reel-model-add-hud-at-playhead app)))
            (egaf-ui-button
             "+ 章节" :id 'reel-mk-add :variant 'ghost :size 'xs
             :icon 'clock
             :on-click (lambda (_e) (reel-model-add-marker-at-playhead app)))
            (egaf-ui-button
             "删词剪片" :id 'reel-cap-textcut-toggle :variant 'ghost :size 'xs
             :active text-cut-p
             :tooltip "开启后在 C-x C-q 或文稿 buffer 删掉台词行会同步波纹剪除对应视频"
             :on-click (lambda (_e) (egaf-update app :text-based-cut #'not)))
            (egaf-ui-button
             "导入 SRT" :id 'reel-cap-import-srt :variant 'ghost :size 'xs
             :icon 'folder
             :on-click (lambda (_e) (reel-prompt-import-subtitles app)))
            (egaf-ui-button
             "导出 SRT" :id 'reel-cap-export-srt :variant 'ghost :size 'xs
             :icon 'download
             :on-click (lambda (_e) (reel-model-export-subtitles app)))
            (egaf-ui-button
             "文稿剪片" :id 'reel-cap-buf :variant 'ghost :size 'xs
             :icon 'code
             :on-click (lambda (_e) (reel-open-transcript-buffer app)))))
         (when sel-row
           (list
            (when (eq (plist-get sel-row :row-kind) 'caption)
              (egaf-ui-button
               "剪除本句画面" :id 'reel-cap-text-cut :variant 'secondary :size 'xs
               :icon 'scissors
               :on-click
               (lambda (_e)
                 (reel-model-text-cut-caption app (plist-get sel-row :id)))))
            (egaf-ui-button
             "仅删字" :id 'reel-cap-del :variant 'ghost :size 'xs :icon 'trash
             :on-click (lambda (_e) (reel-model-delete-selected app))))))
       :right
       (egaf-ui-search-bar
        :id 'reel-cap-search :input-id 'reel-cap-search-input
        :bind :caption-query :placeholder "搜索台词、快捷键或章节..."
        :width (if (< vw 580.0) 132.0 200.0)))
      (egaf-ui-data-table
       :key 'reel-captions-dt :id 'reel-captions-table
       :scroll-id 'reel-captions-scroll
       :dom-collection 'captions
       :flex 1.0
       :row-id :id :bind :selected-id
       :filter :caption-query :filter-keys '(:primary :secondary :kind-tag)
       :rows sorted-rows
       :on-select
       (lambda (row id _idx)
         (egaf-batch
           (egaf-set app :selected-kind (or (plist-get row :row-kind) 'caption))
           (egaf-set app :selected-id id)
           (egaf-set app :playhead (+ (float (or (plist-get row :start) 0.0)) 0.04))))
       :on-activate
       (lambda (row id _idx)
         (egaf-batch
           (egaf-set app :selected-kind (or (plist-get row :row-kind) 'caption))
           (egaf-set app :selected-id id)
           (egaf-set app :playhead (+ (float (or (plist-get row :start) 0.0)) 0.04))
           (egaf-set app :tab 'stage)
           (egaf-set app :inspector-open t)))
       :columns
       '((:key :kind-tag :title "类型" :width 64.0 :hide-below 540)
         (:key :time-str :sort-value :start :title "时间段" :width 120.0 :mono t)
         (:key :primary :title "主字幕 / 按键 / 章节标题"
          :width (:minmax 140.0 (:fr 2)))
         (:key :secondary :title "英文副字幕 / 说明"
          :width (:minmax 120.0 (:fr 2)) :hide-below 680)))
      (when sel-row
        (let ((rid (plist-get sel-row :id))
              (rkind (plist-get sel-row :row-kind)))
          (egaf-hstack :width 'fill :padding '(10 14) :gap 10.0 :wrap t
                       :align 'end
                       :bg (egaf-style-get st :surface)
                       :border-top (list 1.0 (egaf-style-get st :border))
            (egaf-ui-input
             :id 'reel-cap-inline-primary
             :flex 1.0
             :label (pcase rkind
                      ('hud "快捷键气泡文本")
                      ('marker "章节标题")
                      (_ "主字幕文本"))
             :value (or (plist-get sel-row :primary) "")
             :on-change
             (lambda (v)
               (pcase rkind
                 ('hud (reel-model-update-item app :keys-hud rid (list :keys v)))
                 ('marker (reel-model-update-item app :markers rid (list :label v)))
                 (_ (reel-model-update-item app :captions rid (list :primary v))))))
            (when (eq rkind 'caption)
              (egaf-ui-input
               :id 'reel-cap-inline-secondary
               :flex 1.0
               :label "副字幕（English / 译文）"
               :value (or (plist-get sel-row :secondary) "")
               :on-change
               (lambda (v)
                 (reel-model-update-item app :captions rid (list :secondary v)))))
            (egaf-ui-button
             "回舞台预览" :id 'reel-cap-jump-stage :variant 'secondary :size 'sm
             :icon 'play
             :on-click (lambda (_e) (egaf-set app :tab 'stage)))))))))

;;;; 3. `capture' View: Native ScreenCaptureKit Recorder & Media Importer

(defun reel-ui-view-capture (app st _vw)
  "Render native ScreenCaptureKit recorder & recent local media importer."
  (let* ((rec-p (egaf-get app :recording))
         (rec-sec (float (or (egaf-get app :record-elapsed) 0.0)))
         (target-kind (egaf-get app :capture-kind 'screen))
         (windows (egaf-get app :capture-windows))
         (recent (egaf-get app :recent-files))
         (sel-win (egaf-get app :capture-window-id))
         (mono-fnt (egaf-style-get st :font-mono)))
    (egaf-scroll :scroll-id 'reel-capture-scroll
                 :width 'fill :flex 1.0 :padding 16.0
                 :bg (egaf-style-get st :bg)
      (egaf-vstack :width 'fill :gap 16.0
        (egaf-ui-settings-section
         "原生高清录屏捕获 (macOS ScreenCaptureKit)"
         :subtitle "录制完成后自动抽取 144 帧高清胶片预览、128 桶音频包络与静音区间并载入舞台。"
         :right
         (egaf-hstack :gap 8.0 :align 'center
           (egaf-ui-button
            "刷新窗口" :id 'reel-cap-refresh :variant 'ghost :size 'xs
            :icon 'refresh
            :on-click (lambda (_e) (reel-refresh-targets app)))
           (egaf-ui-button
            "载入内置演示工程" :id 'reel-cap-demo :variant 'secondary :size 'xs
            :icon 'sparkles
            :on-click (lambda (_e) (reel-load-demo app))))
         (egaf-ui-settings-row
          "捕获源范围"
          (egaf-ui-segmented
           '((screen "全屏显示器") (window "指定应用窗口"))
           :bind :capture-kind :id 'reel-seg-cap-kind :item-width 96.0)
          :description "支持录制当前桌面全屏或单独捕获某个应用无遮挡窗口")
         (egaf-ui-settings-row
          "音频采集通道"
          (egaf-ui-segmented
           '((none "静音") (system "系统声") (mic "麦克风") (both "双轨"))
           :bind :capture-audio :id 'reel-seg-cap-audio :item-width 62.0)
          :description "默认静音录制；录制解说演示时可选麦克风或系统内录")
         (egaf-ui-settings-row
          "录制控制"
          (egaf-ui-button
           (if rec-p (format "停止录制并导入 (%.1fs)" rec-sec) "开始高清录制")
           :id 'reel-btn-capture-main
           :variant (if rec-p 'danger 'cta)
           :size 'sm
           :icon (if rec-p 'stop 'record)
           :on-click (lambda (_e) (reel-toggle-record app)))
          :description (if sel-win
                           (format "当前已选窗口 ID: #%s" sel-win)
                         "点击右侧按钮立即启动，再次点击优雅封口 MP4 并进入剪辑舞台")))
        (when (and (eq target-kind 'window) windows)
          (egaf-ui-settings-section
           (format "可捕获应用窗口 (%d)" (length windows))
           (egaf-vstack :width 'fill :padding 10.0 :gap 4.0
             (cl-loop
              for w in windows
              for wid = (plist-get w :id)
              for wlbl = (or (plist-get w :label) wid)
              for active-p = (equal wid sel-win)
              collect
              (let ((target-wid wid))
                (egaf-hstack :width 'fill :padding '(7 10) :radius 6.0
                             :justify 'between :align 'center :cursor 'hand
                             :bg (if active-p
                                     (egaf-style-get st :surface-2)
                                   'transparent)
                             :hover (list :bg (egaf-style-get st :surface-hover))
                             :on-click
                             (lambda (_e)
                               (egaf-set app :capture-window-id target-wid))
                  (egaf-text wlbl :size 12.0 :color (egaf-style-get st :text)
                             :ellipsis t)
                  (egaf-text (format "#%s" wid)
                             :size 11.0 :font mono-fnt
                             :weight (if active-p 'bold 'normal)
                             :color (if active-p
                                        (egaf-style-get st :accent)
                                      (egaf-style-get st :text-muted)))))))))
        (egaf-ui-settings-section
         "导入本地视频素材 (~/Movies & 最近录屏)"
         :right
         (egaf-ui-button
          "选择任意文件..." :id 'reel-cap-browse :variant 'secondary :size 'xs
          :icon 'folder
          :on-click (lambda (_e) (reel-prompt-import app 'replace)))
         (if (null recent)
             (egaf-box :padding 16.0
               (egaf-text "暂未扫描到最近视频，可点击右上角「选择任意文件...」导入 MP4/MOV。"
                          :size 12.0 :color (egaf-style-get st :text-muted) :wrap t))
           (egaf-vstack :width 'fill :padding 8.0 :gap 4.0
             (cl-loop
              for rf in recent
              for rpath = (plist-get rf :file)
              for rname = (or (plist-get rf :name) (file-name-nondirectory rpath))
              for rmb = (float (or (plist-get rf :size_mb) 0.0))
              collect
              (let ((target-file rpath))
                (egaf-hstack :width 'fill :padding '(8 10) :radius 6.0
                             :justify 'between :align 'center :cursor 'hand
                             :hover (list :bg (egaf-style-get st :surface-hover))
                             :on-click
                             (lambda (_e)
                               (reel-import-file target-file app 'replace))
                  (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
                    (egaf-icon 'video :size 14.0
                               :color (egaf-style-get st :accent))
                    (egaf-text rname :size 12.0 :weight 'medium
                               :color (egaf-style-get st :text) :ellipsis t))
                  (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                    (egaf-text (format "%.1f MB" rmb)
                               :size 11.0 :font "tabular"
                               :color (egaf-style-get st :text-muted))
                    (reel-ui-views--hairline st 11.0)
                    (egaf-text "点击载入" :size 11.0
                               :color (egaf-style-get st :accent)))))))))))))

;;;; 4. `export' View: Master MP4, Proxy, GIF, Dual Covers & Storyboard QA Hub

(defun reel-ui-view-export (app st vw)
  "Render hardware-accelerated MP4, Proxy, GIF, Dual Covers & QA Sheet hub."
  (let* ((exp-kind (egaf-get app :exporting))
         (exp-prog (float (or (egaf-get app :export-progress) 0.0)))
         (exports (egaf-get app :exports))
         (out-dur (float (or (egaf-get app :out-duration) 10.0)))
         (intro-p (egaf-get app :intro-enabled))
         (outro-p (egaf-get app :outro-enabled))
         (full-dur (+ out-dur
                      (if intro-p (float (or (egaf-get app :intro-duration) 2.6)) 0.0)
                      (if outro-p (float (or (egaf-get app :outro-duration) 3.0)) 0.0)))
         (in-pt (egaf-get app :in-point))
         (out-pt (egaf-get app :out-point))
         (two-col-p (>= vw 860.0))
         (mono-fnt (egaf-style-get st :font-mono)))
    (egaf-scroll :scroll-id 'reel-export-scroll
                 :width 'fill :flex 1.0 :padding 16.0
                 :bg (egaf-style-get st :bg)
      (egaf-grid
       :width 'fill :gap 16.0
       :cols (if two-col-p '((:fr 1) (:fr 1)) '((:fr 1)))
       ;; Column 1: Master Encoding & Dual-Cover Typography Specs
       (egaf-vstack :width 'fill :gap 16.0
         (egaf-ui-settings-section
          "渲染画质、编码器与母带规格"
          :subtitle (format "预计总成片 %.1fs%s · Apple VideoToolbox 硬件加速 + BT.709 色彩"
                            full-dur
                            (if (or in-pt out-pt)
                                (format "（已激活区间 %.1fs..%.1fs）"
                                        (or in-pt 0.0) (or out-pt full-dur))
                              ""))
          (egaf-ui-settings-row
           "导出画幅比例"
           (egaf-ui-segmented
            '((widescreen "16:9") (classic "4:3") (square "1:1") (vertical "9:16"))
            :bind :aspect :id 'reel-exp-aspect :item-width 52.0))
          (egaf-ui-settings-row
           "输出分辨率"
           (egaf-ui-segmented
            '((720p "720p") (1080p "1080p") (1440p "2K") (4k "4K"))
            :bind :export-res :id 'reel-exp-res :item-width 52.0))
          (egaf-ui-settings-row
           "视频编码格式"
           (egaf-ui-segmented
            '((h264 "H.264 通用") (hevc "HEVC 高压"))
            :bind :export-codec :id 'reel-exp-codec :item-width 80.0))
          (egaf-ui-settings-row
           "目标帧率"
           (egaf-ui-segmented
            '((30 "30 FPS") (60 "60 FPS"))
            :bind :export-fps :id 'reel-exp-fps :item-width 64.0))
          (egaf-ui-settings-row
           "竖屏 / 方屏智能焦点重构图 (Smart Reframe)"
           (egaf-ui-toggle :id 'reel-exp-reframe :bind :smart-reframe)
           :description "输出 9:16 竖版或 1:1 方屏时自动跟随运镜与鼠标焦点横移裁切，告别上下大黑边")
          (egaf-ui-settings-row
           "导出后自动复制文件引用到剪贴板"
           (egaf-ui-toggle :id 'reel-exp-copy :bind :copy-on-export)
           :description "经 macOS furl 校验回读，可直接 Cmd+V 粘贴发送动图与视频"))
         (egaf-ui-settings-section
          "双比例视频封面版式与文案 (16:9 + 4:3)"
          (egaf-ui-settings-row
           "封面视觉版式"
           (egaf-ui-segmented
            '((editorial "纸感零裁切") (cinema "暗夜光影框"))
            :bind :cover-style :id 'reel-exp-cover-style :item-width 88.0)
           :description "纸感版式保留主图 100% 原始比例零裁切；暗夜版式带立体悬浮窗")
          (egaf-vstack :width 'fill :padding 12.0 :gap 10.0
            (egaf-ui-input
             :id 'reel-input-cover-badge :bind :cover-badge
             :label "顶部标识 (Kicker)")
            (egaf-ui-input
             :id 'reel-input-cover-title :bind :cover-title
             :label "封面主标题")
            (egaf-ui-input
             :id 'reel-input-cover-subtitle :bind :cover-subtitle
             :label "封面副标题（用 · 分隔双行）"))))
       ;; Column 2: Multi-Platform Render Queue + 6-Target Hub & Artifacts List
       (egaf-vstack :width 'fill :gap 16.0
         (let ((qtargets (egaf-get app :queue-targets))
               (qstatus (or (egaf-get app :queue-status) "")))
           (egaf-ui-settings-section
            "多平台批量交付矩阵 (Batch Render Queue)"
            :subtitle "一次勾选后台串行输出 B 站/YouTube 16:9 横屏母带、短视频 9:16 智能重构图竖版、双封面、GIF 与质检表。"
            :right
            (egaf-ui-button
             (if (eq exp-kind 'queue)
                 (format "队列渲染中 %d%%" (round (* exp-prog 100.0)))
               "启动批量交付队列")
             :id 'reel-exp-btn-queue :variant 'cta :size 'xs
             :icon 'layers :disabled (not (null exp-kind))
             :on-click (lambda (_e) (reel-run-render-queue app)))
            (egaf-vstack :width 'fill :padding '(8 12) :gap 8.0
              (egaf-hstack :width 'fill :gap 6.0 :wrap t
                (cl-loop
                 for pair in '((master-16x9 "16:9 横屏母带")
                               (shorts-9x16 "9:16 竖版重构图")
                               (covers      "16:9+4:3 双封面")
                               (gif         "GitHub 预算 GIF")
                               (qa-sheet    "3x3 分镜质检表"))
                 for qid = (car pair)
                 for qlbl = (cadr pair)
                 for on-p = (alist-get qid qtargets t)
                 collect
                 (let ((target-q qid))
                   (egaf-ui-button
                    qlbl
                    :id (intern (format "reel-qtoggle-%s" qid))
                    :variant (if on-p 'secondary 'ghost)
                    :active on-p :size 'xs
                    :on-click
                    (lambda (_e)
                      (let ((cp (copy-alist (egaf-untracked (egaf-get app :queue-targets)))))
                        (setf (alist-get target-q cp nil nil #'eq)
                              (not (alist-get target-q cp t)))
                        (egaf-set app :queue-targets cp)))))))
              (unless (string-empty-p qstatus)
                (egaf-text qstatus :size 11.0 :font "tabular"
                           :color (egaf-style-get st :accent))))))
         (egaf-ui-settings-section
          "单目标即时渲染"
          :right (when exp-kind
                   (egaf-text
                    (format "正在渲染 %s · %d%%"
                            (upcase (symbol-name exp-kind))
                            (round (* exp-prog 100.0)))
                    :size 11.5 :font "tabular" :weight 'bold
                    :color (egaf-style-get st :accent)))
          (egaf-ui-settings-row
           "产品级大师成片 (MP4 + SRT + Chapters)"
           (egaf-ui-button
            "渲染成片" :id 'reel-exp-btn-mp4 :variant 'cta :size 'sm
            :icon 'download :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'mp4)))
           :description "合成多源转场、2x 超采样运镜、调色、标注打码、片头尾卡与侧链母带，同步输出 .srt 与章节表")
          (egaf-ui-settings-row
           "540p 极速成片预渲染 (Proxy MP4)"
           (egaf-ui-button
            "极速预演" :id 'reel-exp-btn-proxy :variant 'secondary :size 'sm
            :icon 'play :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'proxy)))
           :description "数秒内快速合成完整转场、运镜与音频闪避草样，用于审片定剪")
          (egaf-ui-settings-row
           "体积预算自适应高清动图 (GIF)"
           (egaf-ui-button
            "导出 GIF" :id 'reel-exp-btn-gif :variant 'secondary :size 'sm
            :icon 'sparkles :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'gif)))
           :description "双遍 palettegen + 12MB 体积预算自适应缩放，适合 GitHub README 与 PR")
          (egaf-ui-settings-row
           "16:9 + 4:3 双尺寸高清视频封面 (PNG)"
           (egaf-ui-button
            "生成双封面" :id 'reel-exp-btn-cover :variant 'secondary :size 'sm
            :icon 'layers :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'cover)))
           :description "以当前播放头帧为主图，一次输出 1920x1080 与 1440x1080 双比例封面")
          (egaf-ui-settings-row
           "3×3 全片九宫格分镜质检表 (QA Sheet PNG)"
           (egaf-ui-button
            "生成质检表" :id 'reel-exp-btn-qa :variant 'secondary :size 'sm
            :icon 'grid :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'qa-sheet)))
           :description "对最新导出成片均匀抽帧拼成带时间码与编码参数的 1920x1220 质检大图")
          (egaf-ui-settings-row
           "当前舞台美化帧快照 (Snapshot PNG)"
           (egaf-ui-button
            "复制快照" :id 'reel-exp-btn-snap :variant 'secondary :size 'sm
            :icon 'copy :disabled (not (null exp-kind))
            :on-click (lambda (_e) (reel-model-trigger-export app 'snapshot)))
           :description "将当前帧连同渐变壁纸、圆角阴影与标注导出为高清 PNG 截图"))
         (egaf-ui-settings-section
          (format "本次会话已导出产物 (%d)" (length exports))
          (if (null exports)
              (egaf-box :padding 16.0
                (egaf-text "导出后的 MP4、预演片、GIF、双封面与九宫格质检表会列在这里，点击即可在 Dired 定位。"
                           :size 12.0 :color (egaf-style-get st :text-muted) :wrap t))
            (egaf-vstack :width 'fill :padding 8.0 :gap 4.0
              (cl-loop
               for ex in exports
               for f = (or (plist-get ex :file)
                           (plist-get (car-safe (plist-get ex :covers)) :file))
               for k = (upcase (symbol-name (or (plist-get ex :kind) 'mp4)))
               for sz = (plist-get ex :size_mb)
               when (stringp f)
               collect
               (let ((target-f f))
                 (egaf-hstack :width 'fill :padding '(8 10) :radius 6.0
                              :justify 'between :align 'center :cursor 'hand
                              :hover (list :bg (egaf-style-get st :surface-hover))
                              :on-click
                              (lambda (_e)
                                (when (file-exists-p target-f)
                                  (dired-jump t target-f)))
                   (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
                     (egaf-text k :size 10.5 :font mono-fnt :weight 'bold
                                :color (egaf-style-get st :accent))
                     (reel-ui-views--hairline st 11.0)
                     (egaf-text (file-name-nondirectory target-f)
                                :size 12.0 :color (egaf-style-get st :text)
                                :ellipsis t))
                   (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                     (when (numberp sz)
                       (egaf-text (format "%.2f MB" (float sz))
                                  :size 11.0 :font "tabular"
                                  :color (egaf-style-get st :text-muted)))
                     (egaf-text "打开目录" :size 11.0
                                :color (egaf-style-get st :accent))))))))))))))

(provide 'reel-ui-views)
;;; reel-ui-views.el ends here
