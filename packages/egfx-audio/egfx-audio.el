;;; egfx-audio.el --- Shared zero-dependency native game audio library for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; URL: https://github.com/emacs-gfx/egfx-audio
;; Keywords: multimedia, games, audio
;; Package-Requires: ((emacs "29.1"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared OS-native audio library for the `emacs-gfx' game ecosystem.
;; Uses AudioToolbox (`AudioQueue') on macOS, WinMM (`waveOut') on Windows,
;; and runtime `dlopen' of `libpulse-simple.so.0' on Linux with zero
;; third-party audio library dependencies.
;;
;; Public API
;;
;; Load this package with (require 'egfx-audio) after adding the package
;; root to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;;
;; --- Configuration, Errors & Diagnostics ---
;;
;; Error: egfx-audio-error
;; Root error signaled when an `egfx-audio' operation fails.
;;
;; Variable: egfx-audio-sample-rate
;; Default hardware output sample rate in Hz for the `egfx-audio' mixer.
;;
;; Variable: egfx-audio-default-volume
;; Initial master output volume in 0.0..1.0.
;;
;; Variable: egfx-audio-default-bgm-volume
;; Initial BGM channel volume multiplier in 0.0..1.0.
;;
;; Hook: egfx-audio-mute-hook
;; Hook run with `(MUTED)' whenever global audio mute changes.
;;
;; Function: egfx-audio-available-p ()
;; Return non-nil when `egfx-audio' native mixer (or mock) is usable.
;;;###autoload (autoload 'egfx-audio-available-p "egfx-audio" nil nil)
;;
;; Function: egfx-audio-doctor ()
;; Display diagnostic information for the `egfx-audio' native mixer.
;;;###autoload (autoload 'egfx-audio-doctor "egfx-audio" nil t)
;;
;; --- Mixer Lifecycle ---
;;
;; Function: egfx-audio-start (&optional sample-rate)
;; Start the shared `egfx-audio' native mixer at SAMPLE-RATE Hz.
;;;###autoload (autoload 'egfx-audio-start "egfx-audio" nil t)
;;
;; Function: egfx-audio-stop ()
;; Stop the `egfx-audio' native mixer and release all clips and devices.
;;;###autoload (autoload 'egfx-audio-stop "egfx-audio" nil t)
;;
;; Function: egfx-audio-live-p ()
;; Return non-nil when the `egfx-audio' mixer is running.
;;;###autoload (autoload 'egfx-audio-live-p "egfx-audio" nil nil)
;;
;; Function: egfx-audio-status ()
;; Return a detached status plist for the `egfx-audio' mixer.
;;;###autoload (autoload 'egfx-audio-status "egfx-audio" nil nil)
;;
;; --- Clip Bank & Playback ---
;;
;; Function: egfx-audio-load-wav (file)
;; Load PCM WAV audio FILE into the mixer clip bank and return its clip ID.
;;;###autoload (autoload 'egfx-audio-load-wav "egfx-audio" nil nil)
;;
;; Function: egfx-audio-load-ogg (file)
;; Load OGG/Vorbis audio FILE into the mixer clip bank and return its clip ID.
;;;###autoload (autoload 'egfx-audio-load-ogg "egfx-audio" nil nil)
;;
;; Function: egfx-audio-load-file (file)
;; Load WAV or OGG/Vorbis audio FILE (auto-detected) and return its clip ID.
;;;###autoload (autoload 'egfx-audio-load-file "egfx-audio" nil nil)
;;
;; Function: egfx-audio-make-tone (&key (wave 'sine) (freq 440.0) (duration 0.15) (volume 0.5))
;; Synthesize a procedural clip and return its integer clip ID.
;;;###autoload (autoload 'egfx-audio-make-tone "egfx-audio" nil nil)
;;
;; Function: egfx-audio-unload (clip-id)
;; Unload CLIP-ID from the mixer clip bank.
;;;###autoload (autoload 'egfx-audio-unload "egfx-audio" nil nil)
;;
;; Function: egfx-audio-play (clip-id &key (volume 1.0) (pan 0.0) (rate 1.0) (loop nil))
;; Play loaded CLIP-ID and return an integer voice ID.
;;;###autoload (autoload 'egfx-audio-play "egfx-audio" nil nil)
;;
;; Function: egfx-audio-play-tone (&key (wave 'sine) (freq 440.0) (duration 0.15) (volume 0.5) (pan 0.0))
;; Synthesize and immediately play a one-shot procedural tone.
;;;###autoload (autoload 'egfx-audio-play-tone "egfx-audio" nil nil)
;;
;; Function: egfx-audio-play-bgm (clip-id &key (volume 1.0) (loop t))
;; Start playing CLIP-ID on the dedicated BGM channel.
;;;###autoload (autoload 'egfx-audio-play-bgm "egfx-audio" nil nil)
;;
;; Function: egfx-audio-stop-bgm ()
;; Stop any currently playing BGM track.
;;;###autoload (autoload 'egfx-audio-stop-bgm "egfx-audio" nil t)
;;
;; Function: egfx-audio-stop-voice (voice-id)
;; Stop active VOICE-ID immediately.
;;;###autoload (autoload 'egfx-audio-stop-voice "egfx-audio" nil nil)
;;
;; Function: egfx-audio-stop-all ()
;; Stop all active SFX and BGM voices while keeping clips loaded.
;;;###autoload (autoload 'egfx-audio-stop-all "egfx-audio" nil t)
;;
;; --- Volume & Global Mute ---
;;
;; Function: egfx-audio-set-volume (volume &optional bgm-volume)
;; Set master VOLUME and optional BGM-VOLUME multiplier.
;;;###autoload (autoload 'egfx-audio-set-volume "egfx-audio" nil nil)
;;
;; Function: egfx-audio-set-mute (muted &optional global)
;; Set mixer mute state (or broadcast global Boss Key mute).
;;;###autoload (autoload 'egfx-audio-set-mute "egfx-audio" nil nil)
;;
;; Function: egfx-audio-mute-toggle (&optional global)
;; Toggle audio mute state (or global mute with prefix arg).
;;;###autoload (autoload 'egfx-audio-mute-toggle "egfx-audio" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-audio")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-audio.el" dir))
                                (file-exists-p (expand-file-name "egfx-audio.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx-audio-mixer)

(provide 'egfx-audio)
;;; egfx-audio.el ends here
