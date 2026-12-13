;;; egfx-audio-mixer.el --- Native audio mixer & mock backend -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal loader, mock backend, and mixer implementation for `egfx-audio'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function egfx-native-find-module "egfx" (package &optional explicit-file root-dir))
(declare-function egfx-install-native "egfx" (package &optional force expected-sha256))
(declare-function egfx-audio--native-version "egfx-audio-native" ())
(declare-function egfx-audio--native-start "egfx-audio-native" (&optional sample-rate))
(declare-function egfx-audio--native-stop "egfx-audio-native" ())
(declare-function egfx-audio--native-status "egfx-audio-native" ())
(declare-function egfx-audio--native-load-wav "egfx-audio-native" (path))
(declare-function egfx-audio--native-load-ogg "egfx-audio-native" (path))
(declare-function egfx-audio--native-load-file "egfx-audio-native" (path))
(declare-function egfx-audio--native-make-tone "egfx-audio-native"
                  (wave &optional freq-hz duration volume))
(declare-function egfx-audio--native-unload "egfx-audio-native" (clip-id))
(declare-function egfx-audio--native-play "egfx-audio-native"
                  (clip-id &optional volume pan rate loop))
(declare-function egfx-audio--native-play-bgm "egfx-audio-native"
                  (clip-id &optional volume loop))
(declare-function egfx-audio--native-stop-bgm "egfx-audio-native" ())
(declare-function egfx-audio--native-stop-voice "egfx-audio-native" (voice-id))
(declare-function egfx-audio--native-stop-all "egfx-audio-native" ())
(declare-function egfx-audio--native-set-volume "egfx-audio-native" (volume &optional bgm-volume))
(declare-function egfx-audio--native-set-mute "egfx-audio-native" (muted &optional global))

(define-error 'egfx-audio-error "EGFX audio error")

(defgroup egfx-audio nil
  "Zero-dependency native game audio mixer for `emacs-gfx'."
  :group 'multimedia
  :prefix "egfx-audio-")

