;;; reel-model.el --- Multi-asset NLE, ripple sync & worker engine for Reel -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Industrial non-destructive NLE domain model for `reel':
;; - Multi-asset Media Bin (`:assets') & multi-source heterogeneous `:clips'
;;   with `xfade' transitions, freeze-frame holds, and per-clip fade/gain.
;; - Ripple-sync timeline engine (adapted from `video-project') keeping Auto-
;;   Zoom keyframes, bilingual subtitles, keystroke HUDs, Spotlight/Callout/
;;   Redact annotations, and chapter markers aligned across cuts & speed edits.
;; - Non-destructive Color Grading, Keynote Intro/Outro motion cards, EBU R128
;;   `-16 LUFS' + BGM sidechain voice ducking, atomic `.reel.json' project
;;   persistence, SRT/VTT import/export, on-demand HiDPI exact frame decode,
;;   and `mpv' JSON IPC live audio monitoring.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'egaf)

(defvar reel-state-dir)
(defvar reel-export-dir)
(defvar reel-node-program)

;;;; Curated Studio Presets & Catalogs

(defconst reel-model-wallpapers
  '((obsidian  "黑曜" (:linear 135 "#0f172a" "#1e293b") "#0f172a" "#1e293b")
    (indigo    "靛蓝" (:linear 135 "#1e1b4b" "#312e81") "#1e1b4b" "#312e81")
    (sequoia   "暮紫" (:linear 135 "#172554" "#3b0764") "#172554" "#3b0764")
    (aurora    "极光" (:linear 135 "#0c4a6e" "#1e1b4b") "#0c4a6e" "#1e1b4b")
    (frost     "雾灰" (:linear 135 "#1e293b" "#334155") "#1e293b" "#334155")
    (sunset    "琥珀" (:linear 135 "#431407" "#7c2d12") "#431407" "#7c2d12")
    (warmstone "暖岩" (:linear 135 "#292524" "#44403c") "#292524" "#44403c")
    (slate     "石墨" (:linear 135 "#18181b" "#27272a") "#18181b" "#27272a")
    (noir      "影院" (:linear 135 "#09090b" "#111827") "#09090b" "#111827")
    (paper     "画室" (:linear 135 "#e2e8f0" "#cbd5e1") "#e2e8f0" "#cbd5e1"))
  "Curated studio backdrop presets `(ID LABEL EGAF-BG HEX-1 HEX-2)'.")

(defconst reel-model-aspects
  '((widescreen "16:9" 1.7778 "1920x1080 横屏")
    (classic    "4:3"  1.3333 "1440x1080 卡片")
    (square     "1:1"  1.0000 "1080x1080 方形")
    (vertical   "9:16" 0.5625 "1080x1920 竖屏")
    (original   "原始" nil    "跟随主素材比例"))
  "Supported stage & export aspect ratio presets.")

(defconst reel-model-speeds
  '(0.5 0.75 1.0 1.25 1.5 2.0 3.0)
  "Supported non-destructive clip playback speed multipliers.")

(defconst reel-model-transitions
  '((none       "硬切"   0.0)
    (fade       "叠化"   0.38)
    (wipeleft   "左擦除" 0.38)
    (slideup    "上推入" 0.38)
    (smoothleft "丝滑推" 0.42)
    (fadeblack  "闪黑"   0.42))
  "Supported inter-clip `xfade' transitions `(ID LABEL DEFAULT-DUR)'.")

(defconst reel-model-color-presets
  '((neutral     "原片直出" "保持源视频原始色彩与对比")
    (crisp-ui    "锐利代码" "微提反差与亮度锐化，强化终端与编辑器字形")
    (cinema-warm "暖调电影" "柔和暖金高光与胶片暗部层次")
    (cool-tech   "冷峻科技" "清透冷蓝基调，适合硬核工程演示")
    (vivid       "鲜明高反" "提升色彩饱和度与明暗通透感")
    (mono        "经典黑白" "零饱和高反差纪实影调"))
  "Curated non-destructive color grading LUT/look presets.")

(defconst reel-model-caption-styles
  '((glass     "毛玻璃胶囊")
    (clean     "影院纯描边")
    (banner    "发布会底栏")
    (broadcast "经典明黄字"))
  "Subtitle visual presentation styles.")

(defconst reel-model-annotation-kinds
  '((spotlight "聚光灯高亮" "#60a5fa")
    (callout   "指引高亮框" "#818cf8")
    (redact    "隐私打码遮罩" "#f43f5e"))
  "Timed stage annotation & privacy redaction primitives.")

(defconst reel-model-cover-styles
  '((editorial "纸感零裁切" "左文右图 · PragmataPro + 霞鹜文楷")
    (cinema    "暗夜光影框" "工作室渐变壁纸 + 立体悬浮窗"))
  "Dual 16:9 + 4:3 cover layout templates.")

(defconst reel-model--base-dir
  (let ((f (or (bound-and-true-p byte-compile-current-file)
               (and load-file-name
                    (not (string-suffix-p ".eln" load-file-name))
                    (file-truename load-file-name))
               buffer-file-name)))
    (and (stringp f) (file-name-directory f)))
  "Load-time directory of `reel-model.el' (excluding native-comp `.eln').")

(defun reel-model--dir-leaf-eq (dir leaf)
  "Return non-nil when directory path DIR ends with LEAF."
  (and (stringp dir)
       (equal (file-name-nondirectory (directory-file-name dir)) leaf)))

(defun reel-model-package-root ()
  "Locate the `apps/reel/' package root directory safely across `.eln'."
  (let ((dirs (delq nil
                    (list reel-model--base-dir
                          (when-let* ((l1 (locate-library "reel"))
                                      ((not (string-suffix-p ".eln" l1))))
                            (file-name-directory (file-truename l1)))
                          (when-let* ((l2 (locate-library "reel-model"))
                                      ((not (string-suffix-p ".eln" l2))))
                            (file-name-directory (file-truename l2)))))))
    (or (cl-some (lambda (dir)
                   (let ((root (if (reel-model--dir-leaf-eq dir "lisp")
                                   (file-name-directory (directory-file-name dir))
                                 dir)))
                     (and (stringp root)
                          (file-exists-p
                           (expand-file-name "scripts/reel-worker.mjs" root))
                          root)))
                 dirs)
        default-directory)))

(defun reel-model-worker-script ()
  "Return absolute path to `scripts/reel-worker.mjs'."
  (expand-file-name "scripts/reel-worker.mjs" (reel-model-package-root)))

(defun reel-model-wallpaper-entry (wp-id)
  "Return wallpaper tuple for symbol WP-ID, falling back to `obsidian'."
  (or (assq wp-id reel-model-wallpapers)
      (car reel-model-wallpapers)))

