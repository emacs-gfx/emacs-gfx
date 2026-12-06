;;; egfx-audio-tests.el --- ERT acceptance tests for egfx-audio -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'egfx-audio)

(defmacro egfx-audio-test--with-mock (&rest body)
  "Run BODY against the headless mock backend with clean state."
  (declare (indent 0))
  `(let ((egfx-audio--backend 'mock)
         (egfx-audio--global-muted nil)
         (egfx-audio-mute-hook nil))
     (egfx-audio-stop)
     (unwind-protect
         (progn ,@body)
       (egfx-audio-stop))))

(ert-deftest egfx-audio-test-mixer-lifecycle-clips-and-bgm ()
  (egfx-audio-test--with-mock
    (should (egfx-audio-available-p))
    (should-not (egfx-audio-live-p))
    (should (egfx-audio-start 48000))
    (should (egfx-audio-live-p))
    (let* ((c1 (egfx-audio-make-tone :wave 'sine :freq 440 :duration 0.2 :volume 0.5))
           (c2 (egfx-audio-make-tone :wave 'square :freq 220 :duration 0.5 :volume 0.4))
           (v1 (egfx-audio-play c1 :volume 0.9 :pan -0.5 :rate 1.25))
           (vb (egfx-audio-play-bgm c2 :volume 0.7 :loop t))
           (st (egfx-audio-status)))
      (should (integerp c1))
      (should (integerp c2))
      (should (integerp v1))
      (should (integerp vb))
      (should (= (plist-get st :clips) 2))
      (should (= (plist-get st :voices) 2))
      (should (plist-get st :bgm-playing))
      (egfx-audio-stop-bgm)
      (should-not (plist-get (egfx-audio-status) :bgm-playing))
      (egfx-audio-stop-voice v1)
      (should (= (plist-get (egfx-audio-status) :voices) 0))
      (let ((pair (egfx-audio-play-tone :wave 'triangle :freq 880 :duration 0.1)))
        (should (integerp (car pair)))
        (should (integerp (cdr pair))))
      (egfx-audio-stop-all)
      (should (= (plist-get (egfx-audio-status) :voices) 0))
      (should (egfx-audio-unload c1))
      (should (= (plist-get (egfx-audio-status) :clips) 2)))))

(ert-deftest egfx-audio-test-wav-ogg-load-file-and-mute-hook ()
  (egfx-audio-test--with-mock
    (let ((wav-file (make-temp-file "egfx-aud-test-" nil ".wav"))
          (ogg-file (make-temp-file "egfx-aud-test-" nil ".ogg"))
          (magic-ogg (make-temp-file "egfx-aud-magic-" nil ".dat"))
          (bad-file (make-temp-file "egfx-aud-bad-" nil ".bin"))
          (hook-log nil))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'no-conversion))
              (with-temp-file wav-file
                (set-buffer-multibyte nil)
                (insert "RIFF\0\0\0\0WAVE"))
              (with-temp-file ogg-file
                (set-buffer-multibyte nil)
                (insert "OggS\0\2"))
              (with-temp-file magic-ogg
                (set-buffer-multibyte nil)
                (insert "OggS\0\2"))
              (with-temp-file bad-file
                (set-buffer-multibyte nil)
                (insert "NOTAUDIO")))
            ;; Explicit WAV, explicit OGG, and auto-detecting `egfx-audio-load-file'.
            (let ((c-wav (egfx-audio-load-wav wav-file))
                  (c-ogg (egfx-audio-load-ogg ogg-file))
                  (c-auto-wav (egfx-audio-load-file wav-file))
                  (c-auto-ogg (egfx-audio-load-file magic-ogg)))
              (should (integerp c-wav))
              (should (integerp c-ogg))
              (should (integerp c-auto-wav))
              (should (integerp c-auto-ogg))
              (should (= (plist-get (egfx-audio-status) :clips) 4))
              (should (integerp (egfx-audio-play-bgm c-ogg :volume 0.8 :loop t)))
              (should (plist-get (egfx-audio-status) :bgm-playing)))
            ;; Unsupported format rejected cleanly by `egfx-audio-load-file'.
            (should-error (egfx-audio-load-file bad-file) :type 'egfx-audio-error)
            ;; Volume and BGM volume updates.
            (should (egfx-audio-set-volume 0.5 0.4))
            (let ((st (egfx-audio-status)))
              (should (= (plist-get st :volume) 0.5))
              (should (= (plist-get st :bgm-volume) 0.4)))
            ;; Local mute does NOT fire global `egfx-audio-mute-hook'.
            (add-hook 'egfx-audio-mute-hook (lambda (m) (push m hook-log)))
            (should (eq (egfx-audio-set-mute t nil) t))
            (should (null hook-log))
            (should (plist-get (egfx-audio-status) :muted))
            (should-not (plist-get (egfx-audio-status) :global-muted))
            (should (eq (egfx-audio-mute-toggle nil) nil))
            (should (null hook-log))
            (should-not (plist-get (egfx-audio-status) :muted))
            ;; Global Boss Key mute broadcasts via `egfx-audio-mute-hook'.
            (should (eq (egfx-audio-set-mute t t) t))
            (should (equal hook-log '(t)))
            (should (plist-get (egfx-audio-status) :global-muted))
            (should (eq (egfx-audio-mute-toggle t) nil))
            (should (equal hook-log '(nil t)))
            (should-not (plist-get (egfx-audio-status) :global-muted)))
        (dolist (f (list wav-file ogg-file magic-ogg bad-file))
          (when (file-exists-p f)
            (delete-file f)))))))

(ert-deftest egfx-audio-test-validation-and-doctor ()
  (egfx-audio-test--with-mock
    (should-error (egfx-audio-start 100) :type 'user-error)
    (should-error (egfx-audio-make-tone :wave 'bogus) :type 'user-error)
    (should-error (egfx-audio-set-volume 2.0) :type 'user-error)
    (should-error (egfx-audio-load-wav "") :type 'user-error)
    (should-error (egfx-audio-load-ogg "") :type 'user-error)
    (should-error (egfx-audio-load-file "") :type 'user-error)
    (should-error (egfx-audio-load-wav "/nonexistent/path/sound.wav")
                  :type 'egfx-audio-error)
    (should-error (egfx-audio-load-ogg "/nonexistent/path/music.ogg")
                  :type 'egfx-audio-error)
    (should-error (egfx-audio-load-file "/nonexistent/path/clip.ogg")
                  :type 'egfx-audio-error)
    (let ((doc (egfx-audio-doctor)))
      (should (plist-get doc :available))
      (should (listp (plist-get doc :status))))))

(provide 'egfx-audio-tests)
;;; egfx-audio-tests.el ends here