(defcustom egfx-audio-sample-rate 48000
  "Default hardware output sample rate in Hz for the `egfx-audio' mixer."
  :type 'integer
  :group 'egfx-audio)

(defcustom egfx-audio-default-volume 0.85
  "Initial master output volume in 0.0..1.0."
  :type 'number
  :group 'egfx-audio)

(defcustom egfx-audio-default-bgm-volume 0.70
  "Initial BGM channel volume multiplier in 0.0..1.0."
  :type 'number
  :group 'egfx-audio)

(defvar egfx-audio-mute-hook nil
  "Hook run with `(MUTED)' whenever global audio mute changes.
Other `emacs-gfx' game hosts (such as `egfx-retro') subscribe here so a
single Boss Key or global mute silences every active game.")

(defvar egfx-audio--backend nil
  "When set to `mock', use the pure-Elisp mock mixer for headless ERT tests.")

(defvar egfx-audio--module-loaded nil)
(defvar egfx-audio--module-path nil)
(defvar egfx-audio--module-error nil)
(defvar egfx-audio--global-muted nil)
(defvar egfx-audio--auto-install-attempted nil)

;; Mock state used exclusively when `egfx-audio--backend' is `mock'.
(defvar egfx-audio--mock-state nil)

(defun egfx-audio--mock-reset ()
  "Reset internal mock mixer state."
  (setq egfx-audio--mock-state
        (list :live nil
              :sample-rate egfx-audio-sample-rate
              :clips (make-hash-table :test #'eql)
              :voices (make-hash-table :test #'eql)
              :next-clip 1
              :next-voice 1
              :bgm-voice nil
              :muted nil
              :volume (float egfx-audio-default-volume)
              :bgm-volume (float egfx-audio-default-bgm-volume))))

(defun egfx-audio--mock-p ()
  "Return non-nil when running against the headless mock backend."
  (eq egfx-audio--backend 'mock))

(defun egfx-audio--module-ext ()
  "Return platform shared-library extension."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx-audio--discover-module ()
  "Locate compiled `egfx-audio-native' dynamic module on disk, or nil."
  (let ((root (or (let ((lib (ignore-errors (locate-library "egfx-audio"))))
                    (and lib (not (string-suffix-p ".eln" lib))
                         (file-name-directory lib)))
                  (and load-file-name
                       (not (string-suffix-p ".eln" load-file-name))
                       (expand-file-name ".." (file-name-directory load-file-name))))))
    (if (fboundp 'egfx-native-find-module)
        (egfx-native-find-module 'egfx-audio nil root)
      (let* ((ext (egfx-audio--module-ext))
             (xdg (getenv "XDG_CACHE_HOME"))
             (cache-root (expand-file-name
                          "emacs-gfx/native"
                          (if (and xdg (not (string-empty-p xdg)))
                              xdg
                            (expand-file-name "~/.cache"))))
             (candidates
              (delq nil
                    (list (and root
                               (expand-file-name
                                (format "native/egfx-audio-native.%s" ext) root))
                          (expand-file-name
                           (format "egfx-audio/1/egfx-audio-native.%s" ext)
                           cache-root)))))
        (cl-find-if #'file-exists-p candidates)))))

(defun egfx-audio--load-module ()
  "Load `egfx-audio-native' dynamic module once, returning non-nil on success."
  (cond
   ((egfx-audio--mock-p) t)
   (egfx-audio--module-loaded t)
   ((fboundp 'egfx-audio--native-version)
    (setq egfx-audio--module-loaded t
          egfx-audio--module-error nil)
    t)
   ((not (fboundp 'module-load))
    (setq egfx-audio--module-error "Emacs built without dynamic module support")
    nil)
   (t
    (let ((path (or (egfx-audio--discover-module)
                    (when (and (not noninteractive)
                               (display-graphic-p)
                               (not egfx-audio--auto-install-attempted)
                               (or (fboundp 'egfx-install-native)
                                   (and (require 'egfx nil t)
                                        (fboundp 'egfx-install-native)))
                               (bound-and-true-p egfx-install-auto-native)
                               (not (eq (bound-and-true-p egfx-default-backend) 'mock)))
                      (setq egfx-audio--auto-install-attempted t)
                      (ignore-errors (egfx-install-native 'egfx-audio))))))
      (if (not path)
          (progn
            (setq egfx-audio--module-error
                  (format "egfx-audio-native.%s not found (run M-x egfx-install-native RET egfx-audio or build from source)"
                          (egfx-audio--module-ext)))
            nil)
        (condition-case err
            (progn
              (module-load path)
              (setq egfx-audio--module-loaded t
                    egfx-audio--module-path path
                    egfx-audio--module-error nil)
              t)
          (error
           (setq egfx-audio--module-error (error-message-string err))
           nil)))))))

(defun egfx-audio--ensure-ready ()
  "Ensure the native or mock audio backend is ready, signaling on error."
  (unless (egfx-audio--load-module)
    (signal 'egfx-audio-error
            (list (or egfx-audio--module-error "egfx-audio native module unavailable")))))

(defun egfx-audio--wave-code (wave)
  "Map waveform symbol WAVE to C integer."
  (pcase wave
    ('sine 0)
    ('square 1)
    ('triangle 2)
    ('saw 3)
    ('noise 4)
    (_ (user-error "Unknown waveform: %S (valid: sine square triangle saw noise)" wave))))

(defun egfx-audio-available-p ()
  "Return non-nil when `egfx-audio' native mixer (or mock) is usable."
  (and (egfx-audio--load-module) t))

(defun egfx-audio-start (&optional sample-rate)
  "Start the shared `egfx-audio' native mixer at SAMPLE-RATE Hz."
  (interactive)
  (egfx-audio--ensure-ready)
  (let ((sr (or sample-rate egfx-audio-sample-rate 48000)))
    (unless (and (integerp sr) (<= 8000 sr 192000))
      (user-error "Sample rate must be an integer in 8000..192000: %S" sr))
    (if (egfx-audio--mock-p)
        (progn
          (unless egfx-audio--mock-state
            (egfx-audio--mock-reset))
          (plist-put egfx-audio--mock-state :live t)
          (plist-put egfx-audio--mock-state :sample-rate sr)
          t)
      (unless (egfx-audio--native-start sr)
        (signal 'egfx-audio-error '("Failed to start native audio mixer")))
      (egfx-audio--native-set-volume (float egfx-audio-default-volume)
                                     (float egfx-audio-default-bgm-volume))
      (when egfx-audio--global-muted
        (egfx-audio--native-set-mute t t))
      t)))

(defun egfx-audio-stop ()
  "Stop the `egfx-audio' native mixer and release all clips and devices."
  (interactive)
  (if (egfx-audio--mock-p)
      (progn
        (egfx-audio--mock-reset)
        t)
    (when (fboundp 'egfx-audio--native-stop)
      (egfx-audio--native-stop))
    t))

(defun egfx-audio-status ()
  "Return a detached status plist for the `egfx-audio' mixer."
  (if (egfx-audio--mock-p)
      (let* ((st (or egfx-audio--mock-state (egfx-audio--mock-reset)))
             (clips (plist-get st :clips))
             (voices (plist-get st :voices)))
        (list :live (and (plist-get st :live) t)
              :device-ready (and (plist-get st :live) t)
              :sample-rate (plist-get st :sample-rate)
              :clips (if (hash-table-p clips) (hash-table-count clips) 0)
              :voices (if (hash-table-p voices) (hash-table-count voices) 0)
              :bgm-playing (and (plist-get st :bgm-voice) t)
              :muted (and (plist-get st :muted) t)
              :global-muted (and egfx-audio--global-muted t)
              :volume (plist-get st :volume)
              :bgm-volume (plist-get st :bgm-volume)))
    (if (and (egfx-audio--load-module) (fboundp 'egfx-audio--native-status))
        (egfx-audio--native-status)
      (list :live nil :device-ready nil :sample-rate egfx-audio-sample-rate
            :clips 0 :voices 0 :bgm-playing nil :muted nil
            :global-muted (and egfx-audio--global-muted t)
            :volume (float egfx-audio-default-volume)
            :bgm-volume (float egfx-audio-default-bgm-volume)))))

(defun egfx-audio-live-p ()
  "Return non-nil when the `egfx-audio' mixer is running."
  (and (plist-get (egfx-audio-status) :live) t))

(defun egfx-audio--mock-detect-format (path)
  "Detect audio container format (`wav' or `ogg') for PATH in mock mode."
  (let* ((head (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert-file-contents-literally path nil 0 12)
                 (buffer-string)))
         (ext (downcase (or (file-name-extension path) ""))))
    (cond
     ((and (>= (length head) 12)
           (string-prefix-p "RIFF" head)
           (string= (substring head 8 12) "WAVE"))
      'wav)
     ((and (>= (length head) 4)
           (string-prefix-p "OggS" head))
      'ogg)
     ((member ext '("ogg" "oga")) 'ogg)
     ((string= ext "wav") 'wav)
     (t nil))))

(defun egfx-audio--load-clip (file kind native-fn label)
  "Internal clip loader helper for FILE with KIND (`wav', `ogg', or `auto')."
  (egfx-audio--ensure-ready)
  (unless (and (stringp file) (not (string-empty-p file)))
    (user-error "%s file path must be a non-empty string" label))
  (let ((path (expand-file-name file)))
    (unless (file-readable-p path)
      (signal 'egfx-audio-error (list (format "%s file not readable: %s" label path))))
    (unless (egfx-audio-live-p)
      (egfx-audio-start))
    (if (egfx-audio--mock-p)
        (let* ((fmt (if (eq kind 'auto)
                        (or (egfx-audio--mock-detect-format path)
                            (signal 'egfx-audio-error
                                    '("Unsupported audio format (expected WAV or OGG/Vorbis)")))
                      kind))
               (st egfx-audio--mock-state)
               (cid (plist-get st :next-clip)))
          (plist-put st :next-clip (1+ cid))
          (puthash cid (list :type fmt :path path) (plist-get st :clips))
          cid)
      (let ((res (funcall native-fn path)))
        (if (and (consp res) (eq (car res) t))
            (cdr res)
          (signal 'egfx-audio-error
                  (list (or (cdr-safe res) (format "Failed to load %s file" label)))))))))

(defun egfx-audio-load-wav (file)
  "Load PCM WAV audio FILE into the mixer clip bank and return its clip ID."
  (egfx-audio--load-clip file 'wav #'egfx-audio--native-load-wav "WAV"))

(defun egfx-audio-load-ogg (file)
  "Load OGG/Vorbis audio FILE into the mixer clip bank and return its clip ID."
  (egfx-audio--load-clip file 'ogg #'egfx-audio--native-load-ogg "OGG"))

(defun egfx-audio-load-file (file)
  "Load WAV or OGG/Vorbis audio FILE (auto-detected) and return its clip ID."
  (egfx-audio--load-clip file 'auto #'egfx-audio--native-load-file "Audio"))

(cl-defun egfx-audio-make-tone (&key (wave 'sine) (freq 440.0) (duration 0.15) (volume 0.5))
  "Synthesize a procedural clip with WAVE, FREQ Hz, DURATION sec, and VOLUME.
Return its integer clip ID."
  (egfx-audio--ensure-ready)
  (let ((wcode (egfx-audio--wave-code wave)))
    (unless (egfx-audio-live-p)
      (egfx-audio-start))
    (if (egfx-audio--mock-p)
        (let* ((st egfx-audio--mock-state)
               (cid (plist-get st :next-clip)))
          (plist-put st :next-clip (1+ cid))
          (puthash cid (list :type 'tone :wave wave :freq (float freq)
                             :duration (float duration) :volume (float volume))
                   (plist-get st :clips))
          cid)
      (or (egfx-audio--native-make-tone wcode (float freq) (float duration) (float volume))
          (signal 'egfx-audio-error '("Audio clip bank full"))))))

(defun egfx-audio-unload (clip-id)
  "Unload CLIP-ID from the mixer clip bank."
  (unless (integerp clip-id)
    (user-error "Clip ID must be an integer: %S" clip-id))
  (if (egfx-audio--mock-p)
      (let* ((st (or egfx-audio--mock-state (egfx-audio--mock-reset)))
             (clips (plist-get st :clips))
             (existed (and (gethash clip-id clips) t)))
        (remhash clip-id clips)
        existed)
    (and (fboundp 'egfx-audio--native-unload)
         (egfx-audio--native-unload clip-id)
         t)))

(cl-defun egfx-audio-play (clip-id &key (volume 1.0) (pan 0.0) (rate 1.0) (loop nil))
  "Play loaded CLIP-ID with VOLUME, stereo PAN (-1..1), pitch RATE, and LOOP.
Return an integer voice ID."
  (egfx-audio--ensure-ready)
  (unless (integerp clip-id)
    (user-error "Clip ID must be an integer: %S" clip-id))
  (if (egfx-audio--mock-p)
      (let* ((st (or egfx-audio--mock-state (egfx-audio--mock-reset)))
             (clips (plist-get st :clips)))
        (unless (gethash clip-id clips)
          (signal 'egfx-audio-error (list (format "Unknown clip ID: %d" clip-id))))
        (let ((vid (plist-get st :next-voice)))
          (plist-put st :next-voice (1+ vid))
          (puthash vid (list :clip clip-id :volume (float volume) :pan (float pan)
                             :rate (float rate) :loop (and loop t) :bgm nil)
                   (plist-get st :voices))
          vid))
    (or (egfx-audio--native-play clip-id (float volume) (float pan) (float rate) (and loop t))
        (signal 'egfx-audio-error (list (format "Failed to play clip ID: %d" clip-id))))))

(cl-defun egfx-audio-play-tone (&key (wave 'sine) (freq 440.0) (duration 0.15)
                                     (volume 0.5) (pan 0.0))
  "Synthesize and immediately play a one-shot procedural tone.
Return a cons `(CLIP-ID . VOICE-ID)'."
  (let* ((cid (egfx-audio-make-tone :wave wave :freq freq :duration duration :volume volume))
         (vid (egfx-audio-play cid :volume 1.0 :pan pan)))
    (cons cid vid)))

(cl-defun egfx-audio-play-bgm (clip-id &key (volume 1.0) (loop t))
  "Start playing CLIP-ID on the dedicated BGM channel (replacing prior BGM)."
  (egfx-audio--ensure-ready)
  (unless (integerp clip-id)
    (user-error "Clip ID must be an integer: %S" clip-id))
  (if (egfx-audio--mock-p)
      (let* ((st (or egfx-audio--mock-state (egfx-audio--mock-reset)))
             (clips (plist-get st :clips))
             (voices (plist-get st :voices)))
        (unless (gethash clip-id clips)
          (signal 'egfx-audio-error (list (format "Unknown clip ID: %d" clip-id))))
        (when-let* ((old (plist-get st :bgm-voice)))
          (remhash old voices))
        (let ((vid (plist-get st :next-voice)))
          (plist-put st :next-voice (1+ vid))
          (puthash vid (list :clip clip-id :volume (float volume) :loop (and loop t) :bgm t)
                   voices)
          (plist-put st :bgm-voice vid)
          vid))
    (or (egfx-audio--native-play-bgm clip-id (float volume) (and loop t))
        (signal 'egfx-audio-error (list (format "Failed to play BGM clip ID: %d" clip-id))))))

(defun egfx-audio-stop-bgm ()
  "Stop any currently playing BGM track."
  (interactive)
  (if (egfx-audio--mock-p)
      (when egfx-audio--mock-state
        (when-let* ((old (plist-get egfx-audio--mock-state :bgm-voice)))
          (remhash old (plist-get egfx-audio--mock-state :voices))
          (plist-put egfx-audio--mock-state :bgm-voice nil)))
    (when (fboundp 'egfx-audio--native-stop-bgm)
      (egfx-audio--native-stop-bgm)))
  t)

(defun egfx-audio-stop-voice (voice-id)
  "Stop active VOICE-ID immediately."
  (unless (integerp voice-id)
    (user-error "Voice ID must be an integer: %S" voice-id))
  (if (egfx-audio--mock-p)
      (when egfx-audio--mock-state
        (remhash voice-id (plist-get egfx-audio--mock-state :voices))
        (when (eql voice-id (plist-get egfx-audio--mock-state :bgm-voice))
          (plist-put egfx-audio--mock-state :bgm-voice nil)))
    (when (fboundp 'egfx-audio--native-stop-voice)
      (egfx-audio--native-stop-voice voice-id)))
  t)

(defun egfx-audio-stop-all ()
  "Stop all active SFX and BGM voices while keeping clips loaded."
  (interactive)
  (if (egfx-audio--mock-p)
      (when egfx-audio--mock-state
        (clrhash (plist-get egfx-audio--mock-state :voices))
        (plist-put egfx-audio--mock-state :bgm-voice nil))
    (when (fboundp 'egfx-audio--native-stop-all)
      (egfx-audio--native-stop-all)))
  t)

(defun egfx-audio-set-volume (volume &optional bgm-volume)
  "Set master VOLUME (0.0..1.0) and optional BGM-VOLUME multiplier (0.0..1.0)."
  (unless (and (numberp volume) (<= 0.0 volume 1.0))
    (user-error "Volume must be in 0.0..1.0: %S" volume))
  (when (and bgm-volume (not (and (numberp bgm-volume) (<= 0.0 bgm-volume 1.0))))
    (user-error "BGM volume must be in 0.0..1.0: %S" bgm-volume))
  (if (egfx-audio--mock-p)
      (let ((st (or egfx-audio--mock-state (egfx-audio--mock-reset))))
        (plist-put st :volume (float volume))
        (when bgm-volume
          (plist-put st :bgm-volume (float bgm-volume))))
    (when (fboundp 'egfx-audio--native-set-volume)
      (egfx-audio--native-set-volume (float volume) (and bgm-volume (float bgm-volume)))))
  t)

(defun egfx-audio-set-mute (muted &optional global)
  "Set mixer mute state to MUTED.
When GLOBAL is non-nil (Boss Key), also broadcast via `egfx-audio-mute-hook'."
  (let ((m (and muted t)))
    (when global
      (setq egfx-audio--global-muted m))
    (if (egfx-audio--mock-p)
        (let ((st (or egfx-audio--mock-state (egfx-audio--mock-reset))))
          (plist-put st :muted m))
      (when (and (egfx-audio--load-module) (fboundp 'egfx-audio--native-set-mute))
        (egfx-audio--native-set-mute m (and global t))))
    (when global
      (run-hook-with-args 'egfx-audio-mute-hook m))
    m))

(defun egfx-audio-mute-toggle (&optional global)
  "Toggle audio mute state (or process-wide global mute when GLOBAL is non-nil)."
  (interactive "P")
  (let* ((st (egfx-audio-status))
         (cur (if global (plist-get st :global-muted) (plist-get st :muted))))
    (egfx-audio-set-mute (not cur) global)))

(defun egfx-audio-doctor ()
  "Display diagnostic information for the `egfx-audio' native mixer."
  (interactive)
  (let* ((avail (egfx-audio-available-p))
         (st (egfx-audio-status))
         (report (list :available avail
                       :module-path egfx-audio--module-path
                       :module-error egfx-audio--module-error
                       :status st)))
    (when (called-interactively-p 'any)
      (let ((txt (format (concat "egfx-audio Doctor\n=================\n"
                                 "Native module: %s\n"
                                 "Mixer live:    %s\n"
                                 "Device ready:  %s\n"
                                 "Sample rate:   %d Hz\n"
                                 "Clips/Voices:  %d / %d\n"
                                 "Muted/Global:  %s / %s\n")
                         (or egfx-audio--module-path
                             (if avail "loaded" (or egfx-audio--module-error "unavailable")))
                         (if (plist-get st :live) "yes" "no")
                         (if (plist-get st :device-ready) "yes" "no")
                         (or (plist-get st :sample-rate) 48000)
                         (or (plist-get st :clips) 0)
                         (or (plist-get st :voices) 0)
                         (if (plist-get st :muted) "yes" "no")
                         (if (plist-get st :global-muted) "yes" "no"))))
        (if noninteractive
            (princ txt)
          (with-current-buffer (get-buffer-create "*egfx-audio-doctor*")
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert txt))
            (special-mode)
            (display-buffer (current-buffer))))))
    report))

(provide 'egfx-audio-mixer)
;;; egfx-audio-mixer.el ends here
