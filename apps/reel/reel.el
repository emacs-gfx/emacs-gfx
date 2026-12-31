;;; reel.el --- Industrial GPU screen packager, Auto-Zoom & multi-track NLE -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.3.0
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Keywords: multimedia, video, tools, gui, graphics
;; Package-Requires: ((emacs "29.1") (egfx "0.2.33") (egaf "0.1.27"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Reel: an industrial-grade 60 FPS GPU screen-recording packager, smooth
;; Auto-Zoom camera composer, and multi-track non-linear video editor for
;; GNU Emacs 29.1+.
;;
;; Combines a 3-zone NLE stage (multi-asset Media Pool, WYSIWYG 60 FPS GPU
;; monitor with Color Grading, Spotlight/Callout/Privacy-Redact overlays,
;; Keynote Intro/Outro motion cards, chapter pills, keystroke HUDs, and
;; styled bilingual subtitles) with ripple-locked multi-clip `xfade' editing,
;; direct-manipulation 6-track `egaf-ui-timeline' dragging, `mpv' synced audio
;; monitoring, EBU R128 `-16 LUFS' + BGM sidechain voice ducking, hardware
;; VideoToolbox MP4 / 540p Proxy / budget GIF / dual-style 16:9 + 4:3 covers /
;; 3x3 Storyboard QA sheet rendering, and `C-x C-q' `egaf-dom' editing.
;;
;; Public API
;;
;; Load this package with (require 'reel).  Only the interfaces listed below
;; are supported for external consumers.
;;
;; Variable: reel-default-theme
;; Default visual appearance (`emacs' host OKLCH theme, `dark', or `light').
;;
;; Variable: reel-font-preset
;; Default CJK x Latin typography preset (`system', `wenkai', `sarasa', etc.).
;;
;; Variable: reel-bin-width
;; Left media & FX bin width spec (`auto' default, resolved via `egaf-resolve-dim').
;;
;; Variable: reel-inspector-width
;; Right property inspector width spec (`auto' default, resolved via `egaf-resolve-dim').
;;
;; Variable: reel-sidebar-width
;; Docked `reel-sidebar' width spec (`auto' default, resolved via `egaf-resolve-dim').
;;
;; Variable: reel-state-dir
;; Local directory storing `reel' preferences, `.reel.json' projects, and IPC state.
;;
;; Variable: reel-export-dir
;; Default output directory for rendered MP4, GIF, snapshot, cover, and QA files.
;;
;; Variable: reel-node-program
;; Node.js 18+ executable name or path running `scripts/reel-worker.mjs'.
;;
;; Variable: reel-map
;; User-customizable sparse keymap for `reel' buffers.
;;
;; Function: reel ()
;; Open the graphical Reel screen-packaging and multi-track NLE workstation.
;;;###autoload (autoload 'reel "reel" nil t)
;;
;; Function: reel-sidebar ()
;; Toggle the compact docked Reel capture and quick-export sidebar.
;;;###autoload (autoload 'reel-sidebar "reel" nil t)
;;
;; Function: reel-dispatch ()
;; Open the centered EGAF GPU command and shortcut help panel for `reel'.
;;;###autoload (autoload 'reel-dispatch "reel" nil t)
;;
;; Function: reel-quick-jump ()
;; Open the centered GPU Omnibox jumping across clips, chapters, and captions.
;;;###autoload (autoload 'reel-quick-jump "reel" nil t)
;;
;; Function: reel-import-file (file &optional app mode)
;; Probe and import local video FILE into `reel' (`replace', `append', or `bin-only').
;;;###autoload (autoload 'reel-import-file "reel" nil t)
;;
;; Function: reel-append-file (file &optional app)
;; Probe local video FILE and append it onto `reel''s `V1' timeline with crossfade.
;;;###autoload (autoload 'reel-append-file "reel" nil t)
;;
;; Function: reel-prompt-import (&optional app mode)
;; Prompt for a local MP4/MOV/MKV/WEBM video file and import it into `reel'.
;;;###autoload (autoload 'reel-prompt-import "reel" nil t)
;;
;; Function: reel-prompt-import-bgm (&optional app)
;; Prompt for a local MP3/WAV/M4A/OGG music file and mount it on `reel''s BGM bus.
;;;###autoload (autoload 'reel-prompt-import-bgm "reel" nil t)
;;
;; Function: reel-prompt-import-subtitles (&optional app)
;; Prompt for an `.srt' or `.vtt' subtitle file and import it onto `C1'.
;;;###autoload (autoload 'reel-prompt-import-subtitles "reel" nil t)
;;
;; Function: reel-open-transcript-buffer (&optional app)
;; Project `reel' chapters, subtitles, and keystroke HUDs into `*Reel Transcript*'.
;;;###autoload (autoload 'reel-open-transcript-buffer "reel" nil t)
;;
;; Function: reel-save-project (&optional app)
;; Atomically save the active non-destructive NLE project to `.reel.json'.
;;;###autoload (autoload 'reel-save-project "reel" nil t)
;;
;; Function: reel-load-project-file (file &optional app)
;; Restore a saved `.reel.json' project FILE into `reel'.
;;;###autoload (autoload 'reel-load-project-file "reel" nil t)
;;
;; Function: reel-load-demo (&optional app initial-only)
;; Ensure and load the built-in multi-asset HD showcase project into `reel'.
;;;###autoload (autoload 'reel-load-demo "reel" nil t)
;;
;; Function: reel-toggle-play (&optional app)
;; Toggle live stage preview playback and `mpv' audio monitoring on `reel'.
;;;###autoload (autoload 'reel-toggle-play "reel" nil t)
;;
;; Function: reel-cycle-shuttle-rate (&optional app)
;; Cycle NLE preview shuttle rate (`1.0x' -> `1.5x' -> `2.0x' -> `1.0x').
;;;###autoload (autoload 'reel-cycle-shuttle-rate "reel" nil t)
;;
;; Function: reel-shuttle-reverse (&optional app)
;; Engage or accelerate reverse J-shuttle (`-1.0x' -> `-2.0x' -> `-4.0x').
;;;###autoload (autoload 'reel-shuttle-reverse "reel" nil t)
;;
;; Function: reel-shuttle-stop (&optional app)
;; Instant K-shuttle stop and exact `1280px' VideoToolbox frame decode.
;;;###autoload (autoload 'reel-shuttle-stop "reel" nil t)
;;
;; Function: reel-shuttle-forward (&optional app)
;; Engage or accelerate forward L-shuttle (`1.0x' -> `1.5x' -> `2.0x' -> `4.0x').
;;;###autoload (autoload 'reel-shuttle-forward "reel" nil t)
;;
;; Function: reel-transcribe-whisper (&optional app)
;; Transcribe timeline speech offline with `whisper-cli' word-level timestamps.
;;;###autoload (autoload 'reel-transcribe-whisper "reel" nil t)
;;
;; Function: reel-synthesize-telemetry (&optional app)
;; Synthesize Auto-Zoom camera, click ripples, and HUDs from cursor telemetry.
;;;###autoload (autoload 'reel-synthesize-telemetry "reel" nil t)
;;
;; Function: reel-prompt-import-lut (&optional app)
;; Prompt for a `.cube' 3D LUT file and apply live color grading & RGB scopes.
;;;###autoload (autoload 'reel-prompt-import-lut "reel" nil t)
;;
;; Function: reel-run-render-queue (&optional app)
;; Execute checked multi-platform deliverables (16:9, 9:16 Smart-Reframe, GIF, Covers, QA).
;;;###autoload (autoload 'reel-run-render-queue "reel" nil t)
;;
;; Function: reel-toggle-monitor-mute (&optional app)
;; Toggle live `mpv' audio monitor mute state on `reel'.
;;;###autoload (autoload 'reel-toggle-monitor-mute "reel" nil t)
;;
;; Function: reel-step-frame (app delta-sec)
;; Step `reel' playhead on APP by DELTA-SEC seconds, decoding exact paused frame.
;;
;; Function: reel-toggle-record (&optional app)
;; Start or stop native ScreenCaptureKit recording and import into `reel'.
;;;###autoload (autoload 'reel-toggle-record "reel" nil t)
;;
;; Function: reel-refresh-targets (&optional app)
;; Refresh available screen/window capture targets, projects, and recent media.
;;;###autoload (autoload 'reel-refresh-targets "reel" nil t)
;;
;; Function: reel-export-mp4 (&optional app)
;; Trigger hardware-accelerated 60 FPS MP4 master rendering on `reel'.
;;;###autoload (autoload 'reel-export-mp4 "reel" nil t)
;;
;; Function: reel-export-proxy (&optional app)
;; Trigger ultra-fast 540p proxy MP4 preview rendering on `reel'.
;;;###autoload (autoload 'reel-export-proxy "reel" nil t)
;;
;; Function: reel-export-gif (&optional app)
;; Trigger byte-budget adaptive palette GIF export on `reel'.
;;;###autoload (autoload 'reel-export-gif "reel" nil t)
;;
;; Function: reel-export-covers (&optional app)
;; Render both 16:9 and 4:3 HD video cover PNGs from the current playhead frame.
;;;###autoload (autoload 'reel-export-covers "reel" nil t)
;;
;; Function: reel-export-qa-sheet (&optional app)
;; Render a 3x3 timestamped Storyboard & Master QA Contact Sheet PNG.
;;;###autoload (autoload 'reel-export-qa-sheet "reel" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    (file-truename load-file-name))
                               (locate-library "reel")
                               buffer-file-name))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'cl-lib)
(require 'dired-x)
(require 'egaf)
(require 'reel-model)
(require 'reel-ui-views)
(require 'reel-ui)

(defgroup reel nil
  "Screen recording motion packager and multi-track NLE studio."
  :group 'multimedia
  :prefix "reel-")

(defcustom reel-default-theme 'emacs
  "Default visual appearance for `reel' (`emacs', `dark', or `light')."
  :type '(choice (const :tag "原生（跟随 Emacs 主题）" emacs)
                 (const :tag "深色（剪辑暗房）" dark)
                 (const :tag "浅色（纸感亮色）" light))
  :group 'reel)

(defcustom reel-font-preset 'system
  "Default CJK x Latin typography preset for `reel'."
  :type '(choice (const :tag "霞鹜文楷 (PragmataPro × 霞鹜文楷)" wenkai)
                 (const :tag "思源黑体 (Inter × 思源黑体)" source-sans)
                 (const :tag "思源宋体 (Charter × 思源宋体)" source-serif)
                 (const :tag "更纱黑体 (JetBrains Mono × 更纱黑体)" sarasa)
                 (const :tag "跟随 Emacs (同步当前 Frame 字体)" emacs)
                 (const :tag "系统原生 (SF Pro × 苹方)" system)
                 symbol
                 plist)
  :group 'reel)

(defcustom reel-bin-width 'auto
  "Width specification for the left media & FX bin (`auto' default).
Resolved via `egaf-resolve-dim' (columns, ratio, em, `(dp . N)', `(px . N)')."
  :type 'sexp
  :group 'reel)

(defcustom reel-inspector-width 'auto
  "Width specification for the right property inspector (`auto' default).
Resolved via `egaf-resolve-dim' (columns, ratio, em, `(dp . N)', `(px . N)')."
  :type 'sexp
  :group 'reel)

(defcustom reel-sidebar-width 'auto
  "Side-window width specification for `reel-sidebar' (`auto' default).
Resolved via `egaf-resolve-dim'."
  :type 'sexp
  :group 'reel)

(defcustom reel-state-dir (locate-user-emacs-file "reel")
  "Local directory storing `reel' preferences and `.reel.json' projects."
  :type 'directory
  :group 'reel)

(defcustom reel-export-dir (expand-file-name "~/Movies/Reel")
  "Default output directory for rendered MP4, GIF, snapshot, and cover files."
  :type 'directory
  :group 'reel)

(defcustom reel-node-program "node"
  "Node.js 18+ executable name or path for `scripts/reel-worker.mjs'."
  :type 'string
  :group 'reel)

(defvar-keymap reel-map
  :doc "User-customizable sparse keymap for `reel' buffers."
  "?" #'reel-dispatch)

;;;; Demand-Driven Stage Playback Clock + `mpv' Sync (`0%' CPU when paused)

(defvar reel--play-timers (make-hash-table :test #'eq :weakness 'key)
  "Active playback timer handles keyed by live `egaf-app'.")

(defvar reel--play-last-ts (make-hash-table :test #'eq :weakness 'key)
  "Last monotonic `float-time' tick per playing `egaf-app'.")

(defvar reel--play-last-clip (make-hash-table :test #'eq :weakness 'key)
  "Last active clip ID synced to `mpv' monitor during playback.")

(defun reel--stop-playback (app)
  "Cancel playback clock on APP, pause `mpv' monitor, and decode exact frame."
  (when-let* ((tm (gethash app reel--play-timers)))
    (remhash app reel--play-timers)
    (when (timerp tm) (ignore-errors (cancel-timer tm))))
  (remhash app reel--play-last-ts)
  (remhash app reel--play-last-clip)
  (when (and app (egaf-live-p app))
    (when (egaf-untracked (egaf-get app :playing))
      (egaf-set app :playing nil))
    (reel-model-sync-monitor app)
    (reel-model-schedule-exact-frame app)))

(defun reel--tick-playback (app)
  "Advance `:playhead' smoothly on APP and switch `mpv' across clip seams."
  (if (not (and app (egaf-live-p app) (egaf-untracked (egaf-get app :playing))))
      (reel--stop-playback app)
    (let* ((now (float-time))
           (prev (or (gethash app reel--play-last-ts) now))
           (rate (float (or (egaf-untracked (egaf-get app :shuttle-rate)) 1.0)))
           (dt (* rate (min 0.12 (max 0.0 (- now prev)))))
           (dur (max 0.2 (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0))))
           (in-pt (egaf-untracked (egaf-get app :in-point)))
           (out-pt (egaf-untracked (egaf-get app :out-point)))
           (stop-at (if (and (numberp out-pt) (> out-pt 0.2))
                        (min dur (float out-pt))
                      dur))
           (cur (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
           (next (+ cur dt)))
      (puthash app now reel--play-last-ts)
      (cond
       ;; Reverse J-shuttle (`rate < 0')
       ((< rate 0.0)
        (let ((low-pt (if (numberp in-pt) (float in-pt) 0.0)))
          (if (<= next low-pt)
              (progn
                (egaf-set app :playhead low-pt)
                (egaf-set app :shuttle-rate 1.0)
                (reel--stop-playback app))
            (egaf-set app :playhead next)
            (reel-model-schedule-exact-frame app t))))
       ;; Forward playback / L-shuttle (`rate > 0')
       ((>= next stop-at)
        (egaf-set app :playhead (if (numberp in-pt) (float in-pt) 0.0))
        (egaf-set app :shuttle-rate 1.0)
        (reel--stop-playback app))
       (t
        (egaf-set app :playhead next)
        (let* ((mapped (reel-model-output-to-source
                        (egaf-untracked (egaf-get app :clips)) next dur))
               (cid (plist-get (cdr mapped) :id)))
          (unless (eq cid (gethash app reel--play-last-clip))
            (puthash app cid reel--play-last-clip)
            (reel-model-sync-monitor app))))))))

(defun reel-toggle-play (&optional app)
  "Toggle live stage preview playback and `mpv' audio monitoring on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (egaf-set a :card-preview nil)
    (if (egaf-untracked (egaf-get a :playing))
        (reel--stop-playback a)
      (let* ((dur (max 0.2 (float (or (egaf-untracked (egaf-get a :out-duration)) 10.0))))
             (in-pt (egaf-untracked (egaf-get a :in-point)))
             (out-pt (egaf-untracked (egaf-get a :out-point)))
             (stop-at (if (and (numberp out-pt) (> out-pt 0.2))
                          (min dur (float out-pt))
                        dur))
             (cur (float (or (egaf-untracked (egaf-get a :playhead)) 0.0))))
        (when (or (>= cur (- stop-at 0.05))
                  (and (numberp in-pt) (< cur (float in-pt))))
          (egaf-set a :playhead (if (numberp in-pt) (float in-pt) 0.0)))
        (puthash a (float-time) reel--play-last-ts)
        (remhash a reel--play-last-clip)
        (egaf-set a :playing t)
        (reel-model-sync-monitor a)
        (puthash a (run-at-time 0.033 0.033 #'reel--tick-playback a)
                 reel--play-timers)))))

(defun reel-cycle-shuttle-rate (&optional app)
  "Cycle NLE preview shuttle rate (`1.0x' -> `1.5x' -> `2.0x' -> `1.0x')."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (let* ((cur (float (or (egaf-untracked (egaf-get a :shuttle-rate)) 1.0)))
           (next (cond ((< cur 0.0) 1.0)
                       ((< cur 1.2) 1.5)
                       ((< cur 1.8) 2.0)
                       (t 1.0))))
      (egaf-set a :shuttle-rate next)
      (reel-model-sync-monitor a)
      (egaf-ui-notify a (format "监听穿梭速度: %.2gx" next)
                      :variant 'info :duration 1.4))))

(defun reel--start-shuttle-clock (a rate)
  "Start or update bi-directional shuttle playback on APP A at RATE."
  (egaf-set a :card-preview nil)
  (egaf-set a :shuttle-rate rate)
  (when-let* ((old (gethash a reel--play-timers)))
    (remhash a reel--play-timers)
    (when (timerp old) (ignore-errors (cancel-timer old))))
  (puthash a (float-time) reel--play-last-ts)
  (remhash a reel--play-last-clip)
  (egaf-set a :playing t)
  (if (< rate 0.0)
      ;; Pause mpv audio during reverse shuttle and stream VideoToolbox scrub frames
      (let ((w (reel-model-ensure-worker a)))
        (egaf-worker-call w "player_sync" '(:playing :false) #'ignore :timeout 1.5))
    (reel-model-sync-monitor a))
  (puthash a (run-at-time 0.033 0.033 #'reel--tick-playback a)
           reel--play-timers))

(defun reel-shuttle-reverse (&optional app)
  "Engage or accelerate reverse J-shuttle (`-1.0x' -> `-2.0x' -> `-4.0x')."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (let* ((playing (egaf-untracked (egaf-get a :playing)))
           (cur (float (or (egaf-untracked (egaf-get a :shuttle-rate)) 1.0)))
           (ph (float (or (egaf-untracked (egaf-get a :playhead)) 0.0)))
           (dur (max 0.5 (float (or (egaf-untracked (egaf-get a :out-duration)) 10.0))))
           (next (cond ((not (and playing (< cur 0.0))) -1.0)
                       ((> cur -1.5) -2.0)
                       (t -4.0))))
      (when (<= ph 0.05)
        (egaf-set a :playhead dur))
      (reel--start-shuttle-clock a next)
      (egaf-ui-notify a (format "J 倒放穿梭: %.1fx" next)
                      :variant 'info :duration 1.2))))

(defun reel-shuttle-stop (&optional app)
  "Instant K-shuttle stop and exact `1280px' VideoToolbox frame decode."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (egaf-set a :shuttle-rate 1.0)
    (reel--stop-playback a)))

(defun reel-shuttle-forward (&optional app)
  "Engage or accelerate forward L-shuttle (`1.0x' -> `1.5x' -> `2.0x' -> `4.0x')."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (let* ((playing (egaf-untracked (egaf-get a :playing)))
           (cur (float (or (egaf-untracked (egaf-get a :shuttle-rate)) 1.0)))
           (next (cond ((not (and playing (> cur 0.0))) 1.0)
                       ((< cur 1.2) 1.5)
                       ((< cur 1.8) 2.0)
                       (t 4.0))))
      (reel--start-shuttle-clock a next)
      (egaf-ui-notify a (format "L 正放穿梭: %.2gx" next)
                      :variant 'info :duration 1.2))))

(defun reel-toggle-monitor-mute (&optional app)
  "Toggle live `mpv' audio monitor mute state on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (let ((next (not (egaf-untracked (egaf-get a :monitor-muted)))))
      (egaf-set a :monitor-muted next)
      (reel-model-sync-monitor a)
      (egaf-ui-notify a (if next "已静音舞台监听" "已开启 mpv 同步原声监听")
                      :variant 'info :duration 1.5))))

(defun reel-step-frame (app delta-sec)
  "Step playhead on APP by DELTA-SEC seconds, decoding exact paused frame."
  (when (and app (egaf-live-p app))
    (reel--stop-playback app)
    (let* ((dur (max 0.2 (float (or (egaf-untracked (egaf-get app :out-duration)) 10.0))))
           (cur (float (or (egaf-untracked (egaf-get app :playhead)) 0.0)))
           (next (max 0.0 (min dur (+ cur (float delta-sec))))))
      (egaf-batch
        (egaf-set app :card-preview nil)
        (egaf-set app :playhead next))
      (reel-model-schedule-exact-frame app))))

;;;; Media Import, BGM, Subtitles, Projects & ScreenCaptureKit Recording

(defun reel-import-file (file &optional app mode)
  "Probe and import video FILE into `reel' (`replace', `append', `bin-only')."
  (interactive "fImport video into Reel: ")
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (abs (expand-file-name file))
         (eff-mode (or mode 'replace))
         (w (reel-model-ensure-worker a)))
    (reel--stop-playback a)
    (egaf-set a :media-gen
              (1+ (or (egaf-untracked (egaf-get a :media-gen)) 0)))
    (egaf-ui-notify a (format "正在解析胶片帧与音频包络: %s"
                              (file-name-nondirectory abs))
                    :variant 'info)
    (egaf-worker-call
     w "probe_import" (list :file abs)
     (lambda (res)
       (when (egaf-live-p a)
         (if (not (plist-get res :ok))
             (egaf-ui-notify
              a (format "导入失败: %s" (or (plist-get res :error) "无法解析视频"))
              :variant 'danger)
           (reel-model-apply-media a (plist-get res :data) eff-mode)
           (unless (eq eff-mode 'bin-only)
             (egaf-set a :tab 'stage))
           (egaf-ui-notify
            a (format "已%s %s"
                      (if (eq eff-mode 'append) "追加片段" "载入主素材")
                      (file-name-nondirectory abs))
            :variant 'success))))
     :timeout 120.0)))

(defun reel-append-file (file &optional app)
  "Probe local video FILE and append it onto `reel''s `V1' timeline."
  (interactive "fAppend video clip to Reel timeline: ")
  (reel-import-file file app 'append))

(defun reel-prompt-import (&optional app mode)
  "Prompt for a local video file via minibuffer and import into `reel'."
  (interactive)
  (let* ((a (or app (egaf-app-find 'reel)))
         (eff-mode (or mode 'replace))
         (default-dir (if (file-directory-p (expand-file-name "~/Movies"))
                          (expand-file-name "~/Movies/")
                        default-directory))
         (picked (read-file-name
                  (if (eq eff-mode 'append)
                      "追加视频素材至时间轴 (MP4/MOV/MKV/WEBM): "
                    "载入主视频素材 (MP4/MOV/MKV/WEBM): ")
                  default-dir nil t nil
                  (lambda (f)
                    (or (file-directory-p f)
                        (string-match-p "\\.\\(mp4\\|mov\\|mkv\\|webm\\)\\'"
                                        (downcase f)))))))
    (when (and (stringp picked) (file-regular-p picked))
      (reel-import-file picked a eff-mode))))

(defun reel-prompt-import-bgm (&optional app)
  "Prompt for a local audio file and mount it on `reel''s BGM master bus."
  (interactive)
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (picked (read-file-name
                  "选择背景配乐 (MP3/WAV/M4A/OGG/FLAC): "
                  default-directory nil t nil
                  (lambda (f)
                    (or (file-directory-p f)
                        (string-match-p "\\.\\(mp3\\|wav\\|m4a\\|ogg\\|flac\\|aac\\)\\'"
                                        (downcase f)))))))
    (when (and (stringp picked) (file-regular-p picked))
      (reel-model-import-bgm a picked))))

(defun reel-prompt-import-subtitles (&optional app)
  "Prompt for an `.srt' or `.vtt' subtitle file and import onto `C1'."
  (interactive)
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (picked (read-file-name
                  "导入外部字幕 (.srt / .vtt): "
                  default-directory nil t nil
                  (lambda (f)
                    (or (file-directory-p f)
                        (string-match-p "\\.\\(srt\\|vtt\\)\\'" (downcase f)))))))
    (when (and (stringp picked) (file-regular-p picked))
      (reel-model-import-subtitles a picked))))

(defun reel-prompt-import-lut (&optional app)
  "Prompt for a `.cube' 3D LUT file and apply live grading & RGB scopes."
  (interactive)
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (lut-dir (expand-file-name
                   "emacs-gfx/reel/luts/"
                   (or (getenv "XDG_CACHE_HOME") (expand-file-name "~/.cache"))))
         (start-dir (if (file-directory-p lut-dir) lut-dir default-directory))
         (picked (read-file-name
                  "加载达芬奇 3D LUT (.cube): "
                  start-dir nil t nil
                  (lambda (f)
                    (or (file-directory-p f)
                        (string-suffix-p ".cube" (downcase f)))))))
    (when (and (stringp picked) (file-regular-p picked))
      (reel-model-apply-lut a picked))))

(defun reel-transcribe-whisper (&optional app)
  "Transcribe timeline speech offline with `whisper-cli' word-level timestamps."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-transcribe-whisper a "auto")))

(defun reel-synthesize-telemetry (&optional app)
  "Synthesize Auto-Zoom camera, click ripples, and HUDs from cursor telemetry."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-synthesize-telemetry a)))

(defun reel-run-render-queue (&optional app)
  "Execute checked multi-platform deliverables in the background render queue."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-run-batch-queue a)))

(defun reel--parse-mmss-sec (mmss)
  "Parse `MM:SS.d' timestamp string MMSS to float seconds."
  (when (and (stringp mmss)
             (string-match "\\`\\([0-9]+\\):\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\'" mmss))
    (+ (* 60.0 (string-to-number (match-string 1 mmss)))
       (string-to-number (match-string 2 mmss)))))

(defun reel--transcript-jump-at-point ()
  "Jump `reel' playhead to the timestamp on the current transcript line."
  (when-let* ((a (egaf-app-find 'reel)))
    (save-excursion
      (beginning-of-line)
      (when (re-search-forward "\\[\\([0-9]+:[0-9.]+\\)" (line-end-position) t)
        (when-let* ((sec (reel--parse-mmss-sec (match-string 1))))
          (reel-shuttle-stop a)
          (egaf-set a :playhead sec)
          (reel-model-schedule-exact-frame a)
          (message "Reel 播放头已跳转至 %s" (match-string 1)))))))

(defun reel--transcript-cut-line-at-point ()
  "Delete current subtitle line and ripple-cut its video slice on `reel'."
  (when-let* ((a (egaf-app-find 'reel)))
    (let ((line (buffer-substring-no-properties
                 (line-beginning-position) (line-end-position))))
      (if (not (string-match "\\[\\([0-9]+:[0-9.]+\\) -> \\([0-9]+:[0-9.]+\\)\\]" line))
          (user-error "请将光标移至带 `[MM:SS.d -> MM:SS.d]' 的台词行")
        (let ((s (reel--parse-mmss-sec (match-string 1 line)))
              (e (reel--parse-mmss-sec (match-string 2 line)))
              (inhibit-read-only t))
          (when (and s e (reel-model-excise-time-range a s e "已从文稿删句并波纹剪片"))
            (delete-region (line-beginning-position)
                           (min (point-max) (1+ (line-end-position))))))))))

(defun reel--transcript-commit-buffer ()
  "Sync edited `*Reel Transcript*' subtitles and ripple-cut deleted lines."
  (when-let* ((a (egaf-app-find 'reel)))
    (let ((orig-caps (egaf-untracked (egaf-get a :captions)))
          (surviving-ranges nil)
          (updated-caps nil))
      (save-excursion
        (goto-char (point-min))
        (while (re-search-forward
                "^- \\[\\([0-9]+:[0-9.]+\\) -> \\([0-9]+:[0-9.]+\\)\\] \\(.*\\)$"
                nil t)
          (let* ((s (reel--parse-mmss-sec (match-string 1)))
                 (e (reel--parse-mmss-sec (match-string 2)))
                 (body (string-trim (match-string 3))))
            (unless (string-prefix-p "`" body)
              (let* ((parts (split-string body " | "))
                     (p1 (string-trim (or (car parts) "")))
                     (p2 (string-trim (string-join (cdr parts) " | "))))
                (push (cons s e) surviving-ranges)
                (push (list :id (reel-model-next-id a "cap")
                            :start s :end e
                            :primary p1 :secondary p2)
                      updated-caps))))))
      (egaf-set a :captions (nreverse updated-caps))
      ;; Any original caption whose interval disappeared gets ripple-cut when text-based-cut is on!
      (when (egaf-untracked (egaf-get a :text-based-cut t))
        (let ((deleted nil))
          (dolist (oc orig-caps)
            (let ((os (float (or (plist-get oc :start) 0.0)))
                  (oe (float (or (plist-get oc :end) 0.0))))
              (unless (cl-some (lambda (pair)
                                 (and (< (abs (- (car pair) os)) 0.15)
                                      (< (abs (- (cdr pair) oe)) 0.15)))
                               surviving-ranges)
                (push (cons os oe) deleted))))
          (dolist (d (sort deleted (lambda (x y) (> (car x) (car y)))))
            (reel-model-excise-time-range a (car d) (cdr d)))))
      (message "已同步文稿修改至 Reel 时间轴"))))

(defvar-keymap reel--transcript-mode-map
  :doc "Keymap for `*Reel Transcript*' interactive text-based video editing."
  "C-c C-j" (lambda () (interactive) (reel--transcript-jump-at-point))
  "C-c C-k" (lambda () (interactive) (reel--transcript-cut-line-at-point))
  "C-c C-c" (lambda () (interactive) (reel--transcript-commit-buffer)))

(define-derived-mode reel--transcript-mode text-mode "Reel-Transcript"
  "Editable transcript buffer synced with `reel' text-based ripple cutting."
  :interactive nil)

(defun reel-open-transcript-buffer (&optional app)
  "Project `reel' chapters, subtitles, and HUD cues into `*Reel Transcript*'."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (let* ((title (or (egaf-untracked (egaf-get a :title)) "Reel"))
           (markers (egaf-untracked (egaf-get a :markers)))
           (captions (egaf-untracked (egaf-get a :captions)))
           (huds (egaf-untracked (egaf-get a :keys-hud)))
           (lines (list (format "# Reel Transcript & Chapters: %s" title)
                        "# Keys: C-c C-j 跳帧预览 · C-c C-k 删句并波纹剪片 · C-c C-c 批量提交删改\n")))
      (when markers
        (push "## Chapters\n" lines)
        (dolist (m markers)
          (push (format "- [%s] %s"
                        (reel-model-format-time (plist-get m :sec) t)
                        (or (plist-get m :label) ""))
                lines))
        (push "" lines))
      (push "## Bilingual Subtitles\n" lines)
      (dolist (c captions)
        (push (format "- [%s -> %s] %s%s"
                      (reel-model-format-time (plist-get c :start) t)
                      (reel-model-format-time (plist-get c :end) t)
                      (or (plist-get c :primary) "")
                      (let ((s (or (plist-get c :secondary) "")))
                        (if (string-empty-p s) "" (concat " | " s))))
              lines))
      (when huds
        (push "\n## Keystroke HUDs\n" lines)
        (dolist (h huds)
          (push (format "- [%s -> %s] `%s`"
                        (reel-model-format-time (plist-get h :start) t)
                        (reel-model-format-time (plist-get h :end) t)
                        (or (plist-get h :keys) ""))
                lines)))
      (let ((buf (get-buffer-create "*Reel Transcript*")))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (string-join (nreverse lines) "\n") "\n")
            (goto-char (point-min))
            (reel--transcript-mode)))
        (pop-to-buffer buf)))))

(defun reel-save-project (&optional app)
  "Atomically save the active non-destructive NLE project to `.reel.json'."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel))))
    (reel-model-save-project a)
    (reel-refresh-targets a)))

(defun reel-load-project-file (file &optional app)
  "Restore a saved `.reel.json' project FILE into `reel'."
  (interactive "fLoad Reel project (.reel.json): ")
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (w (reel-model-ensure-worker a)))
    (reel--stop-playback a)
    (egaf-worker-call
     w "load_project" (list :file (expand-file-name file))
     (lambda (res)
       (when (and (egaf-live-p a) (plist-get res :ok))
         (let* ((proj (plist-get (plist-get res :data) :project))
                (src (plist-get proj :source_file)))
           (when (and (stringp src) (file-exists-p src))
             (reel-import-file src a 'replace))
           (egaf-ui-notify
            a (format "已载入工程: %s" (or (plist-get proj :title) "Reel"))
            :variant 'success)))))))

(defun reel-load-demo (&optional app initial-only)
  "Ensure and load the built-in multi-asset HD showcase project into `reel'.
When INITIAL-ONLY is non-nil, skip applying if real media was already loaded."
  (interactive)
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (w (reel-model-ensure-worker a)))
    (egaf-worker-call
     w "ensure_demo" nil
     (lambda (res)
       (when (and (egaf-live-p a)
                  (plist-get res :ok)
                  (or (not initial-only)
                      (zerop (or (egaf-untracked (egaf-get a :media-gen)) 0))))
         (reel-model-apply-media a (plist-get res :data) 'replace))))))

(defun reel-refresh-targets (&optional app)
  "Refresh capture windows, saved `.reel.json' projects, and recent media."
  (interactive)
  (when-let* ((a (or app (egaf-app-find 'reel)))
              (w (reel-model-ensure-worker a)))
    (egaf-worker-call
     w "list_targets" nil
     (lambda (res)
       (when (and (egaf-live-p a) (plist-get res :ok))
         (let ((d (plist-get res :data)))
           (egaf-batch
             (egaf-set a :capture-windows (plist-get d :windows))
             (egaf-set a :recent-files (plist-get d :recent_files))
             (egaf-set a :saved-projects (plist-get d :projects)))))))))

(defun reel-toggle-record (&optional app)
  "Start or stop native ScreenCaptureKit recording on APP."
  (interactive)
  (let* ((a (or app (egaf-app-ensure 'reel)))
         (w (reel-model-ensure-worker a))
         (rec-p (egaf-untracked (egaf-get a :recording))))
    (reel--stop-playback a)
    (if rec-p
        (progn
          (egaf-ui-notify a "正在优雅封口录制视频并抽取波形..." :variant 'info)
          (egaf-worker-call
           w "record_stop" nil
           (lambda (res)
             (when (egaf-live-p a)
               (egaf-batch
                 (egaf-set a :recording nil)
                 (egaf-set a :record-elapsed 0.0))
               (if (not (plist-get res :ok))
                   (egaf-ui-notify
                    a (format "停录失败: %s" (or (plist-get res :error) ""))
                    :variant 'danger)
                 (when-let* ((media (plist-get (plist-get res :data) :media)))
                   (reel-model-apply-media a media 'replace)
                   (egaf-set a :tab 'stage)
                   (egaf-ui-notify a "录屏已自动载入多轨舞台" :variant 'success)))))))
      (let ((kind (egaf-untracked (egaf-get a :capture-kind 'screen)))
            (wid (egaf-untracked (egaf-get a :capture-window-id)))
            (aud (egaf-untracked (egaf-get a :capture-audio 'none))))
        (egaf-worker-call
         w "record_start"
         (list :target_kind (symbol-name kind)
               :target_id wid
               :audio_mode (symbol-name aud))
         (lambda (res)
           (when (egaf-live-p a)
             (if (not (plist-get res :ok))
                 (egaf-ui-notify
                  a (format "无法启动录屏: %s" (or (plist-get res :error) ""))
                  :variant 'danger :duration 4.0)
               (egaf-batch
                 (egaf-set a :recording t)
                 (egaf-set a :record-elapsed 0.0))
               (egaf-ui-notify a "已开始高清录制，再次点「停录」自动导入"
                               :variant 'success)))))))))

(defun reel-export-mp4 (&optional app)
  "Trigger hardware-accelerated 60 FPS MP4 master rendering on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-trigger-export a 'mp4)))

(defun reel-export-proxy (&optional app)
  "Trigger ultra-fast 540p proxy MP4 preview rendering on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-trigger-export a 'proxy)))

(defun reel-export-gif (&optional app)
  "Trigger byte-budget adaptive palette GIF export on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-trigger-export a 'gif)))

(defun reel-export-covers (&optional app)
  "Render 16:9 and 4:3 HD video cover PNGs on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-trigger-export a 'cover)))

(defun reel-export-qa-sheet (&optional app)
  "Render a 3x3 Storyboard & Master QA Contact Sheet PNG on APP."
  (interactive)
  (when-let* ((a (or app (egaf-app-ensure 'reel))))
    (reel-model-trigger-export a 'qa-sheet)))

(defun reel-quick-jump ()
  "Open centered GPU Omnibox jumping across clips, chapters, and captions."
  (interactive)
  (when-let* ((a (egaf-app-find 'reel)))
    (let* ((items
            (egaf-untracked
              (append
               (mapcar (lambda (m)
                         (list :kind 'marker :id (plist-get m :id)
                               :sec (float (or (plist-get m :sec) 0.0))
                               :tag "章节"
                               :title (or (plist-get m :label) "Chapter")))
                       (egaf-get a :markers))
               (mapcar (lambda (c)
                         (list :kind 'clip :id (plist-get c :id)
                               :sec (float (or (plist-get c :start) 0.0))
                               :tag "片段"
                               :title (or (plist-get c :label) "Clip")))
                       (cl-remove-if (lambda (c) (plist-get c :muted))
                                     (egaf-get a :clips)))
               (mapcar (lambda (c)
                         (list :kind 'caption :id (plist-get c :id)
                               :sec (float (or (plist-get c :start) 0.0))
                               :tag "字幕"
                               :title (or (plist-get c :primary) "")))
                       (egaf-get a :captions))))))
      (egaf-ui-omnibox-open
       :name 'reel-omnibox
       :host-app a
       :placeholder "跳转至章节、片段或台词..."
       :items items
       :query-fn
       (lambda (q)
         (let ((needle (downcase (string-trim (or q "")))))
           (if (string-empty-p needle)
               items
             (cl-remove-if-not
              (lambda (it)
                (or (string-search needle (downcase (or (plist-get it :title) "")))
                    (string-search needle (downcase (or (plist-get it :tag) "")))))
              items))))
       :render-item
       (lambda (it _idx _active-p st)
         (egaf-hstack :width 'fill :gap 10.0 :align 'center :justify 'between
           (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
             (egaf-text (plist-get it :tag) :size 10.5
                        :color (egaf-style-get st :accent))
             (egaf-text (plist-get it :title) :size 12.0
                        :color (egaf-style-get st :text) :ellipsis t))
           (egaf-text (reel-model-format-time (plist-get it :sec) t)
                      :size 11.0 :font "tabular"
                      :color (egaf-style-get st :text-muted))))
       :on-select
       (lambda (it)
         (reel--stop-playback a)
         (egaf-batch
           (egaf-set a :tab 'stage)
           (egaf-set a :card-preview nil)
           (egaf-set a :selected-kind (plist-get it :kind))
           (egaf-set a :selected-id (plist-get it :id))
           (egaf-set a :playhead (+ (float (or (plist-get it :sec) 0.0)) 0.04)))
         (reel-model-schedule-exact-frame a))))))

;;;; Initial State, Lifecycle, `egaf-dom' Sync & `egaf-defapp' Shell

(defun reel--initial-state ()
  "Construct deterministic initial reactive state plist for `reel'."
  (let* ((wf (vconcat
              (cl-loop for i from 0 below 128
                       collect (if (and (>= i 51) (<= i 67))
                                   0.06
                                 (+ 0.24 (* 0.68 (abs (sin (* i 0.22)))))))))
         (init-asset (list :id 'asset-demo
                           :file ""
                           :title "Reel Product Showcase"
                           :width 1280 :height 720 :fps 30 :duration 10.0
                           :has-audio t :frames [] :waveform wf
                           :silences '((4.0 . 5.3))))
         (defaults (reel-model-default-demo-tracks 10.0 'asset-demo ""))
         (laid (reel-model-layout-clips (plist-get defaults :clips))))
    (list :theme reel-default-theme
          :font-preset reel-font-preset
          :tab 'stage
          :bin-open t
          :bin-tab 'assets
          :inspector-open t
          :inspector-tab 'look
          :playing nil
          :monitor-muted nil
          :shuttle-rate 1.0
          :playhead 1.4
          :timeline-zoom 1.0
          :ripple-lock t
          :safe-grid nil
          :card-preview nil
          :trim-preview nil
          :dual-trim-pinned nil
          :in-point nil
          :out-point nil
          :exact-frame nil
          :next-seq 40
          ;; Multi-Asset Media Pool & Primary Metadata
          :project-file nil
          :assets (list init-asset)
          :source-file ""
          :title "Reel Product Showcase"
          :src-width 1280
          :src-height 720
          :src-fps 30
          :src-duration 10.0
          :out-duration (cdr laid)
          :has-audio t
          :frames []
          :waveform wf
          :silences '((4.0 . 5.3))
          :out-waveform wf
          :out-silences '((4.0 . 5.3))
          ;; Non-destructive 6-track NLE state
          :clips (car laid)
          :zooms (plist-get defaults :zooms)
          :captions (plist-get defaults :captions)
          :keys-hud (plist-get defaults :keys-hud)
          :annotations (plist-get defaults :annotations)
          :markers (plist-get defaults :markers)
          :clicks nil
          :text-based-cut t
          :asr-running nil
          :detected-fillers nil
          :selected-kind 'stage
          :selected-id nil
          :caption-query ""
          :undo-stack nil
          :redo-stack nil
          ;; Screen Studio Stage Packaging
          :wallpaper 'obsidian
          :aspect 'widescreen
          :padding 44.0
          :radius 14.0
          :shadow 'floating
          :window-bar t
          :smart-reframe t
          ;; Non-destructive Color Grading, `.cube' 3D LUT & Scopes
          :color-preset 'crisp-ui
          :lut-file ""
          :lut-title ""
          :builtin-luts nil
          :scopes-rgb nil
          :scopes-loudness nil
          :brightness 0.0
          :contrast 1.0
          :saturation 1.0
          :sharpness 0.0
          ;; Subtitles & Motion Cards
          :caption-style 'glass
          :bilingual t
          :intro-enabled nil
          :intro-title "Reel · 工业级视频剪辑与包装"
          :intro-subtitle "60 FPS GPU Stage · Ripple Multi-Track NLE · Sidechain Audio"
          :intro-duration 2.6
          :outro-enabled nil
          :outro-headline "在 Emacs 内直接剪辑与交付发布会级演示视频"
          :outro-cmd "M-x reel"
          :outro-duration 3.0
          :chapter-pill-enabled t
          ;; Audio Mastering Bus
          :bgm-file ""
          :bgm-title ""
          :bgm-waveform []
          :bgm-volume 0.22
          :bgm-ducking t
          :voice-boost t
          :loudnorm t
          ;; Capture & Project Library
          :recording nil
          :record-elapsed 0.0
          :capture-kind 'screen
          :capture-audio 'none
          :capture-window-id nil
          :capture-windows nil
          :recent-files nil
          :saved-projects nil
          ;; Export & Dual-Cover Settings
          :export-res '1080p
          :export-codec 'h264
          :export-fps 60
          :copy-on-export t
          :queue-targets '((master-16x9 . t)
                           (shorts-9x16 . t)
                           (covers . t)
                           (gif . t)
                           (qa-sheet . t))
          :queue-status ""
          :cover-style 'editorial
          :cover-badge "EMACS GFX · REEL"
          :cover-title "Reel · 产品级录屏包装与多轨剪辑"
          :cover-subtitle "60 FPS 丝滑推进运镜 · 波纹联动多轨剪辑 · 侧链混音与零裁切封面"
          :exporting nil
          :export-progress 0.0
          :export-stage ""
          :last-export nil
          :last-mp4 nil
          :exports nil)))

(defun reel--on-dom-commit (app diff-results)
  "Reconcile `C-x C-q' live `egaf-dom' edits on `captions' back to APP.
When `:text-based-cut' is active, deleting a caption row also ripple-cuts V1."
  (when (eq (egaf-app-name app) 'reel)
    (dolist (entry diff-results)
      (when (eq (plist-get entry :collection) 'captions)
        (let* ((orig-caps (egaf-untracked (egaf-get app :captions)))
               (drafts (plist-get entry :items))
               (keep-caps nil)
               (keep-huds nil)
               (keep-mks nil)
               (surviving-ids (make-hash-table :test #'equal)))
          (dolist (row drafts)
            (puthash (plist-get row :id) t surviving-ids)
            (pcase (plist-get row :row-kind)
              ('hud
               (push (list :id (plist-get row :id)
                           :start (plist-get row :start)
                           :end (plist-get row :end)
                           :keys (or (plist-get row :primary) ""))
                     keep-huds))
              ('marker
               (push (list :id (plist-get row :id)
                           :sec (plist-get row :start)
                           :label (or (plist-get row :primary) ""))
                     keep-mks))
              (_
               (push (list :id (plist-get row :id)
                           :start (plist-get row :start)
                           :end (plist-get row :end)
                           :primary (or (plist-get row :primary) "")
                           :secondary (or (plist-get row :secondary) ""))
                     keep-caps))))
          (reel-model-push-undo app)
          (egaf-batch
            (egaf-set app :captions (nreverse keep-caps))
            (egaf-set app :keys-hud (nreverse keep-huds))
            (egaf-set app :markers (nreverse keep-mks)))
          (when (egaf-untracked (egaf-get app :text-based-cut t))
            (let ((excise-spans nil))
              (dolist (oc orig-caps)
                (unless (gethash (plist-get oc :id) surviving-ids)
                  (push (cons (float (or (plist-get oc :start) 0.0))
                              (float (or (plist-get oc :end) 0.0)))
                        excise-spans)))
              (dolist (sp (sort excise-spans (lambda (a b) (> (car a) (car b)))))
                (reel-model-excise-time-range app (car sp) (cdr sp))))))))))

(defun reel--on-global-mute (muted)
  "Honor `egfx-audio-mute-hook' Boss-Key mute across any live `reel' instance."
  (when-let* ((a (egaf-app-find 'reel)))
    (egaf-set a :monitor-muted (not (null muted)))
    (reel-model-sync-monitor a)))

(defun reel--on-mount (app)
  "Bootstrap built-in demo media & capture inventory asynchronously on APP."
  (add-hook 'egaf-dom-commit-hook #'reel--on-dom-commit)
  (when (boundp 'egfx-audio-mute-hook)
    (add-hook 'egfx-audio-mute-hook #'reel--on-global-mute))
  (when (string-empty-p (or (egaf-untracked (egaf-get app :source-file)) ""))
    (reel-load-demo app t))
  (reel-refresh-targets app)
  (reel-model-refresh-scopes app))

(defun reel--on-unmount (app)
  "Stop playback clock, quit `mpv' monitor, and terminate `reel-worker'."
  (reel--stop-playback app)
  (reel-model-stop-worker app))

(defun reel--on-escape (app)
  "Clear card/trim preview, pause playback, or reset selection before `q'."
  (cond
   ((egaf-untracked (egaf-get app :dual-trim-pinned))
    (egaf-batch
      (egaf-set app :dual-trim-pinned nil)
      (egaf-set app :trim-preview nil))
    t)
   ((egaf-untracked (egaf-get app :card-preview))
    (egaf-set app :card-preview nil)
    t)
   ((egaf-untracked (egaf-get app :playing))
    (reel--stop-playback app)
    t)
   ((not (eq (egaf-untracked (egaf-get app :selected-kind)) 'stage))
    (egaf-batch
      (egaf-set app :selected-kind 'stage)
      (egaf-set app :selected-id nil))
    t)
   (t nil)))

(defun reel--resolved-sidebar-cols ()
  "Resolve `reel-sidebar-width' in character columns for `:side-width'."
  (let* ((px (egaf-resolve-dim reel-sidebar-width
                               :axis 'x :default-dp 336.0
                               :min-dp 260.0 :max-dp 480.0))
         (cw (max 7 (frame-char-width))))
    (max 32 (round (/ (float px) cw)))))

(egaf-defapp reel
  :doc "Open the Reel GPU screen-packaging, Auto-Zoom & multi-track NLE studio."
  :buffer "*reel*"
  :palette :theme
  :typography :font-preset
  :keymap reel-map
  :state #'reel--initial-state
  :persist '(:theme :font-preset :bin-open :ripple-lock :wallpaper :aspect
             :padding :radius :shadow :window-bar :color-preset :caption-style
             :cover-style :export-res :export-codec :export-fps :copy-on-export)
  :on-mount #'reel--on-mount
  :on-unmount #'reel--on-unmount
  :on-escape #'reel--on-escape
  :render #'reel-ui-render
  :actions
  (list
   (list :tab (lambda (a tab) (egaf-set a :tab tab))
         :doc "切换主工作区视图 (stage / media / captions / capture / export)")
   (list :play-pause #'reel-toggle-play
         :doc "播放或暂停 60 FPS 舞台预览与原声监听" :keys "SPC")
   (list :shuttle #'reel-cycle-shuttle-rate
         :doc "切换预览穿梭监听倍速 (1x / 1.5x / 2x)")
   (list :shuttle-rev #'reel-shuttle-reverse
         :doc "J 键倒放变速穿梭 (-1x / -2x / -4x)" :keys "j")
   (list :shuttle-stop #'reel-shuttle-stop
         :doc "K 键急停并解码 1280px 精确帧" :keys "k")
   (list :shuttle-fwd #'reel-shuttle-forward
         :doc "L 键正放变速穿梭 (1x / 1.5x / 2x / 4x)" :keys "l")
   (list :dual-trim #'reel-model-toggle-dual-trim
         :doc "切换切点左右出点/入点双联修剪监视器" :keys "T")
   (list :whisper-asr #'reel-transcribe-whisper
         :doc "离线 whisper.cpp (Metal) 词级语音转写" :keys "W")
   (list :telemetry-cam #'reel-synthesize-telemetry
         :doc "从光标点击遥测/画面热点生成运镜与点击波纹" :keys "Y")
   (list :import-lut #'reel-prompt-import-lut
         :doc "加载 .cube 3D LUT 并刷新 RGB 示波器" :keys "D")
   (list :render-queue #'reel-run-render-queue
         :doc "启动多平台批量交付队列 (16:9 + 9:16 + GIF + 封面)" :keys "Q")
   (list :mute-monitor #'reel-toggle-monitor-mute
         :doc "切换舞台 mpv 同步原声监听静音" :keys "M")
   (list :quick-jump (lambda (_a) (reel-quick-jump))
         :doc "打开居中 GPU 快速跳转面板 (章节 / 片段 / 字幕)" :keys "J")
   (list :split #'reel-model-split-at-playhead
         :doc "在播放头位置精准切分视频片段" :keys "s")
   (list :duplicate #'reel-model-duplicate-selected
         :doc "复制当前选中的片段、运镜、标注或字幕" :keys "d")
   (list :freeze #'reel-model-add-freeze-at-playhead
         :doc "在当前帧插入非破坏性画面定格延续" :keys "f")
   (list :delete #'reel-model-delete-selected
         :doc "波纹删除当前选中的片段、运镜、标注或字幕" :keys "x")
   (list :set-in #'reel-model-set-in-point
         :doc "在播放头处标记区间入点 In" :keys "I")
   (list :set-out #'reel-model-set-out-point
         :doc "在播放头处标记区间出点 Out" :keys "O")
   (list :add-zoom #'reel-model-add-zoom-at-playhead
         :doc "在播放头处插入平滑镜头推进关键帧" :keys "z")
   (list :auto-zoom #'reel-model-auto-generate-zooms
         :doc "智能铺设全片推进运镜关键帧" :keys "Z")
   (list :auto-cut #'reel-model-auto-cut-silences
         :doc "自动检测并波纹剔除全片静音停顿区间" :keys "A")
   (list :add-annotation (lambda (a) (reel-model-add-annotation-at-playhead a))
         :doc "在播放头处插入聚光灯高亮 / 框注 / 隐私打码" :keys "n")
   (list :add-marker (lambda (a) (reel-model-add-marker-at-playhead a))
         :doc "在播放头处插入章节时间锚点" :keys "m")
   (list :add-caption #'reel-model-add-caption-at-playhead
         :doc "在播放头处插入双语字幕" :keys "c")
   (list :add-hud #'reel-model-add-hud-at-playhead
         :doc "在播放头处插入快捷键气泡 HUD" :keys "K")
   (list :undo #'reel-model-undo
         :doc "撤销上一步剪辑或舞台修改" :keys "u")
   (list :redo #'reel-model-redo
         :doc "重做已撤销的修改" :keys "U")
   (list :save #'reel-save-project
         :doc "保存当前非线性剪辑工程 (.reel.json)" :keys "P")
   (list :import (lambda (a) (reel-prompt-import a 'replace))
         :doc "导入并替换主视频素材" :keys "o")
   (list :append-media (lambda (a) (reel-prompt-import a 'append))
         :doc "导入并追加多源视频片段至时间轴" :keys "+")
   (list :record (lambda (a) (reel-toggle-record a))
         :doc "开始或停止原生高清屏幕/窗口录制" :keys "R")
   (list :export-mp4 (lambda (a) (reel-model-trigger-export a 'mp4))
         :doc "硬件加速导出 60 FPS MP4 大师成片" :keys "e")
   (list :export-proxy (lambda (a) (reel-model-trigger-export a 'proxy))
         :doc "540p 极速成片预渲染草样" :keys "p")
   (list :export-gif (lambda (a) (reel-model-trigger-export a 'gif))
         :doc "导出体积预算自适应高清 GIF 动图" :keys "G")
   (list :export-covers (lambda (a) (reel-model-trigger-export a 'cover))
         :doc "生成 16:9 与 4:3 双尺寸高清视频封面" :keys "C")
   (list :export-qa (lambda (a) (reel-model-trigger-export a 'qa-sheet))
         :doc "生成 3x3 全片九宫格分镜质检表" :keys "V")
   (list :export-snapshot (lambda (a) (reel-model-trigger-export a 'snapshot))
         :doc "复制当前舞台光影美化快照到剪贴板" :keys "S")
   (list :prev-frame
         (lambda (a)
           (let ((fps (max 15.0 (float (or (egaf-untracked (egaf-get a :src-fps)) 30)))))
             (reel-step-frame a (- (/ 1.0 fps)))))
         :doc "逐帧后退播放头" :keys ",")
   (list :next-frame
         (lambda (a)
           (let ((fps (max 15.0 (float (or (egaf-untracked (egaf-get a :src-fps)) 30)))))
             (reel-step-frame a (/ 1.0 fps))))
         :doc "逐帧前进播放头" :keys ".")
   (list :step-back (lambda (a) (reel-step-frame a -1.0))
         :doc "播放头后退 1 秒" :keys "[")
   (list :step-fwd (lambda (a) (reel-step-frame a 1.0))
         :doc "播放头前进 1 秒" :keys "]")
   (list :zoom-out
         (lambda (a)
           (egaf-update a :timeline-zoom
                        (lambda (z) (max 1.0 (/ (float (or z 1.0)) 1.4)))))
         :doc "缩小多轨时间轴比例" :keys "-")
   (list :zoom-in
         (lambda (a)
           (egaf-update a :timeline-zoom
                        (lambda (z) (min 10.0 (* (float (or z 1.0)) 1.4)))))
         :doc "放大多轨时间轴比例" :keys "=")
   (list :toggle-bin (lambda (a) (egaf-update a :bin-open #'not))
         :doc "折叠或展开左侧素材与特效池" :keys "b")
   (list :toggle-inspector (lambda (a) (egaf-update a :inspector-open #'not))
         :doc "折叠或展开右侧属性检查器" :keys "i")
   (list :search-captions
         (lambda (a)
           (egaf-set a :tab 'captions)
           (egaf-focus a 'reel-cap-search-input))
         :doc "跳转台词页并聚焦字幕搜索框" :keys "/")
   (list :cycle-theme #'egaf-cycle-palette
         :doc "切换原生 / 深色 / 浅色外观主题" :keys "t")
   (list :cycle-font #'egaf-cycle-typography
         :doc "切换精选 CJK × Latin 界面排版字体" :keys "F")
   (list :preferences
         (lambda (a)
           (egaf-ui-preferences-open a :title "Reel 舞台与排版偏好设置"))
         :doc "打开外观与中英排版偏好设置" :keys "C-,"))
  :queries
  (list
   (list :project-summary
         (lambda (a)
           (egaf-untracked
             (list :title (egaf-get a :title)
                   :tab (egaf-get a :tab)
                   :source-file (egaf-get a :source-file)
                   :assets (length (egaf-get a :assets))
                   :src-duration (egaf-get a :src-duration)
                   :out-duration (egaf-get a :out-duration)
                   :playhead (egaf-get a :playhead)
                   :clips (length (egaf-get a :clips))
                   :zooms (length (egaf-get a :zooms))
                   :annotations (length (egaf-get a :annotations))
                   :markers (length (egaf-get a :markers))
                   :captions (length (egaf-get a :captions))
                   :bgm-file (egaf-get a :bgm-file)
                   :color-preset (egaf-get a :color-preset)
                   :aspect (egaf-get a :aspect)
                   :wallpaper (egaf-get a :wallpaper)
                   :last-export (egaf-get a :last-export))))
         :doc "Return structured summary of active Reel NLE project"))
  :bookmark-make
  (lambda (a)
    (egaf-untracked
      (cons (format "Reel: %s @ %s"
                    (or (egaf-get a :title) "Demo")
                    (reel-model-format-time (egaf-get a :playhead) t))
            (list (cons 'file (egaf-get a :source-file))
                  (cons 'tab (egaf-get a :tab))
                  (cons 'playhead (egaf-get a :playhead))))))
  :bookmark-jump
  (lambda (a rec)
    (let ((f (alist-get 'file rec))
          (tab (alist-get 'tab rec))
          (ph (alist-get 'playhead rec)))
      (when (and (stringp f) (not (string-empty-p f)) (file-exists-p f))
        (reel-import-file f a 'replace))
      (when tab (egaf-set a :tab tab))
      (when (numberp ph) (egaf-set a :playhead ph))))
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'stage)))
        (cons "2" (lambda (a) (egaf-set a :tab 'media)))
        (cons "3" (lambda (a) (egaf-set a :tab 'captions)))
        (cons "4" (lambda (a) (egaf-set a :tab 'capture)))
        (cons "5" (lambda (a) (egaf-set a :tab 'export)))))

(egaf-defapp reel-sidebar
  :doc "Toggle the compact docked Reel capture & quick-export sidebar."
  :buffer "*reel-sidebar*"
  :side 'right
  :side-width (reel--resolved-sidebar-cols)
  :toggle t
  :palette :theme
  :typography :font-preset
  :state #'reel--initial-state
  :on-mount #'reel--on-mount
  :on-unmount #'reel--on-unmount
  :render #'reel-ui-render-sidebar)

(egaf-ui-define-transient reel-dispatch reel
  "Centered EGAF GPU command & shortcut help panel for `reel'."
  :banner
  (lambda (a)
    (if a
        (format "Reel · %s (%s / %s · %d 素材)"
                (or (egaf-untracked (egaf-get a :title)) "Studio")
                (reel-model-format-time (egaf-untracked (egaf-get a :playhead)) t)
                (reel-model-format-time (egaf-untracked (egaf-get a :out-duration)) t)
                (max 1 (length (egaf-untracked (egaf-get a :assets)))))
      "Reel · 工业级录屏包装与多轨非线性剪辑工作台"))
  (("工作区与导航"
    ("1" "舞台与 6 轨剪辑"  :action :tab :args (stage))
    ("2" "多素材池与配乐"   :action :tab :args (media))
    ("3" "台词按键与章节"   :action :tab :args (captions))
    ("4" "原生录屏捕获"     :action :tab :args (capture))
    ("5" "母带渲染导出中心" :action :tab :args (export))
    ("J" "快速跳转 Omnibox" :action :quick-jump)
    ("/" "检索台词与字幕"   :action :search-captions)
    ("b" "折叠/展开素材池"  :action :toggle-bin :transient t)
    ("i" "折叠/展开检查器"  :action :toggle-inspector :transient t)
    ("," "逐帧后退播放头"   :action :prev-frame :transient t)
    ("." "逐帧前进播放头"   :action :next-frame :transient t)
    ("[" "播放头后退 1 秒"  :action :step-back :transient t)
    ("]" "播放头前进 1 秒"  :action :step-fwd :transient t)
    ("-" "缩小多轨时间轴"   :action :zoom-out :transient t)
    ("=" "放大多轨时间轴"   :action :zoom-in :transient t))
   ("多轨剪辑与视觉标注"
    ("SPC" "播放 / 暂停监听"  :action :play-pause)
    ("j"   "J 倒放变速穿梭"   :action :shuttle-rev)
    ("k"   "K 急停定帧"       :action :shuttle-stop)
    ("l"   "L 正放变速穿梭"   :action :shuttle-fwd)
    ("T"   "双联修剪监视器"   :action :dual-trim)
    ("W"   "Whisper 词级听写" :action :whisper-asr)
    ("Y"   "光标遥测生成运镜" :action :telemetry-cam)
    ("D"   "加载 .cube LUT"   :action :import-lut)
    ("M"   "静音 / 开启监听"  :action :mute-monitor)
    ("s"   "在播放头分割片段" :action :split)
    ("d"   "复制当前选中项"   :action :duplicate)
    ("f"   "插入画面定格帧"   :action :freeze)
    ("x"   "波纹删除选中项"   :action :delete)
    ("A"   "波纹剔除静音段"   :action :auto-cut)
    ("z"   "插入镜头推进运镜" :action :add-zoom)
    ("Z"   "智能铺设全片运镜" :action :auto-zoom)
    ("n"   "插入聚光灯/打码"  :action :add-annotation)
    ("m"   "插入章节时间锚点" :action :add-marker)
    ("c"   "插入双语字幕"     :action :add-caption)
    ("K"   "插入快捷键气泡"   :action :add-hud)
    ("I"   "设区间入点 In"    :action :set-in)
    ("O"   "设区间出点 Out"   :action :set-out)
    ("u"   "撤销上一步"       :action :undo)
    ("U"   "重做编辑"         :action :redo))
   ("工程与多产物交付"
    ("P"   "保存 .reel.json 工程" :action :save)
    ("+"   "追加新视频片段"       :action :append-media)
    ("o"   "替换主视频素材"       :action :import)
    ("R"   "开始 / 停止录屏"      :action :record)
    ("Q"   "启动多端批量交付队列" :action :render-queue)
    ("e"   "渲染 60FPS 大师 MP4"  :action :export-mp4)
    ("p"   "极速渲染 540p 预演片" :action :export-proxy)
    ("G"   "导出体积自适应 GIF"   :action :export-gif)
    ("C"   "生成 16:9+4:3 双封面" :action :export-covers)
    ("V"   "生成 3x3 分镜质检表"  :action :export-qa)
    ("S"   "复制当前舞台快照"     :action :export-snapshot)
    ("t"   "切换外观主题"         :action :cycle-theme :transient t)
    ("F"   "切换中英排版字体"     :action :cycle-font :transient t)
    ("C-," "外观与排版偏好设置"   :action :preferences))))

(provide 'reel)
;;; reel.el ends here