(defun reel-model-aspect-string (aspect-sym)
  "Convert internal aspect symbol ASPECT-SYM to worker ratio string."
  (pcase aspect-sym
    ('classic "4:3")
    ('square "1:1")
    ('vertical "9:16")
    ('original "original")
    (_ "16:9")))

(defun reel-model-aspect-ratio (aspect-sym src-w src-h)
  "Resolve numerical width/height ratio for ASPECT-SYM and source dims."
  (let ((entry (assq aspect-sym reel-model-aspects)))
    (or (nth 2 entry)
        (/ (float (max 1 (or src-w 1280)))
           (float (max 1 (or src-h 720)))))))

(defun reel-model-format-time (sec &optional precise)
  "Format seconds SEC as `MM:SS.d' (when PRECISE) or `MM:SS'."
  (let* ((s (max 0.0 (float (or sec 0.0))))
         (mins (floor (/ s 60.0)))
         (rem (- s (* mins 60.0))))
    (if precise
        (format "%02d:%04.1f" mins rem)
      (format "%02d:%02d" mins (floor rem)))))

(defun reel-model-format-timecode (sec &optional fps)
  "Format seconds SEC as SMPTE-style `MM:SS:FF' at FPS (default 30)."
  (let* ((s (max 0.0 (float (or sec 0.0))))
         (rate (max 1 (round (float (or fps 30)))))
         (mins (floor (/ s 60.0)))
         (whole (floor (- s (* mins 60.0))))
         (frac (- s (floor s)))
         (frm (min (1- rate) (floor (* frac rate)))))
    (format "%02d:%02d:%02d" mins whole frm)))

(defun reel-model--round2 (val)
  "Round numeric VAL to 2 decimal places."
  (/ (round (* (float (or val 0.0)) 100.0)) 100.0))

;;;; Multi-Asset Bin Lookup, Transition-Aware Timeline & Ripple Sync Engine

(defun reel-model-normalize-asset (media &optional fallback-id)
  "Normalize probed MEDIA plist into a canonical `:assets' entry."
  (let* ((file (or (plist-get media :file) ""))
         (raw-id (or (plist-get media :id) fallback-id "asset-1"))
         (aid (if (symbolp raw-id) raw-id (intern (format "%s" raw-id))))
         (dur (max 0.5 (float (or (plist-get media :duration) 10.0))))
         (raw-sil (plist-get media :silences))
         (sil-pairs
          (mapcar (lambda (s)
                    (if (and (consp s) (keywordp (car s)))
                        (cons (float (or (plist-get s :start) 0.0))
                              (float (or (plist-get s :end) 0.0)))
                      s))
                  raw-sil)))
    (list :id aid
          :file file
          :title (or (plist-get media :title)
                     (and (not (string-empty-p file)) (file-name-base file))
                     "Clip")
          :width (or (plist-get media :width) 1280)
          :height (or (plist-get media :height) 720)
          :fps (or (plist-get media :fps) 30)
          :codec (or (plist-get media :codec) "h264")
          :duration dur
          :has-audio (not (memq (plist-get media :has_audio) '(nil :false)))
          :size-bytes (or (plist-get media :size_bytes) 0)
          :sidecar-subtitle (or (plist-get media :sidecar_subtitle) "")
          :frames (vconcat (plist-get media :frames))
          :waveform (vconcat (plist-get media :waveform))
          :silences sil-pairs
          :phrases (plist-get media :phrases))))

(defun reel-model-find-asset (assets key)
  "Find asset in ASSETS matching `:id' or `:file' KEY."
  (when (and assets key)
    (cl-find-if (lambda (a)
                  (or (equal (plist-get a :id) key)
                      (and (stringp key)
                           (not (string-empty-p key))
                           (equal (plist-get a :file) key))))
                assets)))

(defun reel-model-clip-asset (assets clip &optional fallback-file)
  "Resolve asset plist from ASSETS for CLIP (with FALLBACK-FILE)."
  (or (reel-model-find-asset assets (plist-get clip :asset-id))
      (reel-model-find-asset assets (plist-get clip :file))
      (reel-model-find-asset assets fallback-file)
      (car assets)))

(defun reel-model-layout-clips (clips)
  "Project non-destructive CLIPS onto output timeline intervals.
Accounts for per-clip `:speed', `:freeze-tail', `:muted', and `xfade'
`:transition' overlaps (matching `reel-worker.mjs' 1:1).
Returns `(LAID-OUT-CLIPS . TOTAL-DURATION)'."
  (let ((cursor 0.0)
        (active-idx 0)
        (out nil))
    (dolist (c clips)
      (let* ((ss (float (or (plist-get c :src-start) 0.0)))
             (se (max (+ ss 0.05) (float (or (plist-get c :src-end) 1.0))))
             (spd (max 0.25 (min 4.0 (float (or (plist-get c :speed) 1.0)))))
             (frz (max 0.0 (min 6.0 (float (or (plist-get c :freeze-tail) 0.0)))))
             (muted (plist-get c :muted))
             (base-len (if muted 0.0 (+ (/ (- se ss) spd) frz)))
             (tr (or (plist-get c :transition) 'none))
             (tr-entry (assq tr reel-model-transitions))
             (raw-td (if (or muted (= active-idx 0) (null tr-entry) (eq tr 'none))
                         0.0
                       (min 1.2
                            (max 0.15 (float (or (plist-get c :transition-dur)
                                                 (nth 2 tr-entry)
                                                 0.38)))
                            (* 0.42 base-len))))
             (eff-td (if (> active-idx 0) (min raw-td (* 0.45 cursor)) 0.0))
             (c-start (if muted cursor (max 0.0 (- cursor eff-td))))
             (c-end (+ c-start (max 0.0 base-len)))
             (c2 (copy-sequence c)))
        (setq c2 (plist-put c2 :start c-start))
        (setq c2 (plist-put c2 :end c-end))
        (setq c2 (plist-put c2 :eff-transition-dur eff-td))
        (unless muted
          (setq cursor c-end
                active-idx (1+ active-idx)))
        (push c2 out)))
    (cons (nreverse out) (max 0.2 cursor))))

(defun reel-model-output-to-source (clips out-sec &optional src-duration)
  "Map output timeline timestamp OUT-SEC through CLIPS to source second.
Returns `(SOURCE-SEC . ACTIVE-CLIP)'."
  (let* ((res (reel-model-layout-clips clips))
         (laid (car res))
         (t-clamped (max 0.0 (float (or out-sec 0.0))))
         (found nil)
         (last-active nil))
    (dolist (c laid)
      (unless (plist-get c :muted)
        (setq last-active c)
        (let ((s (plist-get c :start))
              (e (plist-get c :end)))
          (when (and (>= t-clamped s) (<= t-clamped (+ e 0.0001)))
            ;; Later clip wins inside an xfade overlap region
            (let* ((spd (float (or (plist-get c :speed) 1.0)))
                   (ss (float (or (plist-get c :src-start) 0.0)))
                   (se (float (or (plist-get c :src-end) ss)))
                   (src-t (min se (+ ss (* (- t-clamped s) spd)))))
              (setq found (cons src-t c)))))))
    (cond
     (found found)
     (last-active
      (cons (float (or (plist-get last-active :src-end) 0.0)) last-active))
     (t
      (cons (min (float (or src-duration 10.0)) t-clamped) nil)))))

(defun reel-model-composite-waveform (assets clips out-duration &optional bins fallback-wf)
  "Synthesize a multi-clip output-mapped waveform vector & output silences.
Returns `(WAVEFORM-VECTOR . OUTPUT-SILENCES)' across CLIPS and ASSETS."
  (let* ((n-bins (or bins 128))
         (dur (max 0.2 (float (or out-duration 10.0))))
         (laid (car (reel-model-layout-clips clips)))
         (active (cl-remove-if (lambda (c) (plist-get c :muted)) laid)))
    (if (null active)
        (cons (or fallback-wf (make-vector n-bins 0.08)) nil)
      (let ((vec (make-vector n-bins 0.06))
            (out-sils nil))
        ;; Project each bin center onto its active clip's asset waveform
        (dotimes (bi n-bins)
          (let* ((t-out (* (/ (+ (float bi) 0.5) (float n-bins)) dur))
                 (mapped (reel-model-output-to-source laid t-out dur))
                 (src-t (car mapped))
                 (clip (cdr mapped))
                 (asset (and clip (reel-model-clip-asset assets clip)))
                 (awf (or (and asset (plist-get asset :waveform)) fallback-wf))
                 (adur (max 0.1 (float (or (and asset (plist-get asset :duration)) dur))))
                 (vol (float (or (and clip (plist-get clip :volume)) 1.0))))
            (when (and (vectorp awf) (> (length awf) 0))
              (let* ((ratio (max 0.0 (min 0.9999 (/ (max 0.0 src-t) adur))))
                     (aidx (min (1- (length awf)) (max 0 (floor (* ratio (length awf))))))
                     (amp (min 1.0 (* (float (or (aref awf aidx) 0.06)) (min 1.35 vol)))))
                (aset vec bi (max 0.04 amp))))))
        ;; Project source silence intervals that still survive inside active clips
        (dolist (c active)
          (let* ((asset (reel-model-clip-asset assets c))
                 (sils (and asset (plist-get asset :silences)))
                 (cs (float (or (plist-get c :start) 0.0)))
                 (ss (float (or (plist-get c :src-start) 0.0)))
                 (se (float (or (plist-get c :src-end) ss)))
                 (spd (max 0.25 (float (or (plist-get c :speed) 1.0)))))
            (dolist (sil sils)
              (let* ((x0 (max ss (float (or (car-safe sil) 0.0))))
                     (x1 (min se (float (or (cdr-safe sil) 0.0)))))
                (when (> (- x1 x0) 0.22)
                  (push (cons (+ cs (/ (- x0 ss) spd))
                              (+ cs (/ (- x1 ss) spd)))
                        out-sils))))))
        (cons vec (nreverse out-sils))))))

(defun reel-model--clip-source-key (clip)
  "Return source identity key (`:asset-id' or `:file') for CLIP."
  (or (plist-get clip :asset-id)
      (plist-get clip :file)
      'primary))

(defun reel-model--remap-timestamp (old-laid new-laid t-old)
  "Map old output timestamp T-OLD across OLD-LAID -> source -> NEW-LAID."
  (let* ((t0 (max 0.0 (float (or t-old 0.0))))
         (hit-old nil))
    (dolist (oc old-laid)
      (unless (plist-get oc :muted)
        (let ((s (float (or (plist-get oc :start) 0.0)))
              (e (float (or (plist-get oc :end) 0.0))))
          (when (and (null hit-old) (>= t0 (- s 0.001)) (<= t0 (+ e 0.001)))
            (let* ((spd (max 0.25 (float (or (plist-get oc :speed) 1.0))))
                   (ss (float (or (plist-get oc :src-start) 0.0)))
                   (se (float (or (plist-get oc :src-end) ss)))
                   (src-t (min se (+ ss (* (max 0.0 (- t0 s)) spd)))))
              (setq hit-old (list (reel-model--clip-source-key oc) src-t)))))))
    (if (null hit-old)
        t0
      (let ((skey (nth 0 hit-old))
            (src-t (nth 1 hit-old))
            (exact-new nil)
            (nearest-new nil)
            (nearest-dist 1e9))
        (dolist (nc new-laid)
          (unless (plist-get nc :muted)
            (when (equal (reel-model--clip-source-key nc) skey)
              (let* ((ss (float (or (plist-get nc :src-start) 0.0)))
                     (se (float (or (plist-get nc :src-end) ss)))
                     (cs (float (or (plist-get nc :start) 0.0)))
                     (ce (float (or (plist-get nc :end) cs)))
                     (spd (max 0.25 (float (or (plist-get nc :speed) 1.0)))))
                (if (and (>= src-t (- ss 0.001)) (<= src-t (+ se 0.001)))
                    (unless exact-new
                      (setq exact-new (min ce (+ cs (/ (max 0.0 (- src-t ss)) spd)))))
                  (let ((d (if (< src-t ss) (- ss src-t) (- src-t se)))
                        (edge (if (< src-t ss) cs ce)))
                    (when (< d nearest-dist)
                      (setq nearest-dist d
                            nearest-new edge))))))))
        (or exact-new nearest-new t0)))))

(defun reel-model--ripple-span-list (items old-laid new-laid new-dur)
  "Ripple-remap `(:start S :end E ...)' ITEMS from OLD-LAID to NEW-LAID."
  (let ((out nil))
    (dolist (it items)
      (let* ((s0 (float (or (plist-get it :start) 0.0)))
             (e0 (float (or (plist-get it :end) (+ s0 1.0))))
             (ns (reel-model--round2
                  (max 0.0 (min new-dur (reel-model--remap-timestamp old-laid new-laid s0)))))
             (ne (reel-model--round2
                  (max 0.0 (min new-dur (reel-model--remap-timestamp old-laid new-laid e0))))))
        (when (>= (- ne ns) 0.18)
          (let ((cp (copy-sequence it)))
            (setq cp (plist-put cp :start ns))
            (setq cp (plist-put cp :end ne))
            (push cp out)))))
    (sort (nreverse out)
          (lambda (a b) (< (plist-get a :start) (plist-get b :start))))))

(defun reel-model--ripple-markers (markers old-laid new-laid new-dur)
  "Ripple-remap chapter MARKERS `(:sec S ...)' from OLD-LAID to NEW-LAID."
  (let ((out nil))
    (dolist (mk markers)
      (let* ((s0 (float (or (plist-get mk :sec) (plist-get mk :start) 0.0)))
             (ns (reel-model--round2
                  (max 0.0 (min (max 0.0 (- new-dur 0.1))
                                (reel-model--remap-timestamp old-laid new-laid s0)))))
             (cp (copy-sequence mk)))
        (setq cp (plist-put cp :sec ns))
        (push cp out)))
    (sort (nreverse out)
          (lambda (a b) (< (plist-get a :sec) (plist-get b :sec))))))

(defun reel-model-frame-at (frames src-duration src-sec)
  "Select cached preview frame file at SRC-SEC from vector/list FRAMES."
  (let* ((vec (if (vectorp frames) frames (vconcat frames)))
         (n (length vec)))
    (when (> n 0)
      (let* ((dur (max 0.1 (float (or src-duration 10.0))))
             (ratio (max 0.0 (min 0.9999 (/ (max 0.0 (float src-sec)) dur))))
             (idx (min (1- n) (max 0 (floor (* ratio n))))))
        (aref vec idx)))))

(defun reel-model-stage-frame-at (app src-file src-duration frames src-sec)
  "Return exact/scrub HiDPI frame for `(SRC-FILE, SRC-SEC)', else filmstrip."
  (let ((exact (egaf-get app :exact-frame))
        (lut (or (egaf-get app :lut-file) ""))
        (rate (float (or (egaf-get app :shuttle-rate) 1.0))))
    (if (and (consp exact)
             (or (not (egaf-get app :playing)) (< rate 0.0))
             (equal (plist-get exact :source-file) src-file)
             (equal (or (plist-get exact :lut) "") lut)
             (< (abs (- (float (or (plist-get exact :sec) -9.0)) (float src-sec)))
                (if (< rate 0.0) 0.16 0.09))
             (stringp (plist-get exact :file))
             (not (string-empty-p (plist-get exact :file))))
        (plist-get exact :file)
      (reel-model-frame-at frames src-duration src-sec))))

(defun reel-model-zoom-at (zooms out-sec)
  "Evaluate smooth cosine Auto-Zoom camera state at OUT-SEC across ZOOMS.
Matches `reel-worker.mjs' `buildZoomExpressions' 1:1 for WYSIWYG GPU preview.
Returns `(:scale FLOAT :fx FLOAT :fy FLOAT :env FLOAT :id SYM-OR-NIL)'."
  (let ((t-now (float (or out-sec 0.0)))
        (hit nil))
    (dolist (z zooms)
      (let ((s (float (or (plist-get z :start) 0.0)))
            (e (float (or (plist-get z :end) 0.0)))
            (sc (float (or (plist-get z :scale) 1.8))))
        (when (and (null hit) (>= t-now s) (<= t-now e) (> e (+ s 0.08)) (> sc 1.02))
          (let* ((dur (- e s))
                 (ramp (min 0.42 (* 0.30 dur)))
                 (env (cond
                       ((< t-now (+ s ramp))
                        (- 0.5 (* 0.5 (cos (* float-pi (/ (- t-now s) (max 0.01 ramp)))))))
                       ((> t-now (- e ramp))
                        (- 0.5 (* 0.5 (cos (* float-pi (/ (- e t-now) (max 0.01 ramp)))))))
                       (t 1.0)))
                 (fx (min 0.92 (max 0.08 (float (or (plist-get z :fx) 0.5)))))
                 (fy (min 0.92 (max 0.08 (float (or (plist-get z :fy) 0.5))))))
            (setq hit (list :scale (+ 1.0 (* (- sc 1.0) env))
                            :fx (+ 0.5 (* (- fx 0.5) env))
                            :fy (+ 0.5 (* (- fy 0.5) env))
                            :env env
                            :id (plist-get z :id)))))))
    (or hit '(:scale 1.0 :fx 0.5 :fy 0.5 :env 0.0 :id nil))))

(defun reel-model-active-overlay-at (items out-sec)
  "Return first item in ITEMS active at output second OUT-SEC, or nil."
  (let ((t-now (float (or out-sec 0.0))))
    (cl-find-if (lambda (item)
                  (and (>= t-now (float (or (plist-get item :start) 0.0)))
                       (<= t-now (float (or (plist-get item :end) 0.0)))))
                items)))

(defun reel-model-active-chapter-at (markers out-sec)
  "Return `(INDEX . MARKER)' for the latest chapter marker <= OUT-SEC."
  (let ((t-now (float (or out-sec 0.0)))
        (sorted (sort (copy-sequence markers)
                      (lambda (a b)
                        (< (float (or (plist-get a :sec) 0.0))
                           (float (or (plist-get b :sec) 0.0))))))
        (best nil)
        (idx 0))
    (dolist (mk sorted)
      (setq idx (1+ idx))
      (when (<= (float (or (plist-get mk :sec) 0.0)) (+ t-now 0.02))
        (setq best (cons idx mk))))
    best))

;;;; Undo / Redo Snapshot Stack (60 Steps) & Timeline Recomputation

(defconst reel-model--history-keys
  '(:assets :clips :zooms :captions :keys-hud :annotations :markers :clicks
    :in-point :out-point :wallpaper :aspect :padding :radius :shadow
    :window-bar :color-preset :lut-file :lut-title :brightness :contrast
    :saturation :sharpness :caption-style :bilingual :bgm-file :bgm-title
    :bgm-volume :bgm-ducking :voice-boost :loudnorm :intro-enabled
    :intro-title :intro-subtitle :outro-enabled :outro-headline :outro-cmd
    :chapter-pill-enabled :smart-reframe :cover-style :cover-title
    :cover-subtitle :cover-badge)
  "State keys captured in each Undo/Redo snapshot.")

(defun reel-model--snapshot (app)
  "Capture immutable plist of `reel-model--history-keys' on APP."
  (egaf-untracked
    (let ((snap nil))
      (dolist (k reel-model--history-keys)
        (setq snap (plist-put snap k (copy-tree (egaf-get app k)))))
      snap)))

(defun reel-model--restore-snapshot (app snap)
  "Apply history snapshot SNAP back onto APP inside one reactive batch."
  (egaf-batch
    (dolist (k reel-model--history-keys)
      (when (plist-member snap k)
        (egaf-set app k (copy-tree (plist-get snap k)))))
    (reel-model-recompute-timeline app nil)))

(defun reel-model-push-undo (app)
  "Push current timeline & stage snapshot onto APP's `:undo-stack'."
  (let* ((snap (reel-model--snapshot app))
         (stack (egaf-untracked (egaf-get app :undo-stack))))
    (egaf-set app :undo-stack (seq-take (cons snap stack) 60))
    (egaf-set app :redo-stack nil)))

(defun reel-model-undo (app)
  "Undo last timeline or stage edit on APP."
  (let ((undo-list (egaf-untracked (egaf-get app :undo-stack))))
    (if (null undo-list)
        (progn
          (egaf-ui-notify app "没有可撤销的操作" :variant 'info)
          nil)
      (let ((cur (reel-model--snapshot app))
            (prev (car undo-list)))
        (egaf-batch
          (egaf-set app :undo-stack (cdr undo-list))
          (egaf-set app :redo-stack
                    (seq-take (cons cur (egaf-untracked (egaf-get app :redo-stack))) 60))
          (reel-model--restore-snapshot app prev))
        (egaf-ui-notify app "已撤销上一步编辑" :variant 'info)
        t))))

(defun reel-model-redo (app)
  "Redo previously undone timeline or stage edit on APP."
  (let ((redo-list (egaf-untracked (egaf-get app :redo-stack))))
    (if (null redo-list)
        (progn
          (egaf-ui-notify app "没有可重做的操作" :variant 'info)
          nil)
      (let ((cur (reel-model--snapshot app))
            (next (car redo-list)))
        (egaf-batch
          (egaf-set app :redo-stack (cdr redo-list))
          (egaf-set app :undo-stack
                    (seq-take (cons cur (egaf-untracked (egaf-get app :undo-stack))) 60))
          (reel-model--restore-snapshot app next))
        (egaf-ui-notify app "已重做编辑" :variant 'info)
        t))))

(defun reel-model-next-id (app prefix)
  "Allocate monotonically increasing symbol ID with PREFIX on APP."
  (let ((n (1+ (or (egaf-untracked (egaf-get app :next-seq)) 30))))
    (egaf-set app :next-seq n)
    (intern (format "%s-%d" prefix n))))

(defun reel-model-recompute-timeline (app &optional old-laid-clips)
  "Re-project `:clips', composite output waveform, and ripple overlays.
When OLD-LAID-CLIPS is non-nil and `:ripple-lock' is active, automatically
remaps `:zooms', `:captions', `:keys-hud', `:annotations', and `:markers'."
  (egaf-untracked
    (let* ((raw (egaf-get app :clips))
           (assets (egaf-get app :assets))
           (res (reel-model-layout-clips raw))
           (laid (car res))
           (dur (cdr res))
           (ph (float (or (egaf-get app :playhead) 0.0)))
           (comp (reel-model-composite-waveform
                  assets laid dur 128 (egaf-get app :waveform)))
           (ripple-p (and old-laid-clips (egaf-get app :ripple-lock t))))
      (egaf-batch
        (egaf-set app :clips laid)
        (egaf-set app :out-duration dur)
        (egaf-set app :out-waveform (car comp))
        (egaf-set app :out-silences (cdr comp))
        (when ripple-p
          (egaf-set app :zooms
                    (reel-model--ripple-span-list
                     (egaf-get app :zooms) old-laid-clips laid dur))
          (egaf-set app :captions
                    (reel-model--ripple-span-list
                     (egaf-get app :captions) old-laid-clips laid dur))
          (egaf-set app :keys-hud
                    (reel-model--ripple-span-list
                     (egaf-get app :keys-hud) old-laid-clips laid dur))
          (egaf-set app :annotations
                    (reel-model--ripple-span-list
                     (egaf-get app :annotations) old-laid-clips laid dur))
          (egaf-set app :markers
                    (reel-model--ripple-markers
                     (egaf-get app :markers) old-laid-clips laid dur))
          (egaf-set app :clicks
                    (reel-model--ripple-markers
                     (egaf-get app :clicks) old-laid-clips laid dur)))
        (when (> ph dur)
          (egaf-set app :playhead dur))))))

(defun reel-model-snap-points (app &optional exclude-id)
  "Collect magnetic timeline snap timestamps on APP (excluding EXCLUDE-ID)."
  (egaf-untracked
    (let ((pts (list 0.0
                     (float (or (egaf-get app :playhead) 0.0))
                     (float (or (egaf-get app :out-duration) 10.0)))))
      (when-let* ((ip (egaf-get app :in-point)) ((numberp ip)))
        (push (float ip) pts))
      (when-let* ((op (egaf-get app :out-point)) ((numberp op)))
        (push (float op) pts))
      (dolist (mk (egaf-get app :markers))
        (when-let* ((ms (plist-get mk :sec)) ((numberp ms)))
          (push (float ms) pts)))
      (dolist (c (egaf-get app :clips))
        (unless (or (plist-get c :muted) (equal (plist-get c :id) exclude-id))
          (when-let* ((cs (plist-get c :start)) ((numberp cs)))
            (push (float cs) pts))
          (when-let* ((ce (plist-get c :end)) ((numberp ce)))
            (push (float ce) pts))))
      (delete-dups (mapcar #'reel-model--round2 pts)))))

(defun reel-model-excise-time-range (app out-start out-end &optional reason)
  "Non-destructively razor-cut and ripple-excise `[OUT-START .. OUT-END]' on V1."
  (let* ((s0 (max 0.0 (float (or out-start 0.0))))
         (e0 (float (or out-end 0.0)))
         (clips (egaf-untracked (egaf-get app :clips)))
         (old-laid (car (reel-model-layout-clips clips)))
         (total-dur (cdr (reel-model-layout-clips clips))))
    (if (or (<= (- e0 s0) 0.12) (>= (- e0 s0) (- total-dur 0.25)))
        (progn
          (egaf-ui-notify app "待剪除区间过短或覆盖全片，已取消裁剪" :variant 'warning)
          nil)
      (let ((next-clips nil)
            (cut-p nil))
        (dolist (c old-laid)
          (if (plist-get c :muted)
              (push c next-clips)
            (let* ((cs (float (or (plist-get c :start) 0.0)))
                   (ce (float (or (plist-get c :end) cs)))
                   (ss (float (or (plist-get c :src-start) 0.0)))
                   (se (float (or (plist-get c :src-end) ss)))
                   (spd (max 0.25 (float (or (plist-get c :speed) 1.0)))))
              (cond
               ;; Clip lies completely outside [s0, e0]
               ((or (<= ce (+ s0 0.02)) (>= cs (- e0 0.02)))
                (push c next-clips))
               ;; Clip is completely swallowed by [s0, e0]
               ((and (>= cs (- s0 0.05)) (<= ce (+ e0 0.05)))
                (setq cut-p t))
               ;; [s0, e0] sits strictly inside this single clip -> split into left & right
               ((and (> s0 (+ cs 0.12)) (< e0 (- ce 0.12)))
                (let ((left (copy-sequence c))
                      (right (copy-sequence c))
                      (src-cut-l (min se (+ ss (* (- s0 cs) spd))))
                      (src-cut-r (min se (+ ss (* (- e0 cs) spd))))
                      (rid (reel-model-next-id app "clip")))
                  (setq cut-p t
                        left (plist-put left :src-end (reel-model--round2 src-cut-l))
                        left (plist-put left :freeze-tail 0.0)
                        right (plist-put right :id rid)
                        right (plist-put right :src-start (reel-model--round2 src-cut-r))
                        right (plist-put right :transition 'none))
                  (push left next-clips)
                  (push right next-clips)))
               ;; Overlap cuts tail of clip
               ((> s0 (+ cs 0.10))
                (let ((cp (copy-sequence c))
                      (src-cut (min se (+ ss (* (- s0 cs) spd)))))
                  (setq cut-p t
                        cp (plist-put cp :src-end (reel-model--round2 src-cut))
                        cp (plist-put cp :freeze-tail 0.0))
                  (push cp next-clips)))
               ;; Overlap cuts head of clip
               ((< e0 (- ce 0.10))
                (let ((cp (copy-sequence c))
                      (src-cut (min (- se 0.08) (+ ss (* (- e0 cs) spd)))))
                  (setq cut-p t
                        cp (plist-put cp :src-start (reel-model--round2 src-cut)))
                  (push cp next-clips)))))))
        (if (or (not cut-p) (null next-clips))
            nil
          (reel-model-push-undo app)
          (let ((ordered (nreverse next-clips)))
            (egaf-batch
              ;; Drop captions that were inside the excised range BEFORE ripple remap
              (egaf-set app :captions
                        (cl-remove-if
                         (lambda (cap)
                           (let ((xs (float (or (plist-get cap :start) 0.0)))
                                 (xe (float (or (plist-get cap :end) 0.0))))
                             (and (>= xs (- s0 0.08)) (<= xe (+ e0 0.08)))))
                         (egaf-untracked (egaf-get app :captions))))
              (egaf-set app :clips ordered)
              (egaf-set app :playhead (min s0 (max 0.0 (- total-dur (- e0 s0)))))
              (reel-model-recompute-timeline app old-laid))
            (reel-model-schedule-exact-frame app)
            (when reason
              (egaf-ui-notify
               app (format "%s（已波纹剪除 %.2fs 画面）" reason (- e0 s0))
               :variant 'success))
            t))))))

(defun reel-model-text-cut-caption (app caption-id)
  "Delete CAPTION-ID and ripple-excise its `[start..end]' video slice on V1."
  (let* ((caps (egaf-untracked (egaf-get app :captions)))
         (target (cl-find-if (lambda (c) (equal (plist-get c :id) caption-id)) caps)))
    (if (null target)
        (egaf-ui-notify app "未找到待联动剪除的台词行" :variant 'warning)
      (reel-model-excise-time-range
       app
       (float (or (plist-get target :start) 0.0))
       (float (or (plist-get target :end) 0.0))
       "已按台词联动剪除对应视频片段"))))

(defun reel-model-excise-all-fillers (app)
  "Ripple-excise all ASR-detected filler/hesitation spans on APP."
  (let* ((fillers (egaf-untracked (egaf-get app :detected-fillers)))
         (sorted (sort (copy-sequence fillers)
                       (lambda (a b)
                         (> (float (or (plist-get a :start) 0.0))
                            (float (or (plist-get b :start) 0.0))))))
         (removed 0))
    (if (null sorted)
        (egaf-ui-notify app "当前未检出需要剔除的口癖词（嗯/呃/那个/um/uh）" :variant 'info)
      (dolist (fl sorted)
        (when (reel-model-excise-time-range
               app (plist-get fl :start) (plist-get fl :end))
          (setq removed (1+ removed))))
      (egaf-set app :detected-fillers nil)
      (egaf-ui-notify
       app (format "已自动波纹剪除 %d 处口癖停顿词" removed)
       :variant 'success))))

;;;; Industrial NLE Clip, Track, Range & Overlay Operations

(defun reel-model-split-at-playhead (app)
  "Split the clip intersecting `:playhead' into two contiguous clips."
  (let* ((clips (egaf-untracked (egaf-get app :clips)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (out nil)
         (split-id nil))
    (dolist (c clips)
      (let ((s (float (or (plist-get c :start) 0.0)))
            (e (float (or (plist-get c :end) 0.0))))
        (if (and (null split-id)
                 (not (plist-get c :muted))
                 (> ph (+ s 0.16))
                 (< ph (- e 0.16)))
            (let* ((spd (float (or (plist-get c :speed) 1.0)))
                   (ss (float (or (plist-get c :src-start) 0.0)))
                   (se (float (or (plist-get c :src-end) (+ ss 1.0))))
                   (mid (min (- se 0.05) (+ ss (* (- ph s) spd))))
                   (new-id (reel-model-next-id app "clip"))
                   (left (copy-sequence c))
                   (right (copy-sequence c)))
              (reel-model-push-undo app)
              (setq split-id new-id)
              (setq left (plist-put left :src-end (reel-model--round2 mid)))
              (setq left (plist-put left :freeze-tail 0.0))
              (setq right (plist-put right :id new-id))
              (setq right (plist-put right :src-start (reel-model--round2 mid)))
              (setq right (plist-put right :transition 'none))
              (setq right (plist-put right :label
                                     (format "片段 %d" (+ 2 (length out)))))
              (push left out)
              (push right out))
          (push c out))))
    (if (not split-id)
        (progn
          (egaf-ui-notify app "请将播放头移至片段内部再执行分割" :variant 'warning)
          nil)
      (egaf-batch
        (egaf-set app :clips (nreverse out))
        (egaf-set app :selected-kind 'clip)
        (egaf-set app :selected-id split-id)
        (reel-model-recompute-timeline app nil))
      (egaf-ui-notify app (format "已在 %s 处精准切分片段"
                                  (reel-model-format-time ph t))
                      :variant 'success)
      split-id)))

(defun reel-model-duplicate-selected (app)
  "Duplicate the currently selected clip, zoom, caption, HUD, or annotation."
  (let* ((kind (egaf-untracked (egaf-get app :selected-kind)))
         (sel-id (egaf-untracked (egaf-get app :selected-id)))
         (dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0))))
    (pcase kind
      ('clip
       (let* ((clips (egaf-untracked (egaf-get app :clips)))
              (old-laid (car (reel-model-layout-clips clips)))
              (new-id (reel-model-next-id app "clip"))
              (out nil)
              (hit nil))
         (dolist (c clips)
           (push c out)
           (when (and (null hit) (equal (plist-get c :id) sel-id))
             (let ((cp (copy-sequence c)))
               (setq hit new-id
                     cp (plist-put cp :id new-id)
                     cp (plist-put cp :label (concat (or (plist-get c :label) "片段") " 副本")))
               (push cp out))))
         (when hit
           (reel-model-push-undo app)
           (egaf-batch
             (egaf-set app :clips (nreverse out))
             (egaf-set app :selected-id new-id)
             (reel-model-recompute-timeline app old-laid))
           (egaf-ui-notify app "已复制并追加选中视频片段" :variant 'success))))
      ((or 'zoom 'caption 'hud 'annotation)
       (let* ((lkey (pcase kind
                      ('zoom :zooms)
                      ('caption :captions)
                      ('hud :keys-hud)
                      ('annotation :annotations)))
              (items (egaf-untracked (egaf-get app lkey)))
              (target (cl-find-if (lambda (x) (equal (plist-get x :id) sel-id)) items)))
         (when target
           (let* ((nid (reel-model-next-id app (symbol-name kind)))
                  (s0 (float (or (plist-get target :start) 0.0)))
                  (e0 (float (or (plist-get target :end) (+ s0 1.5))))
                  (len (- e0 s0))
                  (ns (min (max 0.0 (- dur len)) (+ e0 0.15)))
                  (cp (copy-sequence target)))
             (setq cp (plist-put cp :id nid)
                   cp (plist-put cp :start (reel-model--round2 ns))
                   cp (plist-put cp :end (reel-model--round2 (min dur (+ ns len)))))
             (reel-model-push-undo app)
             (egaf-batch
               (egaf-set app lkey
                         (sort (append (copy-sequence items) (list cp))
                               (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
               (egaf-set app :selected-id nid))
             (egaf-ui-notify app "已复制时间轴条目" :variant 'success)))))
      (_
       (egaf-ui-notify app "请先点选要复制的片段、运镜、标注或字幕" :variant 'info)))))

(defun reel-model-move-selected-clip (app delta)
  "Move selected clip earlier (`-1') or later (`+1') on `V1' with ripple."
  (let* ((sel-id (egaf-untracked (egaf-get app :selected-id)))
         (clips (copy-sequence (egaf-untracked (egaf-get app :clips))))
         (old-laid (car (reel-model-layout-clips clips)))
         (idx (cl-position-if (lambda (c) (equal (plist-get c :id) sel-id)) clips))
         (target-idx (and idx (+ idx delta))))
    (if (not (and idx (>= target-idx 0) (< target-idx (length clips))))
        (egaf-ui-notify app "片段已位于首尾边界" :variant 'info)
      (reel-model-push-undo app)
      (cl-rotatef (nth idx clips) (nth target-idx clips))
      (egaf-batch
        (egaf-set app :clips clips)
        (reel-model-recompute-timeline app old-laid))
      (egaf-ui-notify app "已调整片段顺序并自动同步轨道标记" :variant 'success))))

(defun reel-model-add-freeze-at-playhead (app &optional hold-sec)
  "Insert or toggle a non-destructive freeze-frame hold at `:playhead'."
  (let* ((hold (float (or hold-sec 1.4)))
         (clips (egaf-untracked (egaf-get app :clips)))
         (old-laid (car (reel-model-layout-clips clips)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (mapped (reel-model-output-to-source clips ph))
         (hit-clip (cdr mapped)))
    (if (null hit-clip)
        (egaf-ui-notify app "当前位置没有可定格的视频片段" :variant 'warning)
      ;; If playhead is inside the middle of a clip, split first so freeze holds exact frame!
      (let* ((s (float (or (plist-get hit-clip :start) 0.0)))
             (e (float (or (plist-get hit-clip :end) 0.0))))
        (if (and (> ph (+ s 0.2)) (< ph (- e 0.2)))
            (let ((right-id (reel-model-split-at-playhead app)))
              (when right-id
                (let* ((after-split (egaf-untracked (egaf-get app :clips)))
                       (r-idx (cl-position-if (lambda (c) (equal (plist-get c :id) right-id))
                                              after-split))
                       (left-clip (and r-idx (> r-idx 0) (nth (1- r-idx) after-split))))
                  (when left-clip
                    (reel-model-update-item
                     app :clips (plist-get left-clip :id)
                     (list :freeze-tail hold) t)
                    (egaf-batch
                      (egaf-set app :selected-kind 'clip)
                      (egaf-set app :selected-id (plist-get left-clip :id)))
                    (egaf-ui-notify
                     app (format "已在当前帧插入 %.1fs 画面定格" hold)
                     :variant 'success)))))
          (reel-model-push-undo app)
          (reel-model-update-item
           app :clips (plist-get hit-clip :id)
           (list :freeze-tail
                 (if (> (float (or (plist-get hit-clip :freeze-tail) 0.0)) 0.1)
                     0.0
                   hold))
           old-laid)
          (egaf-ui-notify app "已更新片段尾部定格时长" :variant 'success))))))

(defun reel-model-delete-selected (app)
  "Ripple-delete the selected clip, zoom, caption, HUD, annotation, or marker."
  (let ((kind (egaf-untracked (egaf-get app :selected-kind)))
        (sel-id (egaf-untracked (egaf-get app :selected-id))))
    (pcase kind
      ('clip
       (let* ((clips (egaf-untracked (egaf-get app :clips)))
              (old-laid (car (reel-model-layout-clips clips)))
              (active (cl-remove-if (lambda (c) (plist-get c :muted)) clips)))
         (if (<= (length active) 1)
             (egaf-ui-notify app "至少需保留 1 段有效视频片段" :variant 'warning)
           (reel-model-push-undo app)
           (let ((rem (cl-remove-if (lambda (c) (equal (plist-get c :id) sel-id)) clips)))
             (egaf-batch
               (egaf-set app :clips rem)
               (egaf-set app :selected-id (plist-get (car rem) :id))
               (reel-model-recompute-timeline app old-laid))
             (egaf-ui-notify app "已波纹剔除片段并同步后续字幕与运镜" :variant 'info)))))
      ('zoom
       (reel-model-push-undo app)
       (egaf-batch
         (egaf-set app :zooms
                   (cl-remove-if (lambda (z) (equal (plist-get z :id) sel-id))
                                 (egaf-untracked (egaf-get app :zooms))))
         (egaf-set app :selected-kind 'stage)
         (egaf-set app :selected-id nil))
       (egaf-ui-notify app "已移除镜头推进关键帧" :variant 'info))
      ('caption
       (reel-model-push-undo app)
       (egaf-batch
         (egaf-set app :captions
                   (cl-remove-if (lambda (c) (equal (plist-get c :id) sel-id))
                                 (egaf-untracked (egaf-get app :captions))))
         (egaf-set app :selected-kind 'stage)
         (egaf-set app :selected-id nil))
       (egaf-ui-notify app "已删除字幕条目" :variant 'info))
      ('hud
       (reel-model-push-undo app)
       (egaf-batch
         (egaf-set app :keys-hud
                   (cl-remove-if (lambda (k) (equal (plist-get k :id) sel-id))
                                 (egaf-untracked (egaf-get app :keys-hud))))
         (egaf-set app :selected-kind 'stage)
         (egaf-set app :selected-id nil))
       (egaf-ui-notify app "已删除按键气泡 HUD" :variant 'info))
      ('annotation
       (reel-model-push-undo app)
       (egaf-batch
         (egaf-set app :annotations
                   (cl-remove-if (lambda (a) (equal (plist-get a :id) sel-id))
                                 (egaf-untracked (egaf-get app :annotations))))
         (egaf-set app :selected-kind 'stage)
         (egaf-set app :selected-id nil))
       (egaf-ui-notify app "已删除舞台标注遮罩" :variant 'info))
      ('marker
       (reel-model-push-undo app)
       (egaf-batch
         (egaf-set app :markers
                   (cl-remove-if (lambda (m) (equal (plist-get m :id) sel-id))
                                 (egaf-untracked (egaf-get app :markers))))
         (egaf-set app :selected-kind 'stage)
         (egaf-set app :selected-id nil))
       (egaf-ui-notify app "已移除章节标记" :variant 'info))
      (_
       (egaf-ui-notify app "请先在时间轴上点选要删除的片段或标记" :variant 'info)))))

(defun reel-model-update-item (app list-key item-id patch-plist &optional ripple-old)
  "Update item ITEM-ID inside state LIST-KEY on APP with PATCH-PLIST.
When LIST-KEY is `:clips' and RIPPLE-OLD is non-nil, triggers ripple sync."
  (let* ((items (egaf-untracked (egaf-get app list-key)))
         (old-laid (and (eq list-key :clips)
                        ripple-old
                        (if (consp ripple-old)
                            ripple-old
                          (car (reel-model-layout-clips items)))))
         (next (mapcar
                (lambda (entry)
                  (if (equal (plist-get entry :id) item-id)
                      (let ((cp (copy-sequence entry))
                            (p patch-plist))
                        (while p
                          (setq cp (plist-put cp (car p) (cadr p))
                                p (cddr p)))
                        cp)
                    entry))
                items)))
    (egaf-batch
      (egaf-set app list-key next)
      (when (eq list-key :clips)
        (reel-model-recompute-timeline app old-laid)))))

(defun reel-model-auto-cut-silences (app)
  "Automatically split and excise silent dead-air intervals across all clips."
  (let* ((clips (egaf-untracked (egaf-get app :clips)))
         (assets (egaf-untracked (egaf-get app :assets)))
         (old-laid (car (reel-model-layout-clips clips)))
         (fallback-sil (egaf-untracked (egaf-get app :silences)))
         (new-clips nil)
         (cut-count 0)
         (saved-sec 0.0)
         (idx 1))
    (dolist (c clips)
      (if (plist-get c :muted)
          (push c new-clips)
        (let* ((asset (reel-model-clip-asset assets c (egaf-untracked (egaf-get app :source-file))))
               (sils (or (and asset (plist-get asset :silences)) fallback-sil))
               (c-ss (float (or (plist-get c :src-start) 0.0)))
               (c-se (float (or (plist-get c :src-end) 10.0)))
               (spd (float (or (plist-get c :speed) 1.0)))
               (vol (float (or (plist-get c :volume) 1.0)))
               (cursor c-ss)
               (local-cuts 0))
          (dolist (sil sils)
            (let ((ss (max c-ss (float (or (car-safe sil) (plist-get sil :start) 0.0))))
                  (se (min c-se (float (or (cdr-safe sil) (plist-get sil :end) 0.0)))))
              (when (> (- se ss) 0.25)
                (when (> (- ss cursor) 0.20)
                  (push (list :id (intern (format "clip-%d" idx))
                              :asset-id (plist-get asset :id)
                              :file (or (plist-get c :file) (plist-get asset :file))
                              :label (format "精华段 %d" idx)
                              :src-start (reel-model--round2 cursor)
                              :src-end (reel-model--round2 ss)
                              :speed spd :volume vol :muted nil
                              :transition (if (= local-cuts 0)
                                              (or (plist-get c :transition) 'none)
                                            'none))
                        new-clips)
                  (setq idx (1+ idx)
                        local-cuts (1+ local-cuts)))
                (setq cut-count (1+ cut-count)
                      saved-sec (+ saved-sec (/ (- se ss) spd))
                      cursor se))))
          (if (zerop local-cuts)
              (if (>= cursor (- c-se 0.20))
                  nil
                (let ((cp (copy-sequence c)))
                  (setq cp (plist-put cp :src-start (reel-model--round2 cursor)))
                  (push cp new-clips)
                  (setq idx (1+ idx))))
            (when (> (- c-se cursor) 0.20)
              (push (list :id (intern (format "clip-%d" idx))
                          :asset-id (plist-get asset :id)
                          :file (or (plist-get c :file) (plist-get asset :file))
                          :label (format "精华段 %d" idx)
                          :src-start (reel-model--round2 cursor)
                          :src-end (reel-model--round2 c-se)
                          :speed spd :volume vol :muted nil
                          :transition 'none)
                    new-clips)
              (setq idx (1+ idx)))))))
    (if (or (zerop cut-count) (null new-clips))
        (progn
          (egaf-ui-notify app "当前时间轴已无明显静音停顿段" :variant 'info)
          nil)
      (reel-model-push-undo app)
      (let ((ordered (nreverse new-clips)))
        (egaf-batch
          (egaf-set app :clips ordered)
          (egaf-set app :selected-kind 'clip)
          (egaf-set app :selected-id (plist-get (car ordered) :id))
          (reel-model-recompute-timeline app old-laid)))
      (egaf-ui-notify
       app
       (format "已智能剔除 %d 段静音（精简 %.1fs），后续字幕运镜已波纹对齐"
               cut-count saved-sec)
       :variant 'success)
      cut-count)))

(defun reel-model-add-zoom-at-playhead (app &optional fx fy)
  "Insert a smooth Auto-Zoom camera segment at APP's `:playhead'."
  (let* ((dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (s (max 0.0 (min (- dur 0.6) ph)))
         (e (min dur (+ s 2.3)))
         (zid (reel-model-next-id app "zoom"))
         (focus-x (float (or fx 0.48)))
         (focus-y (float (or fy 0.42)))
         (entry (list :id zid
                      :start (reel-model--round2 s)
                      :end (reel-model--round2 e)
                      :scale 1.85
                      :fx focus-x
                      :fy focus-y
                      :label "1.85x")))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :zooms
                (sort (append (copy-sequence (egaf-untracked (egaf-get app :zooms)))
                              (list entry))
                      (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
      (egaf-set app :selected-kind 'zoom)
      (egaf-set app :selected-id zid))
    (egaf-ui-notify app "已添加推进运镜，直接点击舞台画面即可调整焦点" :variant 'success)
    zid))

(defun reel-model-auto-generate-zooms (app)
  "Populate rhythmic Screen Studio Auto-Zoom camera keyframes across APP."
  (let* ((dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0)))
         (foci '((0.36 0.34 1.85) (0.64 0.42 2.05) (0.48 0.60 1.75) (0.30 0.55 1.90)))
         (seg (max 2.2 (/ dur 3.8)))
         (cursor 0.5)
         (idx 0)
         (generated nil))
    (while (and (< (+ cursor 1.2) dur) (< idx 6))
      (let* ((f (nth (mod idx (length foci)) foci))
             (zlen (min 2.5 (- dur cursor 0.2)))
             (zid (reel-model-next-id app "zoom"))
             (sc (nth 2 f)))
        (push (list :id zid
                    :start (reel-model--round2 cursor)
                    :end (reel-model--round2 (+ cursor zlen))
                    :scale sc
                    :fx (nth 0 f)
                    :fy (nth 1 f)
                    :label (format "%.2gx" sc))
              generated)
        (setq cursor (+ cursor seg)
              idx (1+ idx))))
    (when generated
      (reel-model-push-undo app)
      (let ((ordered (nreverse generated)))
        (egaf-batch
          (egaf-set app :zooms ordered)
          (egaf-set app :selected-kind 'zoom)
          (egaf-set app :selected-id (plist-get (car ordered) :id))))
      (egaf-ui-notify app (format "已智能编排 %d 段丝滑推进运镜" (length generated))
                      :variant 'success))))

(defun reel-model-add-caption-at-playhead (app &optional primary secondary)
  "Insert a bilingual caption block at APP's `:playhead'."
  (let* ((dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (s (max 0.0 (min (- dur 0.5) ph)))
         (e (min dur (+ s 2.5)))
         (cid (reel-model-next-id app "cap"))
         (entry (list :id cid
                      :start (reel-model--round2 s)
                      :end (reel-model--round2 e)
                      :primary (or primary "在这里输入主讲台词或重点提要")
                      :secondary (or secondary "Bilingual Subtitle & Motion Overlay"))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :captions
                (sort (append (copy-sequence (egaf-untracked (egaf-get app :captions)))
                              (list entry))
                      (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
      (egaf-set app :selected-kind 'caption)
      (egaf-set app :selected-id cid))
    cid))

(defun reel-model-add-hud-at-playhead (app &optional keys-str)
  "Insert a keystroke HUD pill overlay at APP's `:playhead'."
  (let* ((dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (s (max 0.0 (min (- dur 0.4) ph)))
         (e (min dur (+ s 1.8)))
         (hid (reel-model-next-id app "hud"))
         (entry (list :id hid
                      :start (reel-model--round2 s)
                      :end (reel-model--round2 e)
                      :keys (or keys-str "M-x reel"))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :keys-hud
                (sort (append (copy-sequence (egaf-untracked (egaf-get app :keys-hud)))
                              (list entry))
                      (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
      (egaf-set app :selected-kind 'hud)
      (egaf-set app :selected-id hid))
    hid))

(defun reel-model-add-annotation-at-playhead (app &optional kind label)
  "Insert a timed Spotlight, Callout Box, or Privacy Redact at `:playhead'."
  (let* ((akind (or kind 'spotlight))
         (dur (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0)))
         (ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (s (max 0.0 (min (- dur 0.5) ph)))
         (e (min dur (+ s 2.2)))
         (aid (reel-model-next-id app "ann"))
         (kinfo (or (assq akind reel-model-annotation-kinds)
                    (car reel-model-annotation-kinds)))
         (entry (list :id aid
                      :kind akind
                      :start (reel-model--round2 s)
                      :end (reel-model--round2 e)
                      :x (if (eq akind 'redact) 0.62 0.22)
                      :y (if (eq akind 'redact) 0.10 0.18)
                      :w (if (eq akind 'redact) 0.28 0.52)
                      :h (if (eq akind 'redact) 0.14 0.42)
                      :color (nth 2 kinfo)
                      :label (or label
                                 (pcase akind
                                   ('redact "")
                                   ('callout "核心交互区")
                                   (_ "重点聚焦区域"))))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :annotations
                (sort (append (copy-sequence (egaf-untracked (egaf-get app :annotations)))
                              (list entry))
                      (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))
      (egaf-set app :selected-kind 'annotation)
      (egaf-set app :selected-id aid))
    (egaf-ui-notify app (format "已插入「%s」，点击舞台可直接移动位置" (nth 1 kinfo))
                    :variant 'success)
    aid))

(defun reel-model-add-marker-at-playhead (app &optional label)
  "Insert a Chapter Marker at APP's `:playhead' for pills and MP4 metadata."
  (let* ((ph (reel-model--round2 (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (existing (egaf-untracked (egaf-get app :markers)))
         (mid (reel-model-next-id app "ch"))
         (entry (list :id mid
                      :sec ph
                      :label (or label (format "章节 %d" (1+ (length existing)))))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :markers
                (sort (append (copy-sequence existing) (list entry))
                      (lambda (a b) (< (plist-get a :sec) (plist-get b :sec)))))
      (egaf-set app :selected-kind 'marker)
      (egaf-set app :selected-id mid))
    (egaf-ui-notify app (format "已在 %s 处添加章节标记" (reel-model-format-time ph t))
                    :variant 'success)
    mid))

(defun reel-model-set-in-point (app)
  "Mark `:in-point' at current `:playhead' for sub-range preview/export."
  (let* ((ph (reel-model--round2 (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (out-pt (egaf-untracked (egaf-get app :out-point))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :in-point ph)
      (when (and (numberp out-pt) (<= out-pt (+ ph 0.2)))
        (egaf-set app :out-point nil)))
    (egaf-ui-notify app (format "已设入点 In = %s" (reel-model-format-time ph t))
                    :variant 'info)))

(defun reel-model-set-out-point (app)
  "Mark `:out-point' at current `:playhead' for sub-range preview/export."
  (let* ((ph (reel-model--round2 (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
         (in-pt (egaf-untracked (egaf-get app :in-point))))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :out-point (max 0.25 ph))
      (when (and (numberp in-pt) (>= in-pt (- ph 0.2)))
        (egaf-set app :in-point 0.0)))
    (egaf-ui-notify app (format "已设出点 Out = %s" (reel-model-format-time ph t))
                    :variant 'info)))

(defun reel-model-clear-in-out (app)
  "Clear active `:in-point' and `:out-point' sub-range markers."
  (egaf-batch
    (egaf-set app :in-point nil)
    (egaf-set app :out-point nil))
  (egaf-ui-notify app "已清除入出点区间，恢复全片范围" :variant 'info))

(defun reel-model-append-asset-to-timeline (app asset-id &optional transition)
  "Append asset ASSET-ID from APP's `:assets' bin onto the `V1' timeline."
  (let* ((assets (egaf-untracked (egaf-get app :assets)))
         (asset (reel-model-find-asset assets asset-id)))
    (if (null asset)
        (egaf-ui-notify app "未找到指定媒体素材" :variant 'warning)
      (let* ((clips (egaf-untracked (egaf-get app :clips)))
             (old-laid (car (reel-model-layout-clips clips)))
             (cid (reel-model-next-id app "clip"))
             (dur (float (or (plist-get asset :duration) 5.0)))
             (tr (or transition (if clips 'fade 'none)))
             (new-clip (list :id cid
                             :asset-id (plist-get asset :id)
                             :file (plist-get asset :file)
                             :label (or (plist-get asset :title) "追加片段")
                             :src-start 0.0
                             :src-end dur
                             :speed 1.0
                             :volume 1.0
                             :fade-in 0.0
                             :fade-out 0.0
                             :freeze-tail 0.0
                             :transition tr
                             :transition-dur 0.38
                             :muted nil)))
        (reel-model-push-undo app)
        (egaf-batch
          (egaf-set app :clips (append (copy-sequence clips) (list new-clip)))
          (egaf-set app :selected-kind 'clip)
          (egaf-set app :selected-id cid)
          (reel-model-recompute-timeline app old-laid))
        (egaf-ui-notify
         app (format "已将「%s」追加至时间轴%s"
                     (plist-get asset :title)
                     (if (eq tr 'none) "" "（自动叠化转场）"))
         :variant 'success)
        cid))))

(defun reel-model-on-timeline-item-drag (app entry _track-id mode new-start new-end phase)
  "Handle direct mouse drag-move and edge-trimming on `egaf-ui-timeline'."
  (let ((ikind (plist-get entry :kind))
        (iid (plist-get entry :id))
        (ns (reel-model--round2 new-start))
        (ne (reel-model--round2 new-end)))
    (when (eq phase 'start)
      (reel-model-push-undo app)
      (egaf-batch
        (egaf-set app :selected-kind ikind)
        (egaf-set app :selected-id iid)))
    (pcase ikind
      ((or 'zoom 'caption 'hud 'annotation)
       (let ((lkey (pcase ikind
                     ('zoom :zooms)
                     ('caption :captions)
                     ('hud :keys-hud)
                     ('annotation :annotations))))
         (reel-model-update-item app lkey iid (list :start ns :end ne))))
      ('clip
       ;; Edge-trimming a clip directly adjusts `:src-start' or `:src-end'
       ;; and activates live Dual-Up Trim Slip Monitor during the drag!
       (when (memq mode '(trim-start trim-end))
         (let* ((clips (egaf-untracked (egaf-get app :clips)))
                (assets (egaf-untracked (egaf-get app :assets)))
                (cidx (cl-position-if (lambda (x) (equal (plist-get x :id) iid)) clips))
                (c (and cidx (nth cidx clips)))
                (asset (and c (reel-model-clip-asset assets c)))
                (max-src (float (or (and asset (plist-get asset :duration))
                                    (egaf-untracked (egaf-get app :src-duration))
                                    10.0)))
                (spd (float (or (and c (plist-get c :speed)) 1.0)))
                (old-s (float (or (and c (plist-get c :start)) 0.0)))
                (old-e (float (or (and c (plist-get c :end)) 1.0)))
                (ss (float (or (and c (plist-get c :src-start)) 0.0)))
                (se (float (or (and c (plist-get c :src-end)) max-src))))
           (when c
             (if (eq mode 'trim-start)
                 (let ((nss (max 0.0 (min (- se 0.25) (+ ss (* (- ns old-s) spd))))))
                   (reel-model-update-item
                    app :clips iid (list :src-start (reel-model--round2 nss))
                    (eq phase 'end)))
               (let ((nse (min max-src (max (+ ss 0.25) (+ se (* (- ne old-e) spd))))))
                 (reel-model-update-item
                  app :clips iid (list :src-end (reel-model--round2 nse))
                  (eq phase 'end))))
             (if (eq phase 'end)
                 (unless (egaf-untracked (egaf-get app :dual-trim-pinned))
                   (egaf-set app :trim-preview nil))
               (reel-model-refresh-trim-preview app iid mode)))))))))

(defun reel-model-refresh-trim-preview (app &optional clip-id mode)
  "Populate `:trim-preview' with Outgoing Out-frame & Incoming In-frame."
  (egaf-untracked
    (let* ((clips (cl-remove-if (lambda (c) (plist-get c :muted))
                                (egaf-get app :clips)))
           (assets (egaf-get app :assets))
           (ph (float (or (egaf-get app :playhead) 0.0)))
           (idx (or (and clip-id
                         (cl-position-if
                          (lambda (c) (equal (plist-get c :id) clip-id)) clips))
                    ;; Otherwise pick seam nearest to playhead
                    (let ((best-i 0)
                          (best-d 1e9))
                      (dotimes (i (max 0 (1- (length clips))))
                        (let* ((c0 (nth i clips))
                               (d (abs (- (float (or (plist-get c0 :end) 0.0)) ph))))
                          (when (< d best-d)
                            (setq best-d d best-i i))))
                      best-i)))
           (left-c (if (and (eq mode 'trim-start) (> idx 0))
                       (nth (1- idx) clips)
                     (nth idx clips)))
           (right-c (if (and (eq mode 'trim-start) (> idx 0))
                        (nth idx clips)
                      (and (< (1+ idx) (length clips)) (nth (1+ idx) clips)))))
      ;; Fallback when timeline has only 1 clip: show clip In-point vs Out-point!
      (unless right-c
        (setq right-c left-c))
      (when left-c
        (let* ((la (reel-model-clip-asset assets left-c (egaf-get app :source-file)))
               (ra (reel-model-clip-asset assets right-c (egaf-get app :source-file)))
               (lf (or (plist-get left-c :file) (and la (plist-get la :file)) ""))
               (rf (or (plist-get right-c :file) (and ra (plist-get ra :file)) ""))
               (lsec (if (eq left-c right-c)
                         (float (or (plist-get left-c :src-start) 0.0))
                       (max 0.0 (- (float (or (plist-get left-c :src-end) 1.0)) 0.04))))
               (rsec (if (eq left-c right-c)
                         (max 0.0 (- (float (or (plist-get right-c :src-end) 1.0)) 0.04))
                       (float (or (plist-get right-c :src-start) 0.0))))
               (lthumb (reel-model-frame-at
                        (and la (plist-get la :frames))
                        (and la (plist-get la :duration)) lsec))
               (rthumb (reel-model-frame-at
                        (and ra (plist-get ra :frames))
                        (and ra (plist-get ra :duration)) rsec))
               (state (list :seam-sec (float (or (plist-get left-c :end) 0.0))
                            :left-title (if (eq left-c right-c)
                                            (format "入点 In · %s" (or (plist-get left-c :label) "Clip"))
                                          (format "上段出点 · %s" (or (plist-get left-c :label) "A")))
                            :left-sec lsec
                            :left-frame (or lthumb "")
                            :right-title (if (eq left-c right-c)
                                             (format "出点 Out · %s" (or (plist-get right-c :label) "Clip"))
                                           (format "下段入点 · %s" (or (plist-get right-c :label) "B")))
                            :right-sec rsec
                            :right-frame (or rthumb "")
                            :transition (or (plist-get right-c :transition) 'none))))
          (egaf-set app :trim-preview state)
          (unless (egaf-headless-p app)
            (let ((w (reel-model-ensure-worker app)))
              (when (and (not (string-empty-p lf)) (file-exists-p lf))
                (egaf-worker-call
                 w "extract_frame"
                 (list :file lf :sec lsec :width 768 :exact :false)
                 (lambda (r1)
                   (when (and (egaf-live-p app) (plist-get r1 :ok)
                              (egaf-untracked (egaf-get app :trim-preview)))
                     (let ((cur (copy-sequence (egaf-untracked (egaf-get app :trim-preview)))))
                       (egaf-set app :trim-preview
                                 (plist-put cur :left-frame
                                            (plist-get (plist-get r1 :data) :file))))))
                 :timeout 2.5))
              (when (and (not (string-empty-p rf)) (file-exists-p rf))
                (egaf-worker-call
                 w "extract_frame"
                 (list :file rf :sec rsec :width 768 :exact :false)
                 (lambda (r2)
                   (when (and (egaf-live-p app) (plist-get r2 :ok)
                              (egaf-untracked (egaf-get app :trim-preview)))
                     (let ((cur (copy-sequence (egaf-untracked (egaf-get app :trim-preview)))))
                       (egaf-set app :trim-preview
                                 (plist-put cur :right-frame
                                            (plist-get (plist-get r2 :data) :file))))))
                 :timeout 2.5)))))))))

(defun reel-model-toggle-dual-trim (app)
  "Toggle pinned Dual-Up Trim Slip Monitor on APP's center GPU stage."
  (let ((pinned (not (egaf-untracked (egaf-get app :dual-trim-pinned)))))
    (egaf-set app :dual-trim-pinned pinned)
    (if pinned
        (progn
          (egaf-set app :card-preview nil)
          (reel-model-refresh-trim-preview
           app
           (and (eq (egaf-untracked (egaf-get app :selected-kind)) 'clip)
                (egaf-untracked (egaf-get app :selected-id)))))
      (egaf-set app :trim-preview nil))))

;;;; Default Showcase State & Worker RPC / Audio Monitor Bridge

(defun reel-model-default-demo-tracks (duration &optional asset-id file)
  "Build curated initial clips, Auto-Zooms, captions, HUDs, and markers."
  (let ((d (max 6.0 (float (or duration 10.0))))
        (aid (or asset-id 'asset-demo))
        (f (or file "")))
    (list
     :clips
     (list (list :id 'clip-1 :asset-id aid :file f :label "开场全景"
                 :src-start 0.0 :src-end (min 4.0 d)
                 :speed 1.0 :volume 1.0 :transition 'none :transition-dur 0.38
                 :fade-in 0.25 :fade-out 0.0 :freeze-tail 0.0 :muted nil)
           (list :id 'clip-2 :asset-id aid :file f :label "静音等待段"
                 :src-start (min 4.0 d) :src-end (min 5.3 d)
                 :speed 1.0 :volume 1.0 :transition 'none :transition-dur 0.38
                 :fade-in 0.0 :fade-out 0.0 :freeze-tail 0.0 :muted nil)
           (list :id 'clip-3 :asset-id aid :file f :label "核心交互演示"
                 :src-start (min 5.3 d) :src-end d
                 :speed 1.0 :volume 1.0 :transition 'fade :transition-dur 0.38
                 :fade-in 0.0 :fade-out 0.30 :freeze-tail 0.0 :muted nil))
     :zooms
     (list (list :id 'zoom-1 :start 0.7 :end 3.1 :scale 1.85 :fx 0.38 :fy 0.34
                 :label "1.85x")
           (list :id 'zoom-2 :start (min (- d 2.6) 5.6) :end (min (- d 0.4) 8.4)
                 :scale 2.05 :fx 0.62 :fy 0.44 :label "2.05x"))
     :captions
     (list (list :id 'cap-1 :start 0.3 :end 3.4
                 :primary "在 Emacs 内直接完成多素材非线性剪辑与发布会包装"
                 :secondary "Multi-Asset NLE, Smooth Auto-Zoom & Sidechain Audio Mastering")
           (list :id 'cap-2 :start 5.5 :end (min d 9.4)
                 :primary "波纹去静音、聚光灯打码、片头片尾卡与双比例零裁切封面"
                 :secondary "Hardware VideoToolbox MP4, Budget GIF & Storyboard QA Sheet"))
     :keys-hud
     (list (list :id 'hud-1 :start 0.6 :end 2.4 :keys "M-x reel")
           (list :id 'hud-2 :start 5.6 :end 7.6 :keys "A 波纹去静音 · n 聚光灯标注"))
     :annotations
     (list (list :id 'ann-1 :kind 'spotlight :start 1.1 :end 2.9
                 :x 0.20 :y 0.12 :w 0.38 :h 0.36 :color "#60a5fa"
                 :label "60 FPS GPU 渲染视口"))
     :markers
     (list (list :id 'ch-1 :sec 0.0 :label "工作台总览")
           (list :id 'ch-2 :sec (min (- d 2.0) 5.4) :label "多轨精剪与母带")))))

(defun reel-model--mock-handler (op params)
  "Deterministic offline mock handler for `reel' ERT & headless runs."
  (pcase op
    ("ping" '(:pong t :ts 1700000000))
    ("env_check"
     '(:ffmpeg "/opt/homebrew/bin/ffmpeg"
       :ffprobe "/opt/homebrew/bin/ffprobe"
       :mpv "/opt/homebrew/bin/mpv"
       :rsvg "/opt/homebrew/bin/rsvg-convert"
       :screencast "/Users/geekinney/.local/bin/macos-screencast"
       :hw_videotoolbox t
       :hevc_videotoolbox t))
    ((or "ensure_demo" "probe_import")
     (let ((f (or (plist-get params :file) "/tmp/reel-showcase.mp4")))
       (list :id "asset-demo1"
             :file f
             :title (file-name-base f)
             :width 1280 :height 720 :fps 30 :duration 10.0
             :has_audio t :size_bytes 524288
             :frames '()
             :waveform (cl-loop for i from 0 below 128
                                collect (if (and (>= i 51) (<= i 67))
                                            0.06
                                          (+ 0.25 (* 0.65 (abs (sin (* i 0.24)))))))
             :silences '((:start 4.0 :end 5.3))
             :broll (when (equal op "ensure_demo")
                      (list :id "asset-broll1"
                            :file "/tmp/reel-broll-metrics.mp4"
                            :title "reel-broll-metrics"
                            :width 1280 :height 720 :fps 30 :duration 5.0
                            :has_audio t :size_bytes 262144
                            :frames '()
                            :waveform (make-list 128 0.42)
                            :silences '()))
             :demo_bgm (when (equal op "ensure_demo")
                         '(:file "/tmp/reel-ambient-bgm.wav"
                           :title "reel-ambient-bgm"
                           :duration 16.0)))))
    ("probe_audio"
     (let ((f (or (plist-get params :file) "/tmp/reel-ambient-bgm.wav")))
       (list :file f :title (file-name-base f) :duration 16.0
             :waveform (make-list 128 0.35))))
    ("extract_frame"
     (list :file "" :sec (or (plist-get params :sec) 0.0)
           :source_file (or (plist-get params :file) "")))
    ("parse_subtitles"
     '(:count 2
       :captions ((:start 0.5 :end 3.0 :primary "字幕行 1" :secondary "Subtitle 1")
                  (:start 3.5 :end 6.5 :primary "字幕行 2" :secondary "Subtitle 2"))))
    ("write_subtitles"
     (list :file (or (plist-get params :file) "/tmp/reel-captions.srt") :count 2))
    ("auto_captions"
     '(:source "rhythm" :count 2
       :captions ((:start 0.3 :end 3.5 :primary "自动分段台词 1" :secondary "Scene 1.1")
                  (:start 4.2 :end 8.0 :primary "自动分段台词 2" :secondary "Scene 2.1"))))
    ("transcribe_timeline"
     '(:source "whisper-cli" :model "ggml-large-v3-turbo-q5_0.bin" :count 2
       :captions ((:start 0.4 :end 3.8 :primary "在源码中直接启动多轨 GPU 视频工作台"
                   :secondary "" :has_filler nil
                   :words ((:text "在源码中" :start 0.4 :end 1.4 :p 0.96 :filler nil)))
                  (:start 4.2 :end 7.9 :primary "删改台词即可反向波纹裁剪视频片段"
                   :secondary "" :has_filler nil
                   :words ((:text "删改台词" :start 4.2 :end 5.3 :p 0.95 :filler nil))))
       :fillers ((:start 3.85 :end 4.15 :word "嗯"))))
    ("synthesize_telemetry"
     '(:source "motion_hotspots"
       :clicks ((:sec 1.4 :x 0.38 :y 0.34) (:sec 5.8 :x 0.62 :y 0.44))
       :zooms ((:start 1.08 :end 3.33 :scale 1.85 :fx 0.38 :fy 0.34 :label "1.85x")
               (:start 5.48 :end 7.73 :scale 1.95 :fx 0.62 :fy 0.44 :label "1.95x"))
       :huds ((:start 1.4 :end 3.0 :keys "C-M + Click"))))
    ("analyze_scopes"
     (list :rgb (list :r (make-list 32 0.42)
                      :g (make-list 32 0.56)
                      :b (make-list 32 0.68)
                      :luma_avg 28.4
                      :highlight_clip_pct 0.2)
           :loudness '(:integrated_lufs -16.6 :lra_lu 8.4 :true_peak_dbtp -1.4 :target_lufs -16.0)
           :builtin_luts '((:id "kodak-2383" :title "Kodak 2383 胶片印片" :file "/tmp/kodak-2383.cube")
                           (:id "crisp-code" :title "Crisp Code 终端高反差" :file "/tmp/crisp-code.cube"))))
    ("list_luts"
     '(:luts ((:id "kodak-2383" :title "Kodak 2383 胶片印片" :file "/tmp/kodak-2383.cube"))))
    ("batch_export"
     '(:count 3
       :items ((:job_id "master-16x9" :kind "mp4" :label "16:9 横屏母带" :file "/tmp/reel-master-16x9.mp4")
               (:job_id "shorts-9x16" :kind "mp4" :label "9:16 竖版重构图" :file "/tmp/reel-shorts-9x16.mp4")
               (:job_id "covers" :kind "cover" :label "双比例宣发封面" :file "/tmp/reel-cover-16x9.png"))))
    ("save_project"
     (list :file "/tmp/reel-demo.reel.json"
           :title (or (plist-get params :title) "Reel Demo")
           :saved_at "2026-12-29T17:30:00Z"))
    ("load_project"
     '(:file "/tmp/reel-demo.reel.json" :title "Reel Demo" :project (:title "Reel Demo")))
    ("list_projects"
     '(:projects ((:file "/tmp/reel-demo.reel.json" :title "Reel Demo"
                   :out_duration 8.7 :clips_count 3))))
    ("player_sync" '(:available t :playing t))
    ("player_quit" '(:quit t))
    ("list_targets"
     '(:has_screencast_cli t
       :has_hw_encoder t
       :has_mpv t
       :displays ((:id "main" :label "主显示器 (Full Screen)" :kind "screen"))
       :windows ((:id "101" :label "Emacs · *reel*" :kind "window")
                 (:id "102" :label "iTerm2 · zsh" :kind "window"))
       :recent_files ((:file "/tmp/reel-mock-showcase.mp4"
                       :name "reel-mock-showcase.mp4" :size_mb 1.4))
       :projects ()))
    ("record_start"
     '(:recording t :output "/tmp/reel-mock-capture.mp4" :pid 4242))
    ("record_stop"
     (list :stopped t
           :media (reel-model--mock-handler
                   "probe_import" '(:file "/tmp/reel-mock-capture.mp4"))))
    ((or "export_video" "export_proxy")
     (list :file (if (equal op "export_proxy")
                     "/tmp/reel-proxy-demo.mp4"
                   "/tmp/reel-export-demo.mp4")
           :srt_file "/tmp/reel-export-demo.srt"
           :chapters_file "/tmp/reel-export-demo.chapters.txt"
           :proxy (equal op "export_proxy")
           :width 1920 :height 1080 :fps 60 :duration 8.7 :size_mb 1.85
           :has_audio t :copied nil))
    ("export_gif"
     '(:file "/tmp/reel-export-demo.gif" :size_mb 0.64 :duration 8.7 :copied t))
    ("export_snapshot"
     '(:file "/tmp/reel-snapshot.png" :width 1920 :height 1080 :copied t))
    ("export_cover"
     '(:covers ((:ratio "16x9" :file "/tmp/reel-cover-16x9.png" :width 1920 :height 1080)
                (:ratio "4x3"  :file "/tmp/reel-cover-4x3.png"  :width 1440 :height 1080))
       :copied t))
    ("export_qa_sheet"
     '(:file "/tmp/reel-qa-sheet.png" :frames 9 :duration 8.7))
    (_ nil)))

(defvar reel-model--workers (make-hash-table :test #'eq :weakness 'key)
  "Weak map from live `egaf-app' instance to its `egaf-worker' handle.")

(defvar reel-model--exact-timers (make-hash-table :test #'eq :weakness 'key)
  "Debounced timers fetching paused exact HiDPI frames per `egaf-app'.")

(defun reel-model--resolve-node-bin ()
  "Resolve Node.js executable across GUI Emacs `exec-path' and Homebrew."
  (let ((pref (or (bound-and-true-p reel-node-program) "node")))
    (or (egaf-nodejs-executable pref 18)
        (executable-find pref)
        (cl-find-if #'file-executable-p
                    '("/opt/homebrew/bin/node" "/usr/local/bin/node"))
        pref)))

(defun reel-model-ensure-worker (app)
  "Return or create the keep-alive NDJSON `reel-worker' attached to APP."
  (or (gethash app reel-model--workers)
      (let ((w (egaf-worker-create
                :name "reel-worker"
                :timeout 180.0
                :command (lambda ()
                           (list (reel-model--resolve-node-bin)
                                 (reel-model-worker-script)
                                 "--state-dir"
                                 (expand-file-name
                                  (or (bound-and-true-p reel-state-dir)
                                      (locate-user-emacs-file "reel")))))
                :mock-handler #'reel-model--mock-handler
                :on-event
                (lambda (msg)
                  (when (egaf-live-p app)
                    (pcase (plist-get msg :event)
                      ("export_progress"
                       (let ((pct (float (or (plist-get msg :percent) 0.0)))
                             (stage (or (plist-get msg :stage) "")))
                         (egaf-batch
                           (egaf-set app :export-progress (/ pct 100.0))
                           (egaf-set app :export-stage stage))))
                      ("queue_progress"
                       (egaf-batch
                         (egaf-set app :export-progress
                                   (/ (float (or (plist-get msg :percent) 0.0)) 100.0))
                         (egaf-set app :queue-status
                                   (format "[%d/%d] %s"
                                           (or (plist-get msg :job_index) 1)
                                           (or (plist-get msg :job_count) 1)
                                           (or (plist-get msg :label) "")))))
                      ("monitor_clock"
                       ;; Lock Elisp playhead directly to mpv hardware audio DAC clock!
                       (when (and (egaf-untracked (egaf-get app :playing))
                                  (> (float (or (egaf-untracked (egaf-get app :shuttle-rate)) 1.0))
                                     0.0))
                         (let* ((mfile (plist-get msg :file))
                                (msec (float (or (plist-get msg :src_sec) -1.0)))
                                (cur-ph (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
                                (clips (egaf-untracked (egaf-get app :clips)))
                                (mapped (reel-model-output-to-source clips cur-ph))
                                (aclip (cdr mapped)))
                           (when (and aclip (>= msec 0.0)
                                      (equal (plist-get aclip :file) mfile))
                             (let* ((cs (float (or (plist-get aclip :start) 0.0)))
                                    (ss (float (or (plist-get aclip :src-start) 0.0)))
                                    (spd (max 0.25 (float (or (plist-get aclip :speed) 1.0))))
                                    (hw-ph (+ cs (/ (- msec ss) spd))))
                               (when (and (> (abs (- hw-ph cur-ph)) 0.045)
                                          (< (abs (- hw-ph cur-ph)) 1.5))
                                 (egaf-set app :playhead hw-ph)))))))
                      ("record_tick"
                       (egaf-set app :record-elapsed
                                 (float (or (plist-get msg :elapsed) 0.0))))))))))
        (puthash app w reel-model--workers)
        w)))

(defun reel-model-stop-worker (app)
  "Cancel exact-frame timer, quit `mpv', and stop `reel-worker' on APP."
  (when-let* ((tm (gethash app reel-model--exact-timers)))
    (remhash app reel-model--exact-timers)
    (when (timerp tm) (ignore-errors (cancel-timer tm))))
  (when-let* ((w (gethash app reel-model--workers)))
    (remhash app reel-model--workers)
    (ignore-errors (egaf-worker-call w "player_quit" nil #'ignore :timeout 1.0))
    (egaf-worker-stop w)))

(defun reel-model-sync-monitor (app)
  "Synchronize headless `mpv' audio monitor with APP's live playhead & clip."
  (when (and app (egaf-live-p app) (not (egaf-headless-p app)))
    (egaf-untracked
      (let* ((playing (egaf-get app :playing))
             (muted (egaf-get app :monitor-muted))
             (clips (egaf-get app :clips))
             (assets (egaf-get app :assets))
             (ph (float (or (egaf-get app :playhead) 0.0)))
             (mapped (reel-model-output-to-source clips ph))
             (src-sec (car mapped))
             (clip (cdr mapped))
             (asset (and clip (reel-model-clip-asset assets clip (egaf-get app :source-file))))
             (file (or (and clip (plist-get clip :file))
                       (and asset (plist-get asset :file))
                       (egaf-get app :source-file)
                       ""))
             (has-aud (and asset (plist-get asset :has-audio)))
             (spd (* (float (or (and clip (plist-get clip :speed)) 1.0))
                     (float (or (egaf-get app :shuttle-rate) 1.0))))
             (vol (float (or (and clip (plist-get clip :volume)) 1.0)))
             (w (reel-model-ensure-worker app)))
        (egaf-worker-call
         w "player_sync"
         (list :playing (if (and playing (not muted) has-aud
                                 (not (string-empty-p file)))
                            t
                          :false)
               :muted (if muted t :false)
               :file file
               :sec src-sec
               :speed (max 0.25 (abs spd))
               :volume vol
               :voice_boost (if (egaf-get app :voice-boost) t :false))
         #'ignore
         :timeout 2.5)))))

(defun reel-model-schedule-exact-frame (app &optional fast-scrub)
  "Debounce a crisp `1280px' (or `768px' FAST-SCRUB) VideoToolbox frame decode."
  (when (and app (egaf-live-p app) (not (egaf-headless-p app)))
    (when-let* ((old (gethash app reel-model--exact-timers)))
      (when (timerp old) (ignore-errors (cancel-timer old))))
    (when (or fast-scrub (not (egaf-untracked (egaf-get app :playing))))
      (puthash
       app
       (run-at-time
        (if fast-scrub 0.015 0.045) nil
        (lambda (a scrub-p)
          (remhash a reel-model--exact-timers)
          (when (and (egaf-live-p a)
                     (or scrub-p (not (egaf-untracked (egaf-get a :playing)))))
            (egaf-untracked
              (let* ((ph (float (or (egaf-get a :playhead) 0.0)))
                     (lut (or (egaf-get a :lut-file) ""))
                     (mapped (reel-model-output-to-source (egaf-get a :clips) ph))
                     (src-sec (car mapped))
                     (clip (cdr mapped))
                     (asset (and clip (reel-model-clip-asset
                                       (egaf-get a :assets) clip
                                       (egaf-get a :source-file))))
                     (file (or (and clip (plist-get clip :file))
                               (and asset (plist-get asset :file))
                               (egaf-get a :source-file)
                               "")))
                (when (and (stringp file) (not (string-empty-p file))
                           (file-exists-p file))
                  (egaf-worker-call
                   (reel-model-ensure-worker a)
                   "extract_frame"
                   (list :file file
                         :sec src-sec
                         :width (if scrub-p 768 1280)
                         :exact (if scrub-p :false t)
                         :lut_file lut)
                   (lambda (res)
                     (when (and (egaf-live-p a) (plist-get res :ok))
                       (let* ((d (plist-get res :data))
                              (ef (plist-get d :file)))
                         (when (and (stringp ef) (not (string-empty-p ef)))
                           (egaf-set a :exact-frame
                                     (list :file ef
                                           :sec (plist-get d :sec)
                                           :lut lut
                                           :source-file (plist-get d :source_file)))))))
                   :timeout 4.0))))))
        app fast-scrub)
       reel-model--exact-timers))))

;;;; Media Application, Multi-Asset Ingestion, SRT & Project Persistence

(defun reel-model-apply-media (app media &optional mode)
  "Ingest probed MEDIA plist into APP.
MODE may be:
- `nil' / `'replace': start fresh project around MEDIA
- `'append': add MEDIA to `:assets' bin and append as a new clip on `V1'
- `'bin-only': register MEDIA into `:assets' without modifying timeline."
  (let* ((seq-id (reel-model-next-id app "asset"))
         (primary (reel-model-normalize-asset media seq-id))
         (aid (plist-get primary :id))
         (file (plist-get primary :file))
         (dur (plist-get primary :duration))
         (title (plist-get primary :title))
         (broll-raw (plist-get media :broll))
         (broll (and broll-raw
                     (reel-model-normalize-asset
                      broll-raw (reel-model-next-id app "asset"))))
         (demo-bgm (plist-get media :demo_bgm))
         (is-demo-media (string-search "reel-showcase" (or file ""))))
    (unless is-demo-media
      (egaf-set app :media-gen
                (1+ (or (egaf-untracked (egaf-get app :media-gen)) 0))))
    (pcase mode
      ('bin-only
       (let* ((existing (egaf-untracked (egaf-get app :assets)))
              (filtered (cl-remove-if
                         (lambda (a) (equal (plist-get a :file) file))
                         existing)))
         (egaf-set app :assets (append filtered (list primary)))
         aid))
      ('append
       (let* ((existing (egaf-untracked (egaf-get app :assets)))
              (found (reel-model-find-asset existing file))
              (use-asset (or found primary)))
         (unless found
           (egaf-set app :assets (append existing (list primary))))
         (reel-model-append-asset-to-timeline app (plist-get use-asset :id) 'fade)))
      (_
       (let* ((is-demo (string-search "reel-showcase" (or file "")))
              (prior-real
               (unless is-demo
                 (cl-remove-if
                  (lambda (a)
                    (let ((af (or (plist-get a :file) "")))
                      (or (string-empty-p af)
                          (equal af file)
                          (string-search "reel-showcase" af)
                          (string-search "reel-broll" af))))
                  (egaf-untracked (egaf-get app :assets)))))
              (assets-list (append (if broll (list primary broll) (list primary))
                                   prior-real))
              (defaults (reel-model-default-demo-tracks dur aid file))
              (init-clips
               (if is-demo
                   (plist-get defaults :clips)
                 (list (list :id 'clip-1 :asset-id aid :file file :label title
                             :src-start 0.0 :src-end dur
                             :speed 1.0 :volume 1.0
                             :transition 'none :transition-dur 0.38
                             :fade-in 0.0 :fade-out 0.0 :freeze-tail 0.0
                             :muted nil))))
              (laid (reel-model-layout-clips init-clips))
              (comp (reel-model-composite-waveform
                     assets-list (car laid) (cdr laid) 128
                     (plist-get primary :waveform))))
         (egaf-batch
           (egaf-set app :assets assets-list)
           (egaf-set app :source-file file)
           (egaf-set app :title title)
           (egaf-set app :src-width (plist-get primary :width))
           (egaf-set app :src-height (plist-get primary :height))
           (egaf-set app :src-fps (plist-get primary :fps))
           (egaf-set app :src-duration dur)
           (egaf-set app :has-audio (plist-get primary :has-audio))
           (egaf-set app :frames (plist-get primary :frames))
           (egaf-set app :waveform (plist-get primary :waveform))
           (egaf-set app :silences (plist-get primary :silences))
           (egaf-set app :clips (car laid))
           (egaf-set app :out-duration (cdr laid))
           (egaf-set app :out-waveform (car comp))
           (egaf-set app :out-silences (cdr comp))
           (egaf-set app :exact-frame nil)
           (egaf-set app :in-point nil)
           (egaf-set app :out-point nil)
           (egaf-set app :playhead (min 1.4 (* 0.25 (cdr laid))))
           (egaf-set app :selected-kind 'stage)
           (egaf-set app :selected-id nil)
           (when (and is-demo demo-bgm (plist-get demo-bgm :file))
             (egaf-set app :bgm-file (plist-get demo-bgm :file))
             (egaf-set app :bgm-title (or (plist-get demo-bgm :title) "Ambient Pad")))
           (if is-demo
               (progn
                 (egaf-set app :zooms (plist-get defaults :zooms))
                 (egaf-set app :captions (plist-get defaults :captions))
                 (egaf-set app :keys-hud (plist-get defaults :keys-hud))
                 (egaf-set app :annotations (plist-get defaults :annotations))
                 (egaf-set app :markers (plist-get defaults :markers)))
             (egaf-set app :zooms nil)
             (egaf-set app :captions nil)
             (egaf-set app :keys-hud nil)
             (egaf-set app :annotations nil)
             (egaf-set app :markers
                       (list (list :id 'ch-1 :sec 0.0 :label title))))
           (egaf-set app :cover-title title)
           (egaf-set app :intro-title title)
           (egaf-set app :undo-stack nil)
           (egaf-set app :redo-stack nil))
         ;; Auto-load sidecar `.srt`/`.vtt` if present alongside real imported media!
         (let ((sidecar (plist-get primary :sidecar-subtitle)))
           (when (and (not is-demo) (stringp sidecar) (not (string-empty-p sidecar)))
             (reel-model-import-subtitles app sidecar)))
         (reel-model-schedule-exact-frame app)
         aid)))))

(defun reel-model-import-bgm (app audio-file)
  "Probe and attach background music AUDIO-FILE to APP's audio master bus."
  (let ((abs (expand-file-name audio-file))
        (w (reel-model-ensure-worker app)))
    (egaf-worker-call
     w "probe_audio" (list :file abs)
     (lambda (res)
       (when (egaf-live-p app)
         (if (not (plist-get res :ok))
             (egaf-ui-notify
              app (format "配乐加载失败: %s" (or (plist-get res :error) ""))
              :variant 'danger)
           (let ((d (plist-get res :data)))
             (reel-model-push-undo app)
             (egaf-batch
               (egaf-set app :bgm-file (plist-get d :file))
               (egaf-set app :bgm-title (or (plist-get d :title)
                                            (file-name-base abs)))
               (egaf-set app :bgm-waveform (vconcat (plist-get d :waveform))))
             (egaf-ui-notify
              app (format "已挂载配乐「%s」（自动启用人声侧链闪避）"
                          (file-name-nondirectory abs))
              :variant 'success))))))))

(defun reel-model-use-builtin-bgm (app)
  "Generate/attach built-in royalty-free instrumental ambient BGM on APP."
  (let ((w (reel-model-ensure-worker app)))
    (egaf-worker-call
     w "ensure_demo_bgm" nil
     (lambda (res)
       (when (and (egaf-live-p app) (plist-get res :ok))
         (let ((d (plist-get res :data)))
           (reel-model-push-undo app)
           (egaf-batch
             (egaf-set app :bgm-file (plist-get d :file))
             (egaf-set app :bgm-title "Studio Ambient Cmaj9")
             (egaf-set app :bgm-waveform (vconcat (plist-get d :waveform))))
           (egaf-ui-notify app "已启用内置无版权纯器乐环境配乐" :variant 'success)))))))

(defun reel-model-import-subtitles (app sub-file)
  "Import external `.srt' or `.vtt' SUB-FILE into APP's `:captions' track."
  (let ((abs (expand-file-name sub-file))
        (w (reel-model-ensure-worker app)))
    (egaf-worker-call
     w "parse_subtitles" (list :file abs)
     (lambda (res)
       (when (egaf-live-p app)
         (if (not (plist-get res :ok))
             (egaf-ui-notify
              app (format "字幕解析失败: %s" (or (plist-get res :error) ""))
              :variant 'danger)
           (let* ((raw (plist-get (plist-get res :data) :captions))
                  (dur (float (or (egaf-untracked (egaf-get app :out-duration)) 9999.0)))
                  (caps
                   (cl-loop
                    for c in raw
                    for s = (float (or (plist-get c :start) 0.0))
                    for e = (min dur (float (or (plist-get c :end) (+ s 2.0))))
                    when (> e (+ s 0.08))
                    collect (list :id (reel-model-next-id app "cap")
                                  :start (reel-model--round2 s)
                                  :end (reel-model--round2 e)
                                  :primary (or (plist-get c :primary) "")
                                  :secondary (or (plist-get c :secondary) "")))))
             (when caps
               (reel-model-push-undo app)
               (egaf-set app :captions caps)
               (egaf-ui-notify
                app (format "已导入 %d 条字幕 (%s)"
                            (length caps) (file-name-nondirectory abs))
                :variant 'success)))))))))

(defun reel-model-export-subtitles (app &optional out-file)
  "Export APP's bilingual `:captions' track to standalone UTF-8 `.srt' file."
  (let* ((dir (expand-file-name (or (bound-and-true-p reel-export-dir) "~/Movies/Reel")))
         (title (replace-regexp-in-string
                 "[^[:alnum:]\u4e00-\u9fa5._-]+" "-"
                 (or (egaf-untracked (egaf-get app :title)) "reel")))
         (dest (or out-file (expand-file-name (concat title ".srt") dir)))
         (caps (mapcar (lambda (c)
                         (list :start (plist-get c :start)
                               :end (plist-get c :end)
                               :primary (or (plist-get c :primary) "")
                               :secondary (or (plist-get c :secondary) "")))
                       (egaf-untracked (egaf-get app :captions)))))
    (egaf-worker-call
     (reel-model-ensure-worker app)
     "write_subtitles" (list :file dest :captions caps)
     (lambda (res)
       (when (and (egaf-live-p app) (plist-get res :ok))
         (egaf-ui-notify
          app (format "已导出字幕文件: %s" (file-name-nondirectory dest))
          :variant 'success))))))

(defun reel-model-transcribe-whisper (app &optional lang)
  "Run offline `whisper-cli' word-level ASR across APP's audio-bearing clips."
  (let* ((assets (egaf-untracked (egaf-get app :assets)))
         (fallback (or (egaf-untracked (egaf-get app :source-file)) ""))
         (clips (cl-loop
                 for c in (egaf-untracked (egaf-get app :clips))
                 unless (plist-get c :muted)
                 for a = (reel-model-clip-asset assets c fallback)
                 collect (list :file (or (plist-get c :file)
                                         (and a (plist-get a :file))
                                         fallback)
                               :has_audio (if (and a (not (plist-get a :has-audio)))
                                              :false t)
                               :src_start (plist-get c :src-start)
                               :src_end (plist-get c :src-end)
                               :start (plist-get c :start)
                               :end (plist-get c :end)
                               :speed (or (plist-get c :speed) 1.0)))))
    (egaf-set app :asr-running t)
    (egaf-ui-notify app "正在调用本地 whisper.cpp (Metal GPU) 离线识别词级台词..."
                    :variant 'info)
    (egaf-worker-call
     (reel-model-ensure-worker app)
     "transcribe_timeline"
     (list :language (or lang "auto")
           :source_file fallback
           :out_duration (egaf-untracked (egaf-get app :out-duration))
           :clips clips)
     (lambda (res)
       (when (egaf-live-p app)
         (egaf-set app :asr-running nil)
         (if (not (plist-get res :ok))
             (egaf-ui-notify
              app (format "离线语音转写失败: %s" (or (plist-get res :error) ""))
              :variant 'danger :duration 4.0)
           (let* ((d (plist-get res :data))
                  (raw (plist-get d :captions))
                  (fillers (plist-get d :fillers))
                  (caps (mapcar (lambda (c)
                                  (list :id (reel-model-next-id app "cap")
                                        :start (plist-get c :start)
                                        :end (plist-get c :end)
                                        :primary (or (plist-get c :primary) "")
                                        :secondary (or (plist-get c :secondary) "")
                                        :words (plist-get c :words)))
                                raw)))
             (if (null caps)
                 (egaf-ui-notify app "当前视频轨未识别到清晰人声台词" :variant 'warning)
               (reel-model-push-undo app)
               (egaf-batch
                 (egaf-set app :captions caps)
                 (egaf-set app :detected-fillers fillers))
               (egaf-ui-notify
                app (format "离线 Whisper 识别完成: %d 句词级字幕%s"
                            (length caps)
                            (if fillers
                                (format "（检出 %d 处口癖可一键剪除）" (length fillers))
                              ""))
                :variant 'success))))))
     :timeout 240.0)))

(defun reel-model-synthesize-telemetry (app &optional telemetry-file)
  "Synthesize Auto-Zoom keyframes, Click Ripples & HUDs from cursor telemetry."
  (let* ((clips (cl-loop
                 for c in (egaf-untracked (egaf-get app :clips))
                 unless (plist-get c :muted)
                 collect (list :file (plist-get c :file)
                               :src_start (plist-get c :src-start)
                               :src_end (plist-get c :src-end)
                               :start (plist-get c :start)
                               :end (plist-get c :end)
                               :speed (or (plist-get c :speed) 1.0)))))
    (egaf-ui-notify app "正在分析光标点击遥测与界面交互热点..." :variant 'info)
    (egaf-worker-call
     (reel-model-ensure-worker app)
     "synthesize_telemetry"
     (append (when telemetry-file (list :telemetry_file (expand-file-name telemetry-file)))
             (list :source_file (or (egaf-untracked (egaf-get app :source-file)) "")
                   :out_duration (egaf-untracked (egaf-get app :out-duration))
                   :clips clips))
     (lambda (res)
       (when (egaf-live-p app)
         (if (not (plist-get res :ok))
             (egaf-ui-notify
              app (format "遥测分析失败: %s" (or (plist-get res :error) ""))
              :variant 'danger)
           (let* ((d (plist-get res :data))
                  (src-tag (equal (plist-get d :source) "telemetry_sidecar"))
                  (zooms (mapcar (lambda (z)
                                   (list :id (reel-model-next-id app "zoom")
                                         :start (plist-get z :start)
                                         :end (plist-get z :end)
                                         :scale (plist-get z :scale)
                                         :fx (plist-get z :fx)
                                         :fy (plist-get z :fy)
                                         :label (plist-get z :label)))
                                 (plist-get d :zooms)))
                  (clicks (mapcar (lambda (ck)
                                    (list :id (reel-model-next-id app "clk")
                                          :sec (plist-get ck :sec)
                                          :x (plist-get ck :x)
                                          :y (plist-get ck :y)))
                                  (plist-get d :clicks)))
                  (huds (mapcar (lambda (h)
                                  (list :id (reel-model-next-id app "hud")
                                        :start (plist-get h :start)
                                        :end (plist-get h :end)
                                        :keys (plist-get h :keys)))
                                (plist-get d :huds))))
             (reel-model-push-undo app)
             (egaf-batch
               (when zooms (egaf-set app :zooms zooms))
               (egaf-set app :clicks clicks)
               (when huds
                 (egaf-set app :keys-hud
                           (sort (append (copy-sequence (egaf-untracked (egaf-get app :keys-hud)))
                                         huds)
                                 (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))))
             (egaf-ui-notify
              app (format "已从%s生成 %d 段跟随运镜与 %d 处点击波纹"
                          (if src-tag "录屏旁路遥测" "画面交互热点")
                          (length zooms) (length clicks))
              :variant 'success)))))
     :timeout 60.0)))

(defun reel-model-refresh-scopes (app)
  "Compute real 32-bin RGB frame histogram & EBU R128 LUFS loudness on APP."
  (when (and app (egaf-live-p app))
    (egaf-untracked
      (let* ((ph (float (or (egaf-get app :playhead) 0.0)))
             (clips (egaf-get app :clips))
             (assets (egaf-get app :assets))
             (mapped (reel-model-output-to-source clips ph))
             (src-sec (car mapped))
             (clip (cdr mapped))
             (asset (and clip (reel-model-clip-asset assets clip (egaf-get app :source-file))))
             (file (or (and clip (plist-get clip :file))
                       (and asset (plist-get asset :file))
                       (egaf-get app :source-file) ""))
             (exact (egaf-get app :exact-frame))
             (ff (and (consp exact) (plist-get exact :file))))
        (egaf-worker-call
         (reel-model-ensure-worker app)
         "analyze_scopes"
         (list :file file
               :frame_file (or ff "")
               :sec src-sec
               :lut_file (or (egaf-get app :lut-file) "")
               :has_audio (if (and asset (plist-get asset :has-audio)) t :false)
               :src_start (or (and clip (plist-get clip :src-start)) 0.0)
               :src_end (or (and clip (plist-get clip :src-end)) 15.0))
         (lambda (res)
           (when (and (egaf-live-p app) (plist-get res :ok))
             (let ((d (plist-get res :data)))
               (egaf-batch
                 (egaf-set app :scopes-rgb (plist-get d :rgb))
                 (egaf-set app :scopes-loudness (plist-get d :loudness))
                 (when-let* ((luts (plist-get d :builtin_luts)))
                   (egaf-set app :builtin-luts luts))))))
         :timeout 25.0)))))

(defun reel-model-apply-lut (app lut-file &optional lut-title)
  "Apply `.cube' 3D LUT file LUT-FILE (or empty string to clear) on APP."
  (let ((clean (if (and (stringp lut-file) (not (string-empty-p lut-file)))
                   (expand-file-name lut-file)
                 "")))
    (reel-model-push-undo app)
    (egaf-batch
      (egaf-set app :lut-file clean)
      (egaf-set app :lut-title
                (if (string-empty-p clean)
                    ""
                  (or lut-title (file-name-base clean))))
      (egaf-set app :exact-frame nil))
    (reel-model-schedule-exact-frame app)
    (reel-model-refresh-scopes app)
    (egaf-ui-notify
     app (if (string-empty-p clean)
             "已卸载 3D LUT，恢复基础调色"
           (format "已挂载 3D LUT「%s」并刷新实时示波器"
                   (or lut-title (file-name-nondirectory clean))))
     :variant 'success)))

(defun reel-model-auto-captions (app)
  "Auto-populate `:captions' from sidecar SRT or timeline clip rhythm."
  (let* ((clips (mapcar (lambda (c)
                          (list :start (plist-get c :start)
                                :end (plist-get c :end)
                                :label (plist-get c :label)))
                        (cl-remove-if (lambda (c) (plist-get c :muted))
                                      (egaf-untracked (egaf-get app :clips)))))
         (payload (list :source_file (or (egaf-untracked (egaf-get app :source-file)) "")
                        :title (or (egaf-untracked (egaf-get app :title)) "Reel")
                        :out_duration (egaf-untracked (egaf-get app :out-duration))
                        :clips clips)))
    (egaf-worker-call
     (reel-model-ensure-worker app)
     "auto_captions" payload
     (lambda (res)
       (when (and (egaf-live-p app) (plist-get res :ok))
         (let* ((d (plist-get res :data))
                (raw (plist-get d :captions))
                (caps (mapcar (lambda (c)
                                (list :id (reel-model-next-id app "cap")
                                      :start (plist-get c :start)
                                      :end (plist-get c :end)
                                      :primary (or (plist-get c :primary) "")
                                      :secondary (or (plist-get c :secondary) "")))
                              raw)))
           (when caps
             (reel-model-push-undo app)
             (egaf-set app :captions caps)
             (egaf-ui-notify
              app (format "已智能生成 %d 条时间轴对齐字幕" (length caps))
              :variant 'success))))))))

(defun reel-model-save-project (app &optional explicit-file silent)
  "Atomically save APP's complete non-destructive NLE project to `.reel.json'."
  (let* ((title (or (egaf-untracked (egaf-get app :title)) "Reel Project"))
         (proj (list :title title
                     :source_file (egaf-untracked (egaf-get app :source-file))
                     :out_duration (egaf-untracked (egaf-get app :out-duration))
                     :assets (mapcar (lambda (a)
                                       (list :id (symbol-name (plist-get a :id))
                                             :file (plist-get a :file)
                                             :title (plist-get a :title)))
                                     (egaf-untracked (egaf-get app :assets)))
                     :clips (mapcar (lambda (c)
                                      (list :id (symbol-name (plist-get c :id))
                                            :asset_id (symbol-name (or (plist-get c :asset-id) 'asset-1))
                                            :file (plist-get c :file)
                                            :label (plist-get c :label)
                                            :src_start (plist-get c :src-start)
                                            :src_end (plist-get c :src-end)
                                            :speed (plist-get c :speed)
                                            :volume (plist-get c :volume)
                                            :fade_in (or (plist-get c :fade-in) 0.0)
                                            :fade_out (or (plist-get c :fade-out) 0.0)
                                            :freeze_tail (or (plist-get c :freeze-tail) 0.0)
                                            :transition (symbol-name (or (plist-get c :transition) 'none))
                                            :transition_dur (or (plist-get c :transition-dur) 0.38)
                                            :muted (if (plist-get c :muted) t :false)))
                                    (egaf-untracked (egaf-get app :clips)))
                     :zooms (egaf-untracked (egaf-get app :zooms))
                     :captions (egaf-untracked (egaf-get app :captions))
                     :keys_hud (egaf-untracked (egaf-get app :keys-hud))
                     :annotations (egaf-untracked (egaf-get app :annotations))
                     :markers (egaf-untracked (egaf-get app :markers))
                     :wallpaper (symbol-name (egaf-untracked (egaf-get app :wallpaper 'obsidian)))
                     :aspect (symbol-name (egaf-untracked (egaf-get app :aspect 'widescreen)))
                     :color_preset (symbol-name (egaf-untracked (egaf-get app :color-preset 'neutral)))
                     :bgm_file (or (egaf-untracked (egaf-get app :bgm-file)) "")
                     :bgm_volume (or (egaf-untracked (egaf-get app :bgm-volume)) 0.22))))
    (egaf-worker-call
     (reel-model-ensure-worker app)
     "save_project"
     (append (when explicit-file (list :file (expand-file-name explicit-file)))
             (list :title title :project proj))
     (lambda (res)
       (when (and (egaf-live-p app) (plist-get res :ok))
         (let ((saved (plist-get (plist-get res :data) :file)))
           (egaf-set app :project-file saved)
           (unless silent
             (egaf-ui-notify
              app (format "工程已保存: %s" (file-name-nondirectory saved))
              :variant 'success))))))))

;;;; Export Payload Serializer & Multi-Target Render Trigger

(defun reel-model-build-export-payload (app &optional extra-plist)
  "Serialize APP's multi-asset NLE project state for `reel-worker.mjs'."
  (egaf-untracked
    (let* ((wp-id (egaf-get app :wallpaper 'obsidian))
           (wp (reel-model-wallpaper-entry wp-id))
           (assets (egaf-get app :assets))
           (fallback-src (or (egaf-get app :source-file) ""))
           (laid-clips (car (reel-model-layout-clips (egaf-get app :clips))))
           (clips-json
            (cl-loop for c in laid-clips
                     unless (plist-get c :muted)
                     for asset = (reel-model-clip-asset assets c fallback-src)
                     collect (list :file (or (plist-get c :file)
                                             (and asset (plist-get asset :file))
                                             fallback-src)
                                   :label (or (plist-get c :label) "Clip")
                                   :src_start (plist-get c :src-start)
                                   :src_end (plist-get c :src-end)
                                   :speed (or (plist-get c :speed) 1.0)
                                   :volume (or (plist-get c :volume) 1.0)
                                   :fade_in (or (plist-get c :fade-in) 0.0)
                                   :fade_out (or (plist-get c :fade-out) 0.0)
                                   :freeze_tail (or (plist-get c :freeze-tail) 0.0)
                                   :transition (symbol-name (or (plist-get c :transition) 'none))
                                   :transition_dur (or (plist-get c :transition-dur) 0.38))))
           (zooms-json
            (mapcar (lambda (z)
                      (list :start (plist-get z :start)
                            :end (plist-get z :end)
                            :scale (plist-get z :scale)
                            :fx (plist-get z :fx)
                            :fy (plist-get z :fy)))
                    (egaf-get app :zooms)))
           (caps-json
            (mapcar (lambda (c)
                      (list :start (plist-get c :start)
                            :end (plist-get c :end)
                            :primary (or (plist-get c :primary) "")
                            :secondary (or (plist-get c :secondary) "")))
                    (egaf-get app :captions)))
           (hud-json
            (mapcar (lambda (k)
                      (list :start (plist-get k :start)
                            :end (plist-get k :end)
                            :keys (or (plist-get k :keys) "")))
                    (egaf-get app :keys-hud)))
           (ann-json
            (mapcar (lambda (a)
                      (list :kind (symbol-name (or (plist-get a :kind) 'spotlight))
                            :start (plist-get a :start)
                            :end (plist-get a :end)
                            :x (or (plist-get a :x) 0.25)
                            :y (or (plist-get a :y) 0.25)
                            :w (or (plist-get a :w) 0.4)
                            :h (or (plist-get a :h) 0.3)
                            :color (or (plist-get a :color) "#60a5fa")
                            :label (or (plist-get a :label) "")))
                    (egaf-get app :annotations)))
           (mk-json
            (mapcar (lambda (m)
                      (list :sec (or (plist-get m :sec) 0.0)
                            :label (or (plist-get m :label) "")))
                    (egaf-get app :markers)))
           ;; Map playhead to active clip's source file + timestamp for cover/snapshot
           (ph (float (or (egaf-get app :playhead) 0.0)))
           (mapped (reel-model-output-to-source laid-clips ph))
           (active-c (cdr mapped))
           (active-a (and active-c (reel-model-clip-asset assets active-c fallback-src)))
           (hero-file (or (and active-c (plist-get active-c :file))
                          (and active-a (plist-get active-a :file))
                          fallback-src))
           (base
            (list :source_file hero-file
                  :video_file (or (egaf-get app :last-mp4) hero-file)
                  :title (or (egaf-get app :title) "reel-export")
                  :export_dir (expand-file-name
                               (or (bound-and-true-p reel-export-dir)
                                   "~/Movies/Reel"))
                  :aspect (reel-model-aspect-string (egaf-get app :aspect 'widescreen))
                  :resolution (symbol-name (egaf-get app :export-res '1080p))
                  :codec (symbol-name (egaf-get app :export-codec 'h264))
                  :fps (or (egaf-get app :export-fps) 60)
                  :wallpaper_id (symbol-name wp-id)
                  :wallpaper_c1 (nth 3 wp)
                  :wallpaper_c2 (nth 4 wp)
                  :padding (or (egaf-get app :padding) 44.0)
                  :radius (or (egaf-get app :radius) 14.0)
                  :shadow (symbol-name (egaf-get app :shadow 'floating))
                  :window_bar (if (egaf-get app :window-bar) t :false)
                  :smart_reframe (if (egaf-get app :smart-reframe t) t :false)
                  :lut_file (or (egaf-get app :lut-file) "")
                  :color_grade (list :preset (symbol-name (egaf-get app :color-preset 'neutral))
                                     :brightness (or (egaf-get app :brightness) 0.0)
                                     :contrast (or (egaf-get app :contrast) 1.0)
                                     :saturation (or (egaf-get app :saturation) 1.0)
                                     :sharpness (or (egaf-get app :sharpness) 0.0))
                  :caption_style (symbol-name (egaf-get app :caption-style 'glass))
                  :bilingual (if (egaf-get app :bilingual t) t :false)
                  :bgm_file (or (egaf-get app :bgm-file) "")
                  :bgm_volume (or (egaf-get app :bgm-volume) 0.22)
                  :bgm_ducking (if (egaf-get app :bgm-ducking t) t :false)
                  :voice_boost (if (egaf-get app :voice-boost) t :false)
                  :loudnorm (if (egaf-get app :loudnorm t) t :false)
                  :intro_enabled (if (egaf-get app :intro-enabled) t :false)
                  :intro_eyebrow (or (egaf-get app :cover-badge) "EMACS GFX · REEL")
                  :intro_title (or (egaf-get app :intro-title) (egaf-get app :title) "Reel")
                  :intro_subtitle (or (egaf-get app :intro-subtitle)
                                      (egaf-get app :cover-subtitle) "")
                  :intro_duration (or (egaf-get app :intro-duration) 2.6)
                  :outro_enabled (if (egaf-get app :outro-enabled) t :false)
                  :outro_headline (or (egaf-get app :outro-headline)
                                      "Build & Edit Studio Demos in Emacs")
                  :outro_cmd (or (egaf-get app :outro-cmd) "M-x reel")
                  :outro_duration (or (egaf-get app :outro-duration) 3.0)
                  :chapter_pill_enabled (if (egaf-get app :chapter-pill-enabled t) t :false)
                  :in_point (egaf-get app :in-point)
                  :out_point (egaf-get app :out-point)
                  :copy_clipboard (if (egaf-get app :copy-on-export) t :false)
                  :at_sec (if (memq (plist-get extra-plist :target-kind) '(cover))
                              (car mapped)
                            ph)
                  :cover_style (symbol-name (egaf-get app :cover-style 'editorial))
                  :cover_title (or (egaf-get app :cover-title) "Reel Product Demo")
                  :cover_subtitle (or (egaf-get app :cover-subtitle)
                                      "60 FPS GPU Auto-Zoom & Multi-Track NLE")
                  :cover_badge (or (egaf-get app :cover-badge) "EMACS GFX · REEL")
                  :clips clips-json
                  :zooms zooms-json
                  :captions caps-json
                  :keys_hud hud-json
                  :annotations ann-json
                  :markers mk-json
                  :clicks (mapcar (lambda (ck)
                                    (list :sec (plist-get ck :sec)
                                          :x (plist-get ck :x)
                                          :y (plist-get ck :y)))
                                  (egaf-get app :clicks))))
           (merged (copy-sequence base))
           (ep extra-plist))
      (while ep
        (setq merged (plist-put merged (car ep) (cadr ep))
              ep (cddr ep)))
      merged)))

(defun reel-model-trigger-export (app kind &optional on-done extra-plist)
  "Run async export KIND (`mp4', `proxy', `gif', `snapshot', `cover', `qa')."
  (if (egaf-untracked (egaf-get app :exporting))
      (egaf-ui-notify app "当前已有渲染导出任务正在运行" :variant 'warning)
    (let* ((op (pcase kind
                 ('proxy "export_proxy")
                 ('gif "export_gif")
                 ('snapshot "export_snapshot")
                 ('cover "export_cover")
                 ('qa-sheet "export_qa_sheet")
                 (_ "export_video")))
           (payload (reel-model-build-export-payload
                     app (append (list :target-kind kind) extra-plist)))
           (worker (reel-model-ensure-worker app)))
      (egaf-batch
        (egaf-set app :exporting kind)
        (egaf-set app :export-progress 0.05)
        (egaf-set app :export-stage (format "rendering_%s" kind)))
      (egaf-worker-call
       worker op payload
       (lambda (res)
         (when (egaf-live-p app)
           (if (not (plist-get res :ok))
               (progn
                 (egaf-batch
                   (egaf-set app :exporting nil)
                   (egaf-set app :export-progress 0.0)
                   (egaf-set app :export-stage ""))
                 (egaf-ui-notify
                  app (format "导出失败: %s" (or (plist-get res :error) "未知错误"))
                  :variant 'danger :duration 4.0))
             (let* ((data (plist-get res :data))
                    (file (or (plist-get data :file)
                              (plist-get (car-safe (plist-get data :covers)) :file)))
                    (copied (not (memq (plist-get data :copied) '(nil :false))))
                    (hist (egaf-untracked (egaf-get app :exports))))
               (egaf-batch
                 (egaf-set app :exporting nil)
                 (egaf-set app :export-progress 1.0)
                 (egaf-set app :last-export file)
                 (when (memq kind '(mp4 proxy))
                   (egaf-set app :last-mp4 file))
                 (egaf-set app :exports
                           (seq-take (cons (append (list :kind kind) data) hist) 30)))
               (egaf-ui-notify
                app
                (format "%s 导出完成%s: %s"
                        (upcase (symbol-name kind))
                        (if copied "（已复制至剪贴板）" "")
                        (file-name-nondirectory (or file "")))
                :variant 'success :duration 3.6)
               (when (functionp on-done)
                 (funcall on-done data))))))
       :timeout 360.0))))

(defun reel-model-run-batch-queue (app &optional on-done)
  "Execute checked multi-platform render queue targets sequentially on APP."
  (if (egaf-untracked (egaf-get app :exporting))
      (egaf-ui-notify app "当前已有渲染任务正在运行" :variant 'warning)
    (let* ((qmap (egaf-untracked (egaf-get app :queue-targets)))
           (base-title (or (egaf-untracked (egaf-get app :title)) "Reel"))
           (jobs nil))
      (when (alist-get 'master-16x9 qmap t)
        (push (list :id "master-16x9" :kind "mp4" :label "16:9 横屏大师母带"
                    :overrides (list :aspect "16:9"
                                     :title (concat base-title "-16x9")))
              jobs))
      (when (alist-get 'shorts-9x16 qmap t)
        (push (list :id "shorts-9x16" :kind "mp4" :label "9:16 竖版智能重构图"
                    :overrides (list :aspect "9:16"
                                     :smart_reframe t
                                     :padding 20.0
                                     :title (concat base-title "-9x16-Shorts")))
              jobs))
      (when (alist-get 'covers qmap t)
        (push (list :id "covers" :kind "cover" :label "16:9+4:3 双尺寸封面"
                    :overrides (list :title base-title))
              jobs))
      (when (alist-get 'gif qmap t)
        (push (list :id "gif" :kind "gif" :label "GitHub 自适应预算 GIF"
                    :overrides (list :aspect "16:9"
                                     :title (concat base-title "-Demo")))
              jobs))
      (when (alist-get 'qa-sheet qmap t)
        (push (list :id "qa-sheet" :kind "qa-sheet" :label "3x3 九宫格分镜质检表"
                    :overrides (list :title base-title))
              jobs))
      (setq jobs (nreverse jobs))
      (if (null jobs)
          (egaf-ui-notify app "请至少勾选 1 项批量交付目标" :variant 'warning)
        (let ((base (reel-model-build-export-payload app))
              (worker (reel-model-ensure-worker app)))
          (egaf-batch
            (egaf-set app :exporting 'queue)
            (egaf-set app :export-progress 0.04)
            (egaf-set app :queue-status (format "准备队列 (%d 项)..." (length jobs))))
          (egaf-worker-call
           worker "batch_export"
           (list :base base :jobs jobs)
           (lambda (res)
             (when (egaf-live-p app)
               (if (not (plist-get res :ok))
                   (progn
                     (egaf-batch
                       (egaf-set app :exporting nil)
                       (egaf-set app :export-progress 0.0)
                       (egaf-set app :queue-status ""))
                     (egaf-ui-notify
                      app (format "批量队列失败: %s" (or (plist-get res :error) ""))
                      :variant 'danger :duration 4.0))
                 (let* ((d (plist-get res :data))
                        (items (plist-get d :items))
                        (hist (egaf-untracked (egaf-get app :exports)))
                        (new-hist hist)
                        (last-f nil))
                   (dolist (it items)
                     (let ((f (plist-get it :file))
                           (k (intern (or (plist-get it :kind) "mp4")))
                           (it-data (plist-get it :data)))
                       (when (and (stringp f) (not (string-empty-p f)))
                         (setq last-f f))
                       (setq new-hist
                             (cons (append (list :kind k)
                                           (if (consp it-data) it-data (list :file f)))
                                   new-hist))))
                   (egaf-batch
                     (egaf-set app :exporting nil)
                     (egaf-set app :export-progress 1.0)
                     (egaf-set app :queue-status
                               (format "已完成全部 %d 项交付" (length items)))
                     (when last-f (egaf-set app :last-export last-f))
                     (egaf-set app :exports (seq-take new-hist 30)))
                   (egaf-ui-notify
                    app (format "批量交付矩阵完成（共 %d 套产物）" (length items))
                    :variant 'success :duration 4.0)
                   (when (functionp on-done)
                     (funcall on-done d))))))
           :timeout 600.0))))))

(provide 'reel-model)
;;; reel-model.el ends here
